/**
 * Reputation Tracker Core Application Schema
 * ==========================================
 *
 * This file defines the core Reputation Tracker HAF application, including:
 * - HAF context registration and synchronization stages
 * - All database tables for tracking account reputations
 * - Control functions for application lifecycle
 * - Block processing dispatch functions
 *
 * Table Groups:
 * -------------
 * 1. CONTROL TABLES
 *    - reptracker_app_status: Processing control flag
 *    - version: Schema version tracking
 *
 * 2. REPUTATION DATA
 *    - account_reputations: Reputation scores per account
 *    - active_votes: Vote tracking for reputation calculation
 *    - permlinks: Post identifier dictionary
 *
 * HAF Synchronization Stages:
 * ---------------------------
 * - MASSIVE_PROCESSING: Initial sync, processes blocks in batches of 10000
 * - LIVE: Real-time sync, processes blocks one at a time
 *
 * Processing Flow:
 * ----------------
 * 1. main() starts the application loop
 * 2. reptracker_process_blocks() dispatches based on current stage
 * 3. reptracker_massive_processing() or reptracker_single_processing() calls
 *    reptracker_block_range_data() for actual processing
 *
 * @see builtin_roles.sql for database role definitions
 * @see process_block_range.sql for block processing logic
 * @see backend/operation_parsers/vote_operations.sql for vote parsing
 */

-- noqa: disable=CP03
SET ROLE reptracker_owner;

DO $$
DECLARE
  __schema_name VARCHAR;
  v_is_forking BOOLEAN;
  synchronization_stages hive.application_stages;
BEGIN
  SHOW SEARCH_PATH INTO __schema_name;

  synchronization_stages := ARRAY[hive.stage( 'MASSIVE_PROCESSING', 101, 10000, '10 seconds' ), hive.live_stage()]::hive.application_stages;

  v_is_forking := current_setting('custom.is_forking')::BOOLEAN;

  RAISE NOTICE 'reputation_tracker will be installed in schema % with context %', __schema_name, __schema_name;

  IF hive.app_context_exists(__schema_name) THEN
      RAISE NOTICE 'Context % already exists, it means all tables are already created and data installing is skipped', __schema_name;
      RETURN;
  END IF;

  PERFORM hive.app_create_context(
    _name =>__schema_name,
    _schema => __schema_name,
    _is_forking => v_is_forking,
    _stages => synchronization_stages
  );

  -- Block processing reads hafd.operations only by block range and hafd.accounts by
  -- name, indexes HAF keeps through a keep-monotonic massive sync, so the context
  -- can process blocks while hived still replays.
  IF EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'hive' AND p.proname = 'app_context_set_early_block_processing'
  ) THEN
    PERFORM hive.app_context_set_early_block_processing(ARRAY[__schema_name]::hive.contexts_group);
  ELSE
    RAISE NOTICE 'HAF has no hive.app_context_set_early_block_processing() — context % processes blocks once HAF is ready', __schema_name;
  END IF;

  RAISE NOTICE 'Attempting to create an application schema tables...';

  ------------- CONTROL TABLES ----------------
  -- Indicates whether the application should continue processing blocks
  -- Stopped using stopProcessing() function
  CREATE TABLE IF NOT EXISTS reptracker_app_status
  (
    continue_processing BOOLEAN NOT NULL, -- TRUE to continue, FALSE to stop
    is_accounts_copied  BOOLEAN,          -- Flag for account migration status
    is_initial_sync_finished BOOLEAN NOT NULL DEFAULT FALSE -- Set at the first LIVE iteration; HAF re-enters MASSIVE_PROCESSING for catch-ups
  );
  -- Initialize control table
  INSERT INTO reptracker_app_status (continue_processing, is_accounts_copied) VALUES (True, False);

  -- Version tracking table
  CREATE TABLE IF NOT EXISTS version
  (
    git_hash TEXT -- Git commit hash of the installed version
  );

  ------------- ACCOUNT REPUTATIONS ----------------
  CREATE TABLE IF NOT EXISTS account_reputations
  (
    account_id  INT     NOT NULL, -- hive.accounts_view.id
    reputation  BIGINT  NOT NULL, -- Raw reputation value (before log transformation)
    is_implicit BOOLEAN,          -- TRUE if reputation was never explicitly set by a vote

    CONSTRAINT pk_account_reputations PRIMARY KEY (account_id)
  );
  PERFORM hive.app_register_table( __schema_name, 'account_reputations', __schema_name );

  ------------- PERMLINKS ----------------
  -- Dictionary table for post permlinks to reduce storage
  -- Insert-only: autovacuum's dead-tuple trigger never fires and the default insert
  -- threshold (20% of the table) is rarely reached, so fixed thresholds keep its
  -- visibility map and statistics current.
  CREATE TABLE IF NOT EXISTS permlinks
  (
    permlink_id SERIAL PRIMARY KEY, -- Auto-incrementing ID
    permlink    TEXT UNIQUE         -- The actual permlink string
  ) WITH (
    autovacuum_vacuum_insert_scale_factor = 0,
    autovacuum_vacuum_insert_threshold = 100000,
    autovacuum_freeze_min_age = 0,
    autovacuum_analyze_scale_factor = 0,
    autovacuum_analyze_threshold = 1000000
  );
  PERFORM hive.app_register_table( __schema_name, 'permlinks', __schema_name );

  ------------- ACTIVE VOTES ----------------
  -- Tracks votes on posts for reputation calculation
  CREATE TABLE IF NOT EXISTS active_votes
  (
    author_id          INT    NOT NULL, -- hive.accounts_view.id of the post author
    voter_id           INT    NOT NULL, -- hive.accounts_view.id of the voter
    permlink_serial_id INT    NOT NULL, -- Foreign key to permlinks table
    rshares            BIGINT NOT NULL, -- Vote weight in rshares (reward shares)

    CONSTRAINT pk_active_votes PRIMARY KEY (author_id, permlink_serial_id, voter_id),
    CONSTRAINT fk_active_votes_permlink FOREIGN KEY (permlink_serial_id) REFERENCES permlinks (permlink_id) DEFERRABLE
  );
  PERFORM hive.app_register_table( __schema_name, 'active_votes', __schema_name );

END
$$;

-- ============================================================================
-- CONTROL FUNCTIONS
-- ============================================================================
-- These functions manage the application processing lifecycle.
-- Used by scripts/process_blocks.sh to control block processing.

/**
 * continueProcessing()
 * --------------------
 * Check if the application should continue processing blocks.
 * Called in the main loop to allow graceful shutdown.
 *
 * @returns TRUE if processing should continue, FALSE to stop
 */
CREATE OR REPLACE FUNCTION continueProcessing()
RETURNS BOOLEAN
LANGUAGE 'plpgsql' STABLE
AS
$$
BEGIN
  RETURN continue_processing FROM reptracker_app_status LIMIT 1;
END
$$;

/**
 * allowProcessing()
 * -----------------
 * Enable block processing. Called at application startup
 * to reset the processing flag after a previous stop.
 */
CREATE OR REPLACE FUNCTION allowProcessing()
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
BEGIN
  UPDATE reptracker_app_status SET continue_processing = True;
END
$$;

/**
 * stopProcessing()
 * ----------------
 * Signal the application to stop processing after the current block.
 * Must be called from a separate session and committed to take effect.
 * The main loop will exit gracefully on next iteration check.
 *
 * Usage: Call from psql or separate connection, then COMMIT.
 */
CREATE OR REPLACE FUNCTION stopProcessing()
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
BEGIN
  UPDATE reptracker_app_status SET continue_processing = False;
END
$$;

/**
 * get_version()
 * -------------
 * Get the currently installed runtime version hash.
 *
 * @returns Text containing the git hash of the running version
 */
CREATE OR REPLACE FUNCTION get_version()
RETURNS TEXT
LANGUAGE 'plpgsql' STABLE
AS
$$
BEGIN
  RETURN git_hash FROM version LIMIT 1;
END;
$$;

/**
 * set_version()
 * -------------
 * Set the runtime version hash. Called during installation
 * to record the deployed git commit.
 *
 * @param _git_hash  Git commit hash to store
 */
CREATE OR REPLACE FUNCTION set_version(_git_hash TEXT)
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
BEGIN
  TRUNCATE TABLE version;
  INSERT INTO version(git_hash) VALUES (_git_hash);
END
$$;

/**
 * does_haf_build_rep_indexes()
 * ----------------------------
 * @returns TRUE on a HAF with hive.register_op_type_partial_index() (haf#510): HAF
 *          builds the partial op_type index registered by register_rep_indexes(),
 *          never the application. FALSE on an older HAF, where the application
 *          builds it with create_rep_indexes().
 */
CREATE OR REPLACE FUNCTION does_haf_build_rep_indexes()
RETURNS BOOLEAN
LANGUAGE 'plpgsql' STABLE
AS
$$
BEGIN
  RETURN EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'hive' AND p.proname = 'register_op_type_partial_index'
  );
END
$$;

/**
 * do_rep_indexes_exist()
 * ----------------------
 * Check if the partial op_type index for reputation tracker is in place.
 * Index name convention: hive_operations_op_types_{id1}_{id2}_{id3}_idx (sorted IDs).
 *
 * Returns TRUE if:
 *   - neither hive.register_op_type_partial_index() nor hive.create_op_type_partial_index()
 *     is available (older HAF, no index needed)
 *   - the partial index exists and is valid
 *   - HAF builds the index (does_haf_build_rep_indexes()) and it is registered in
 *     hafd.indexes_constraints, built or not: block processing reads correctly without it
 * Returns FALSE if the index is missing or invalid and, on a HAF that builds it, not registered.
 */
CREATE OR REPLACE FUNCTION do_rep_indexes_exist()
RETURNS BOOLEAN
LANGUAGE 'plpgsql' VOLATILE
AS
$$
DECLARE
  __expected_name TEXT;
  __op_ids SMALLINT[];
  __haf_builds BOOLEAN := does_haf_build_rep_indexes();
BEGIN
  -- If the HAF function doesn't exist, indexes aren't applicable
  IF NOT __haf_builds AND NOT EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'hive' AND p.proname = 'create_op_type_partial_index'
  ) THEN
    RETURN TRUE;
  END IF;

  -- Get op type IDs from the shared lookup function
  __op_ids := reptracker_backend.get_reptracker_op_type_ids();

  IF __op_ids IS NULL OR array_length(__op_ids, 1) != 3 THEN
    RETURN FALSE;
  END IF;

  __expected_name := 'hive_operations_op_types_' || array_to_string(__op_ids, '_') || '_idx';

  IF __haf_builds AND EXISTS (
    SELECT 1 FROM hafd.indexes_constraints
    WHERE table_name = 'hafd.operations' AND index_constraint_name = __expected_name
  ) THEN
    RETURN TRUE;
  END IF;

  -- Check the index exists and is valid
  RETURN EXISTS (
    SELECT 1
    FROM pg_indexes pi
    JOIN pg_class c ON c.relname = pi.indexname
    JOIN pg_index i ON c.oid = i.indexrelid
    WHERE pi.indexname = __expected_name AND i.indisvalid
  );
END
$$;

/**
 * register_rep_indexes()
 * ----------------------
 * Register with HAF the partial index on hafd.operations covering only the 3
 * operation types used by reputation_tracker (hive.register_op_type_partial_index,
 * haf#510). The application never builds it: registered before HAF leaves its
 * massive sync, HAF builds it at its LIVE entry; registered later, hived builds it
 * CONCURRENTLY. Registering it again changes nothing.
 *
 * Called by scripts/install_app.sh at every install and reinstall. On an older HAF
 * it does nothing but raise a NOTICE, and the LIVE stage builds the index with
 * create_rep_indexes(). It also does nothing, with a NOTICE, while hived has not
 * filled hafd.operation_types yet: the next start of block processing registers it
 * (register_missing_rep_indexes()).
 *
 * @param _context_name  HAF context name (the schema name)
 */
CREATE OR REPLACE FUNCTION register_rep_indexes(_context_name TEXT)
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
DECLARE
  _op_ids SMALLINT[];
BEGIN
  IF NOT does_haf_build_rep_indexes() THEN
    RAISE NOTICE 'HAF has no hive.register_op_type_partial_index() — context % builds its partial index on hafd.operations at its LIVE entry', _context_name;
    RETURN;
  END IF;

  _op_ids := reptracker_backend.get_reptracker_op_type_ids();

  IF _op_ids IS NULL OR array_length(_op_ids, 1) != 3 THEN
    RAISE NOTICE 'Expected 3 operation types in hafd.operation_types, found: %. Index not registered: block processing registers it at its next start once hived has started', _op_ids;
    RETURN;
  END IF;

  RAISE NOTICE 'Registering partial index for reptracker op types: %', _op_ids;
  PERFORM hive.register_op_type_partial_index(_context_name, _op_ids);
END
$$;

/**
 * register_missing_rep_indexes()
 * ------------------------------
 * Register the partial index with register_rep_indexes() when an install skipped it
 * (hafd.operation_types still empty), on a HAF that builds registered indexes and
 * where the index is neither registered nor built. Called once at each start of block
 * processing: at the start of main(), and by scripts/process_blocks.sh before it
 * starts haf_app_driver.py. Never from per-block processing.
 *
 * Raises a WARNING, without failing, when the index is still missing: hived has not
 * filled hafd.operation_types yet, or the caller cannot impersonate the context owner.
 * Does nothing on an older HAF, where the LIVE stage builds the index.
 *
 * @param _context_name  HAF context name (the schema name)
 */
CREATE OR REPLACE FUNCTION register_missing_rep_indexes(_context_name TEXT)
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
DECLARE
  __reason TEXT := 'hafd.operation_types lacks its operation types';
BEGIN
  IF NOT does_haf_build_rep_indexes() OR do_rep_indexes_exist() THEN
    RETURN;
  END IF;

  BEGIN
    PERFORM register_rep_indexes(_context_name);
  EXCEPTION WHEN insufficient_privilege THEN
    __reason := SQLERRM;
  END;

  IF NOT do_rep_indexes_exist() THEN
    RAISE WARNING 'The partial index on hafd.operations for context % is not registered with HAF (%), so HAF never builds it and block processing reads hafd.operations without it. Reinstall reputation_tracker once hived has filled hafd.operation_types, or start block processing as the context owner', _context_name, __reason;
  END IF;
END
$$;

/**
 * create_rep_indexes()
 * --------------------
 * Create partial index on hafd.operations covering only the 3 operation types
 * used by reputation_tracker. This makes the index ~97% smaller than a full index
 * and dramatically speeds up block processing queries.
 *
 * Fallback for a HAF without hive.register_op_type_partial_index(): called once at
 * the MASSIVE_PROCESSING → LIVE stage transition, it builds the index with a
 * non-concurrent CREATE INDEX. A HAF that has the registered path builds the index
 * itself (register_rep_indexes()), and block processing never calls this function.
 * Requires HAF with hive.create_op_type_partial_index().
 * On older HAF versions, gracefully does nothing.
 */
CREATE OR REPLACE FUNCTION create_rep_indexes()
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
DECLARE
  _op_ids SMALLINT[];
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'hive' AND p.proname = 'create_op_type_partial_index'
  ) THEN
    RAISE NOTICE 'hive.create_op_type_partial_index() not available — skipping';
    RETURN;
  END IF;

  _op_ids := reptracker_backend.get_reptracker_op_type_ids();

  IF _op_ids IS NULL OR array_length(_op_ids, 1) != 3 THEN
    RAISE WARNING 'Expected 3 operation types, found: %. Index not created.', _op_ids;
    RETURN;
  END IF;

  RAISE NOTICE 'Creating partial index for reptracker op types: %', _op_ids;
  PERFORM hive.create_op_type_partial_index(_op_ids);
END
$$;

/**
 * is_initial_sync_finished()
 * --------------------------
 * @returns TRUE once the application has reached the LIVE stage for the first time
 */
CREATE OR REPLACE FUNCTION is_initial_sync_finished()
RETURNS BOOLEAN
LANGUAGE 'plpgsql' STABLE
AS
$$
BEGIN
  RETURN is_initial_sync_finished FROM reptracker_app_status LIMIT 1;
END
$$;

/**
 * finish_initial_sync()
 * ---------------------
 * Mark the initial sync as finished and request one VACUUM (FREEZE, ANALYZE) of
 * each application table, which gives them a visibility map after the bulk load.
 *
 * The 'freeze' request kind needs hive.app_request_table_vacuum() with a _kind
 * argument; on an older HAF the requests are skipped with a NOTICE, since its only
 * kind is VACUUM FULL, which takes an exclusive lock and leaves no visibility map.
 *
 * @param _schema_name  Schema holding the application tables
 */
CREATE OR REPLACE FUNCTION finish_initial_sync(_schema_name TEXT)
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
DECLARE
  _table TEXT;
  _has_kind BOOLEAN;
BEGIN
  UPDATE reptracker_app_status SET is_initial_sync_finished = TRUE;

  _has_kind := EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'hive' AND p.proname = 'app_request_table_vacuum'
      AND '_kind' = ANY(p.proargnames)
  );

  FOREACH _table IN ARRAY ARRAY['permlinks', 'account_reputations', 'active_votes'] LOOP
    IF _has_kind THEN
      PERFORM hive.app_request_table_vacuum(_schema_name, _table, NULL, 'freeze');
    ELSE
      RAISE NOTICE 'HAF has no ''freeze'' vacuum request kind — skipping VACUUM (FREEZE, ANALYZE) of %.%', _schema_name, _table;
    END IF;
  END LOOP;
END
$$;

-- ============================================================================
-- BLOCK PROCESSING FUNCTIONS
-- ============================================================================
-- These functions handle block processing dispatch and execution.
-- Called by the main loop for each block range to sync.

/**
 * reptracker_massive_processing()
 * -------------------------------
 * Process a range of blocks during initial sync (MASSIVE_PROCESSING stage).
 * Optimized for throughput with synchronous_commit OFF. A range the concurrent
 * massive sync staged and claimed in this transaction is applied from its staging
 * (apply_staged_votes, db/parallel_sync.sql); any other one is processed by
 * reptracker_block_range_data.
 *
 * @param _from  First block number to process
 * @param _to    Last block number to process
 * @param _logs  Enable progress logging
 */
CREATE OR REPLACE PROCEDURE reptracker_massive_processing(
    IN _from INT,
    IN _to INT,
    IN _logs BOOLEAN
)
LANGUAGE 'plpgsql'
AS
$$
DECLARE
  __start_ts TIMESTAMPTZ;
  __end_ts   TIMESTAMPTZ;
BEGIN
  PERFORM set_config('synchronous_commit', 'OFF', false);

  IF _logs THEN
    RAISE NOTICE 'Reptracker is attempting to process a block range: <%, %>', _from, _to;
    __start_ts := clock_timestamp();
  END IF;

  -- The concurrent massive sync (db/parallel_sync.sql) staged the range and claimed
  -- it in this transaction: only its ordered, stateful part is left to run here
  IF staged_range_claimed(_from, _to) THEN
    PERFORM apply_staged_votes(_from, _to);
  ELSE
    PERFORM reptracker_block_range_data(_from, _to);
  END IF;

  IF _logs THEN
    __end_ts := clock_timestamp();
    RAISE NOTICE 'Reptracker processed block range: <%, %> successfully in % s', _from, _to, (EXTRACT(EPOCH FROM __end_ts - __start_ts));
  END IF;
END
$$;

/**
 * reptracker_single_processing()
 * ------------------------------
 * Process a single block during LIVE sync stage.
 * Uses synchronous_commit ON for data safety.
 *
 * Called for each new block after initial sync is complete.
 *
 * @param _from  Block number to process
 * @param _to    Block number to process (same as _from in LIVE mode)
 * @param _logs  Enable progress logging
 */
CREATE OR REPLACE PROCEDURE reptracker_single_processing(
    IN _from INT,
    IN _to INT,
    IN _logs BOOLEAN
)
LANGUAGE 'plpgsql'
AS
$$
DECLARE
  __start_ts TIMESTAMPTZ;
  __end_ts   TIMESTAMPTZ;
BEGIN
  PERFORM set_config('synchronous_commit', 'ON', false);

  IF _logs THEN
    RAISE DEBUG 'Reptracker processing block: %...', _from;
    __start_ts := clock_timestamp();
  END IF;

  PERFORM reptracker_block_range_data(_from, _to);

  IF _logs THEN
    __end_ts := clock_timestamp();
    RAISE DEBUG 'Reptracker processed block % successfully in % s', _from, (EXTRACT(EPOCH FROM __end_ts - __start_ts));
  END IF;
END
$$;

/**
 * continueProcessingLoop()
 * ------------------------
 * Check if the main loop should continue iterating.
 * Handles both block limit and stop signal checks.
 *
 * @param _appContext     HAF context name
 * @param _maxBlockLimit  Optional maximum block to process
 * @param _blocks_range   Current block range (NULL when waiting)
 * @returns TRUE to continue, FALSE to exit the loop
 */
CREATE OR REPLACE FUNCTION continueProcessingLoop(
    _appContext hive.context_name,
    _maxBlockLimit INT,
    _blocks_range hive.blocks_range
)
RETURNS BOOLEAN
LANGUAGE 'plpgsql'
AS
$$
BEGIN
  -- Check if we've reached the block limit
  IF _blocks_range IS NULL AND _maxBlockLimit IS NOT NULL THEN
    IF hive.app_get_current_block_num(_appContext) >= _maxBlockLimit THEN
      RAISE NOTICE 'Blocks limit reached. Exiting application main loop at processed block: %.', hive.app_get_current_block_num(_appContext);
      RETURN FALSE;
    END IF;
  END IF;

  -- Check if stop was requested
  IF NOT continueProcessing() THEN
    RAISE NOTICE 'Exiting application main loop at processed block: %.', hive.app_get_current_block_num(_appContext);
    RETURN FALSE;
  END IF;

  RETURN TRUE;
END
$$;

-- ============================================================================
-- APPLICATION ENTRY POINT
-- ============================================================================

/**
 * main()
 * ------
 * Application entry point that starts the block processing loop.
 * Called by scripts/process_blocks.sh to begin syncing.
 *
 * Behavior:
 * 1. Registers the partial index if an install skipped it (register_missing_rep_indexes())
 * 2. Enables processing via allowProcessing()
 * 3. Enters infinite loop calling hive.app_next_iteration()
 * 4. Processes each block range via reptracker_process_blocks()
 * 5. Exits when continueProcessing() returns FALSE
 *
 * To stop: Call stopProcessing() from another session and commit.
 *
 * @param _appContext    HAF context name
 * @param _maxBlockLimit Optional maximum block to process (for testing)
 */
CREATE OR REPLACE PROCEDURE main(
    IN _appContext hive.context_name,
    IN _maxBlockLimit INT = NULL
)
LANGUAGE 'plpgsql'
AS
$$
DECLARE
  _blocks_range hive.blocks_range := (0,0);
BEGIN
  -- Block until any active reputation_tracker installer releases its
  -- exclusive lock; held by this session until main() returns. A HAF older
  -- than the lock helpers (1.28.7 and older) has none: run without the lock, as
  -- install_with_app_lock.py does on such a HAF (#12).
  IF to_regprocedure('hive.acquire_app_block_processor_locks(text[])') IS NOT NULL THEN
    PERFORM hive.acquire_app_block_processor_locks(ARRAY['reputation_tracker']);
  ELSE
    RAISE WARNING 'This HAF has no hive.acquire_app_block_processor_locks; processing blocks without the reputation_tracker application lock';
  END IF;

  PERFORM register_missing_rep_indexes(_appContext);

  IF _maxBlockLimit IS NOT NULL THEN
    RAISE NOTICE 'Max block limit is specified as: %', _maxBlockLimit;
  END IF;

  PERFORM allowProcessing();

  RAISE NOTICE 'Last block processed by application: %', hive.app_get_current_block_num(_appContext);
  RAISE NOTICE 'Entering application main loop...';

  LOOP
    CALL hive.app_next_iteration(
      _appContext,
      _blocks_range,
      _override_max_batch => NULL,
      _limit => _maxBlockLimit
    );

    IF NOT continueProcessingLoop(_appContext, _maxBlockLimit, _blocks_range) THEN
      ROLLBACK;
      RETURN;
    END IF;

    IF _blocks_range IS NULL THEN
      RAISE INFO 'Waiting for next block...';
      CONTINUE;
    END IF;

    CALL reptracker_process_blocks(_appContext, _blocks_range);
  END LOOP;

  ASSERT FALSE, 'Cannot reach this point';
END
$$;

/**
 * reptracker_process_blocks()
 * ---------------------------
 * Main dispatch function for block processing.
 * Routes to either massive or single processing based on current HAF stage.
 *
 * Behavior by stage:
 * - MASSIVE_PROCESSING: Calls reptracker_massive_processing(); during the initial
 *   sync only, also requests periodic VACUUM FULL of account_reputations and
 *   active_votes (never of the insert-only permlinks)
 * - LIVE: Calls reptracker_single_processing(); the first LIVE iteration once
 *   hive.is_instance_ready() holds calls finish_initial_sync(), so later catch-ups
 *   request no rewrite
 *
 * @param _context_name  HAF context name (typically schema name)
 * @param _block_range   Range of blocks to process (first_block, last_block)
 * @param _logs          Enable progress logging (default: true)
 */
DO $$
DECLARE
  __schema_name VARCHAR;
BEGIN
  SHOW SEARCH_PATH INTO __schema_name;

  EXECUTE format(
    $BODY$
      CREATE OR REPLACE PROCEDURE %I.reptracker_process_blocks(
        _context_name hive.context_name,
        _block_range hive.blocks_range,
        _logs BOOLEAN = true
      )
      LANGUAGE 'plpgsql'
      AS
      $pb$
      BEGIN
        IF hive.get_current_stage_name(_context_name) = 'MASSIVE_PROCESSING' THEN
          CALL reptracker_massive_processing(_block_range.first_block, _block_range.last_block, _logs);
          -- HAF re-enters MASSIVE_PROCESSING for catch-ups; a VACUUM FULL there would
          -- block processing on its exclusive lock
          IF NOT is_initial_sync_finished() THEN
            PERFORM hive.app_request_table_vacuum('%s', 'account_reputations', interval '10 minutes');
            PERFORM hive.app_request_table_vacuum('%s', 'active_votes', interval '10 minutes');
          END IF;
          RETURN;
        END IF;

        -- An early-processing context can reach the LIVE stage near the end of HAF's
        -- massive sync, before HAF has restored its indexes: the freeze vacuums and,
        -- on a HAF that does not build the partial index itself, the CREATE INDEX on
        -- hafd.operations, which blocks hived's inserts, wait for HAF
        IF NOT is_initial_sync_finished() AND hive.is_instance_ready() THEN
          PERFORM finish_initial_sync('%s');
        END IF;

        -- A HAF that builds the registered index may not have built it yet; block
        -- processing reads correctly without it
        IF NOT does_haf_build_rep_indexes() AND NOT do_rep_indexes_exist() AND hive.is_instance_ready() THEN
          PERFORM create_rep_indexes();
        END IF;
        CALL reptracker_single_processing(_block_range.first_block, _block_range.last_block, _logs);
      END
      $pb$
    $BODY$, __schema_name, __schema_name, __schema_name, __schema_name);
END
$$;


/**
 * process_blocks()
 * ----------------
 * Entry point for the generic HAF block-processing driver (haf_app_driver.py,
 * haf#341): processes one range delivered by hive.app_next_iteration. The driver
 * owns the transaction, so this must not COMMIT.
 *
 * @param _block_range  Range of blocks to process
 */
DO $$
DECLARE
  __schema_name VARCHAR;
  __owning_app TEXT;
  __app_name TEXT := 'reputation_tracker';
  __old_paused BOOLEAN;
BEGIN
  SHOW SEARCH_PATH INTO __schema_name;

  EXECUTE format(
    $BODY$
      CREATE OR REPLACE PROCEDURE %I.process_blocks( _block_range hive.blocks_range )
      LANGUAGE 'plpgsql'
      SET search_path = %I, pg_catalog
      AS
      $pb$
      -- the application's procedures use unqualified names; the legacy loop got
      -- its search_path from process_blocks.sh, the driver's connection has none
      BEGIN
        CALL %I.reptracker_process_blocks( %L, _block_range );
      END
      $pb$
    $BODY$, __schema_name, __schema_name, __schema_name, __schema_name);

  -- Register with the HAF application registry so a generic driver can run
  -- this application and other applications can declare dependencies on it.
  -- A HAF older than haf#341 (1.28.7 and older) has no registry: install anyway and leave the
  -- block processing to the legacy main() loop. scripts/process_blocks.sh
  -- checks the registry before it starts the driver, so the two agree (#12).
  -- PL/pgSQL plans the query below only when it runs, so this check is enough.
  IF to_regclass('hafd.applications') IS NULL THEN
    RAISE WARNING 'This HAF has no application registry (older than haf#341); not registering %. Block processing will use the legacy main() loop', __schema_name;
    RETURN;
  END IF;

  -- Registered under the name of its block-processor lock, 'reputation_tracker'
  -- (scripts/install_app.sh, main(), scripts/process_blocks.sh, and hivemind,
  -- which depends on it). HAF's lock helpers look the app up in the registry by
  -- the lock name, to refuse holding or skipping an install for an app whose
  -- entry procedure is gone (haf#403); under the schema name they never find it
  -- (#23).
  --
  -- An embedding application may re-register this context as part of its own
  -- context group afterwards (it must first unregister whichever of the two
  -- names holds it). On a re-install under such an application the context
  -- already belongs to it, and registering would fail: leave the embedding
  -- registration in place.
  SELECT a.name INTO __owning_app
  FROM hafd.applications a
  WHERE a.name NOT IN ( __app_name, __schema_name ) AND a.contexts @> ARRAY[ __schema_name::TEXT ];
  IF __owning_app IS NOT NULL THEN
    RAISE NOTICE 'Context % already belongs to application %; keeping that registration', __schema_name, __owning_app;
    RETURN;
  END IF;

  -- One name, one row: a second reputation tracker in this database (another
  -- schema) keeps the schema name rather than take the first one's registration.
  -- Both share the 'reputation_tracker' lock, so HAF checks the first one's
  -- entry procedure for the second one's processing too.
  IF EXISTS ( SELECT 1 FROM hafd.applications a WHERE a.name = __app_name AND NOT a.contexts @> ARRAY[ __schema_name::TEXT ] ) THEN
    RAISE WARNING 'Application % is registered for another reputation tracker; registering % under its schema name. HAF checks the other one''s entry procedure when this one takes the shared reputation_tracker lock', __app_name, __schema_name;
    __app_name := __schema_name;
  END IF;

  -- Installs before #23 registered under the schema name. While that row holds
  -- the context, app_register would take it for an embedding and skip, so it is
  -- moved: unregistered, then registered under the new name in the same
  -- transaction, paused if it was. Dependencies on or of the old row would be
  -- dropped with it (they cascade), and only their owners can declare them
  -- again: such a row keeps its name.
  SELECT a.paused INTO __old_paused
  FROM hafd.applications a
  WHERE a.name = __schema_name AND a.contexts = ARRAY[ __schema_name::TEXT ];
  IF __app_name <> __schema_name AND __old_paused IS NOT NULL THEN
    IF EXISTS ( SELECT 1 FROM hafd.application_dependencies d WHERE __schema_name IN ( d.application, d.depends_on ) ) THEN
      RAISE WARNING 'Application % has registry dependencies; keeping that name. HAF''s check for a missing entry procedure will not apply to it until they are moved to %', __schema_name, __app_name;
      __app_name := __schema_name;
    ELSE
      PERFORM hive.app_unregister( __schema_name );
    END IF;
  END IF;

  PERFORM hive.app_register( __app_name, ARRAY[ __schema_name ]::hive.contexts_group, __schema_name || '.process_blocks' );
  IF __app_name <> __schema_name AND __old_paused THEN
    PERFORM hive.app_pause( __app_name );
  END IF;
END
$$;

RESET ROLE;
