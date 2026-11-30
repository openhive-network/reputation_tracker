/**
 * Concurrent massive sync
 * =======================
 *
 * The SQL half of scripts/reptracker_parallel.py, haf_app_driver.py's range
 * processor when REPTRACKER_SYNC_PARALLELISM is above 1 (scripts/process_blocks.sh).
 * Everything here is per schema, and every entry point runs with its search_path
 * pinned to the schema it is installed in.
 *
 * Reputation cannot be split by account (a vote's effect on its author depends on
 * the voter's reputation at that moment) and ranges cannot be applied independently
 * (a vote's previous rshares come from active_votes as the earlier ranges left it).
 * So a range is split in two:
 *
 *   - staging, state-free and run for several ranges ahead at once on worker
 *     connections, each in transactions of its own: the range's new permlinks are
 *     inserted (stage_vote_permlinks), then its operations are read, parsed,
 *     resolved to ids and ranked per (author, voter, permlink) and per post
 *     (stage_vote_operations), the PHASE 1-3 of reptracker_block_range_data, into
 *     the shared table staged_votes;
 *   - applying, in range order in the driver's transaction, the one whose commit
 *     moves the HAF context: previous votes from active_votes, active_votes'
 *     updates and calculate_account_reputations (apply_staged_votes, the PHASE 3-6
 *     of reptracker_block_range_data). reptracker_massive_processing applies a
 *     range from the staging only when the driver's transaction claimed it
 *     (claim_staged_range); otherwise it runs reptracker_block_range_data.
 *
 * Crash safety: nothing staged is reputation state. A range is applied once, in the
 * transaction that moves the context past it; a range staged ahead of the context
 * and never applied is deleted once the context has passed its first block, and the
 * staging is UNLOGGED, so a crash recovery empties it with its marker. The permlinks
 * a staging inserted stay: permlinks is a dictionary of irreversible blocks' names,
 * which the serial path inserts again with ON CONFLICT DO NOTHING.
 *
 * Staging reads hafd.operations and hafd.accounts, never the context's views: those
 * show blocks up to the context's committed block only, and a driver transaction
 * attaching or detaching the context holds them locked. For a range up to HAF's
 * irreversible block (a range past it is not staged) they return what the detached
 * context's operations_view and accounts_view return for it.
 */

SET ROLE reptracker_owner;

-- ============================================================================
-- SHARED STAGING
-- ============================================================================

/**
 * staged_ranges / staged_votes
 * ----------------------------
 * A row in staged_ranges per range whose staging is complete, committed with its
 * rows in staged_votes, which hold the columns of reptracker_block_range_data's
 * ranked_data that its later phases read (votes, and the latest delete or payout
 * of each post). UNLOGGED: they hold no synced state, and a crash recovery
 * empties both together. Not registered with the context: a fork never reverts a
 * massive-sync range.
 */
CREATE UNLOGGED TABLE IF NOT EXISTS staged_ranges
(
  first_block INT NOT NULL,
  last_block  INT NOT NULL,

  CONSTRAINT pk_staged_ranges PRIMARY KEY (first_block, last_block)
);

CREATE UNLOGGED TABLE IF NOT EXISTS staged_votes
(
  first_block            INT      NOT NULL, -- the staged range, as in staged_ranges
  last_block             INT      NOT NULL,
  author_id              INT      NOT NULL,
  voter_id               INT,
  permlink_id            INT,
  rshares                BIGINT,
  source_op              BIGINT   NOT NULL,
  op_type_id             SMALLINT NOT NULL,
  row_num                BIGINT   NOT NULL,
  prev_rshares           BIGINT,
  prev_source_op         BIGINT   NOT NULL,
  last_delete_source_op  BIGINT,
  final_delete_source_op BIGINT
);
CREATE INDEX IF NOT EXISTS staged_votes_range_idx ON staged_votes (first_block, last_block);

/**
 * staged_range_complete()
 * -----------------------
 * Whether the staging of exactly _first.._last is complete.
 */
CREATE OR REPLACE FUNCTION staged_range_complete(_first INT, _last INT)
RETURNS BOOLEAN
LANGUAGE sql STABLE
AS
$$
  SELECT EXISTS (SELECT FROM staged_ranges r WHERE r.first_block = _first AND r.last_block = _last);
$$;

/**
 * stage_vote_permlinks()
 * ----------------------
 * Inserts the permlinks of _first.._last's vote, delete and payout operations, in a
 * transaction of its own that the caller commits before stage_vote_operations, so
 * that concurrent stagings wait for each other's permlinks only for the length of
 * this statement. Inserted in permlink order, as reptracker_block_range_data does,
 * so that two inserts sharing permlinks never deadlock.
 *
 * Does nothing past HAF's irreversible block, or while the context is attached:
 * attaching a forking context creates triggers on permlinks, so once the ROW
 * EXCLUSIVE lock is held, the context is either attached in a committed
 * transaction (seen here) or will be attached after this one.
 */
CREATE OR REPLACE FUNCTION stage_vote_permlinks(_first INT, _last INT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __op_vote   INT := reptracker_backend.op_effective_comment_vote();
  __op_delete INT := reptracker_backend.op_delete_comment();
  __op_payout INT := reptracker_backend.op_comment_payout_update();
BEGIN
  IF _last > hive.app_get_irreversible_block() THEN
    RETURN;
  END IF;

  LOCK TABLE permlinks IN ROW EXCLUSIVE MODE;
  IF hive.app_context_is_attached(current_schema()) THEN
    RETURN;
  END IF;

  PERFORM set_config('synchronous_commit', 'OFF', true);
  INSERT INTO permlinks (permlink)
  SELECT DISTINCT p.permlink
  FROM hafd.operations ho
  CROSS JOIN LATERAL reptracker_backend.process_deleted_comment_operation(ho.body_value) AS p
  WHERE ho.op_type_id IN (__op_vote, __op_delete, __op_payout)
    AND hafd.operation_id_to_block_num(ho.id) BETWEEN _first AND _last
  ORDER BY p.permlink
  ON CONFLICT (permlink) DO NOTHING;
END
$$;

/**
 * stage_vote_operations()
 * -----------------------
 * Stages _first.._last into staged_votes and marks it complete, in a transaction
 * of its own that the caller commits, after stage_vote_permlinks for the range.
 * Returns whether the range is staged: FALSE, having staged nothing, past HAF's
 * irreversible block. A range already staged is not staged again.
 *
 * The statement is PHASE 1-3 of reptracker_block_range_data (db/process_block_range.sql)
 * over hafd.operations and hafd.accounts; a change to those phases is made in both.
 * Raises when a permlink of the range is missing (stage_vote_permlinks skipped it,
 * the context being attached), so that no partial range is marked complete.
 *
 * Before staging, deletes the ranges starting at or before the context's committed
 * block, which no driver transaction can claim any more: applied ones, and ranges
 * staged ahead on a guess the driver did not deliver.
 */
CREATE OR REPLACE FUNCTION stage_vote_operations(_first INT, _last INT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
SET from_collapse_limit = 16
SET join_collapse_limit = 16
SET jit = OFF
SET plan_cache_mode = force_custom_plan
AS
$$
DECLARE
  __op_vote   INT := reptracker_backend.op_effective_comment_vote();
  __op_delete INT := reptracker_backend.op_delete_comment();
  __op_payout INT := reptracker_backend.op_comment_payout_update();
  __passed    INT := hive.app_get_current_block_num(current_schema());
BEGIN
  IF _last > hive.app_get_irreversible_block() THEN
    RETURN FALSE;
  END IF;

  PERFORM set_config('synchronous_commit', 'OFF', true);

  -- One cleanup at a time: concurrent ones would wait on each other's row locks.
  IF pg_try_advisory_xact_lock(hashtext(current_schema() || '.staged_ranges cleanup')) THEN
    DELETE FROM staged_ranges WHERE first_block <= __passed;
    DELETE FROM staged_votes WHERE first_block <= __passed;
  END IF;

  -- Serialises two stagings of one range (a worker of a coordinator that died,
  -- still running when the range is staged again). An aborted staging leaves no row.
  PERFORM pg_advisory_xact_lock(hashtext(current_schema() || '.staged_ranges'), hashtext(format('%s:%s', _first, _last)));
  IF staged_range_complete(_first, _last) THEN
    RETURN TRUE;
  END IF;

  INSERT INTO staged_votes
    (first_block, last_block, author_id, voter_id, permlink_id, rshares, source_op, op_type_id, row_num,
     prev_rshares, prev_source_op, last_delete_source_op, final_delete_source_op)
  WITH
  operations_in_range AS MATERIALIZED (
    SELECT
      ho.body_value,
      ho.op_type_id,
      ho.id AS source_op
    FROM hafd.operations ho
    WHERE ho.op_type_id IN (__op_vote, __op_delete, __op_payout)
      AND hafd.operation_id_to_block_num(ho.id) BETWEEN _first AND _last
  ),
  vote_operations_raw AS MATERIALIZED (
    SELECT
      (p.ev).author,
      (p.ev).voter,
      (p.ev).permlink,
      (p.ev).rshares,
      ov.op_type_id,
      ov.source_op
    FROM operations_in_range ov
    CROSS JOIN LATERAL (
      SELECT
        CASE
          WHEN ov.op_type_id = __op_vote THEN
            reptracker_backend.process_effective_vote_operation(ov.body_value)
          ELSE
            reptracker_backend.process_deleted_comment_operation(ov.body_value)
        END AS ev
      OFFSET 0
    ) AS p
  ),
  vote_operations AS (
    SELECT
      author_acc.id AS author_id,
      voter_acc.id AS voter_id,
      pl.permlink_id,
      vo.rshares,
      vo.op_type_id,
      vo.source_op
    FROM vote_operations_raw vo
    CROSS JOIN LATERAL (SELECT ha.id FROM hafd.accounts ha WHERE ha.name = vo.author LIMIT 1) author_acc
    LEFT JOIN LATERAL (SELECT ha.id FROM hafd.accounts ha WHERE ha.name = vo.voter LIMIT 1) voter_acc ON TRUE
    -- LEFT, so that a missing permlink is caught below rather than drop its operation
    LEFT JOIN LATERAL (SELECT p.permlink_id FROM permlinks p WHERE p.permlink = vo.permlink LIMIT 1) pl ON TRUE
  ),
  ranked_data AS MATERIALIZED (
    SELECT
      author_id,
      voter_id,
      permlink_id,
      rshares,
      source_op,
      op_type_id,
      ROW_NUMBER() OVER voter_ops AS row_num,
      LEAD(rshares) OVER voter_ops AS prev_rshares,
      COALESCE(LEAD(source_op) OVER voter_ops, 0) AS prev_source_op,
      max(source_op) FILTER (WHERE op_type_id != __op_vote) OVER post_ops_so_far AS last_delete_source_op,
      max(source_op) FILTER (WHERE op_type_id != __op_vote) OVER post_ops AS final_delete_source_op
    FROM vote_operations
    WINDOW
      voter_ops AS (PARTITION BY author_id, voter_id, permlink_id ORDER BY source_op DESC),
      post_ops AS (PARTITION BY author_id, permlink_id),
      post_ops_so_far AS (PARTITION BY author_id, permlink_id ORDER BY source_op)
  )
  SELECT
    _first, _last, author_id, voter_id, permlink_id, rshares, source_op, op_type_id, row_num,
    prev_rshares, prev_source_op, last_delete_source_op, final_delete_source_op
  FROM ranked_data
  -- What apply_staged_votes reads: every vote, and each post's latest delete or payout
  WHERE op_type_id = __op_vote OR row_num = 1;

  IF EXISTS (SELECT FROM staged_votes WHERE first_block = _first AND last_block = _last AND permlink_id IS NULL) THEN
    RAISE EXCEPTION 'reptracker: blocks %..% have permlinks that are not in permlinks; not staged', _first, _last
      USING HINT = 'stage_vote_permlinks skips a range while the context is attached; the range is processed serially.';
  END IF;

  INSERT INTO staged_ranges (first_block, last_block) VALUES (_first, _last);

  -- The driver's apply plans its joins on these statistics. One ANALYZE at a time:
  -- they would wait for each other.
  IF pg_try_advisory_xact_lock(hashtext(current_schema() || '.staged_votes analyze')) THEN
    ANALYZE staged_votes;
  END IF;
  RETURN TRUE;
END
$$;

/**
 * release_staging()
 * -----------------
 * Empties the staging once massive sync is over: it would otherwise keep the last
 * ranges staged ahead for good. A staging still running when this runs finds the
 * context attached or the range applied, and stages nothing that is ever claimed.
 */
CREATE OR REPLACE FUNCTION release_staging()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  IF EXISTS (SELECT FROM staged_ranges) OR pg_relation_size('staged_votes') > 0 THEN
    TRUNCATE staged_ranges, staged_votes;
  END IF;
END
$$;

-- ============================================================================
-- DRIVER TRANSACTION
-- ============================================================================

/**
 * begin_parallel_range()
 * ----------------------
 * In the driver's transaction, before anything waits for a staging: whether
 * _first.._last may be applied from the staging. FALSE leaves the range to the
 * serial path, and tells the coordinator not to wait for any worker:
 *   - outside massive sync, where it also empties the staging (release_staging);
 *   - while the context is attached;
 *   - when this transaction holds a lock on a relation of the schema that a
 *     staging would wait for (HAF attaching or detaching the context in it creates
 *     or drops the tables' triggers): the coordinator would wait for the staging,
 *     which would wait for this transaction.
 */
CREATE OR REPLACE FUNCTION begin_parallel_range(_first INT, _last INT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __context hive.context_name := current_schema();
BEGIN
  IF hive.get_current_stage_name(__context) <> 'MASSIVE_PROCESSING' THEN
    PERFORM release_staging();
    RETURN FALSE;
  END IF;

  RETURN NOT (
    hive.app_context_is_attached(__context)
    OR EXISTS (
      SELECT FROM pg_locks l
      JOIN pg_class c ON c.oid = l.relation
      WHERE l.pid = pg_backend_pid()
        AND l.locktype = 'relation'
        AND l.granted
        AND c.relnamespace = current_schema()::regnamespace
        AND l.mode IN ('ShareLock', 'ShareRowExclusiveLock', 'ExclusiveLock', 'AccessExclusiveLock')
    )
  );
END
$$;

/**
 * claim_staged_range()
 * --------------------
 * In the driver's transaction, once the coordinator has waited for the range's
 * staging: when exactly _first.._last is staged, marks it for this transaction, so
 * that reptracker_massive_processing applies it from the staging
 * (staged_range_claimed), and returns TRUE.
 */
CREATE OR REPLACE FUNCTION claim_staged_range(_first INT, _last INT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  IF NOT staged_range_complete(_first, _last) THEN
    RETURN FALSE;
  END IF;
  PERFORM set_config('reptracker.claimed_staged_range', format('%s:%s:%s', current_schema(), _first, _last), true);
  RETURN TRUE;
END
$$;

/**
 * staged_range_claimed()
 * ----------------------
 * Whether this transaction's claim_staged_range claimed _first.._last of the
 * schema it runs in.
 */
CREATE OR REPLACE FUNCTION staged_range_claimed(_first INT, _last INT)
RETURNS BOOLEAN
LANGUAGE sql STABLE
AS
$$
  SELECT COALESCE(current_setting('reptracker.claimed_staged_range', true), '')
       = format('%s:%s:%s', current_schema(), _first, _last);
$$;

/**
 * apply_staged_votes()
 * --------------------
 * Applies the staged range _first.._last: PHASE 3-6 of reptracker_block_range_data
 * (db/process_block_range.sql) over its ranked_data as staged, then
 * calculate_account_reputations. A change to those phases is made in both.
 */
CREATE OR REPLACE FUNCTION apply_staged_votes(_first INT, _last INT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET from_collapse_limit = 16
SET join_collapse_limit = 16
SET jit = OFF
SET plan_cache_mode = force_custom_plan
AS
$$
DECLARE
  __rep_change INT := 0;
  __delete_votes INT;
  __upsert_votes INT;
  __author_ids INT[];
  __voter_ids INT[];
  __rshares BIGINT[];
  __prev_rshares BIGINT[];
  __op_vote INT := reptracker_backend.op_effective_comment_vote();
BEGIN
  IF NOT staged_range_complete(_first, _last) THEN
    RAISE EXCEPTION 'reptracker: blocks %..% are not staged', _first, _last;
  END IF;

  WITH
  ranked_data AS MATERIALIZED (
    SELECT
      sv.author_id,
      sv.voter_id,
      sv.permlink_id,
      sv.rshares,
      sv.source_op,
      sv.op_type_id,
      sv.row_num,
      sv.prev_rshares,
      sv.prev_source_op,
      sv.last_delete_source_op,
      sv.final_delete_source_op
    FROM staged_votes sv
    WHERE sv.first_block = _first AND sv.last_block = _last
  ),
  find_prev_votes_in_table AS (
    SELECT
      q.author_id,
      q.voter_id,
      q.permlink_id,
      q.rshares,
      COALESCE(q.prev_rshares, av.rshares, 0) AS prev_rshares,
      q.source_op,
      q.prev_source_op,
      q.last_delete_source_op,
      q.row_num
    FROM ranked_data q
    LEFT JOIN active_votes av ON
      q.prev_rshares IS NULL AND
      q.author_id = av.author_id AND
      q.voter_id = av.voter_id AND
      q.permlink_id = av.permlink_serial_id
    WHERE q.op_type_id = __op_vote
  ),
  check_if_prev_balances_canceled AS (
    SELECT
      ja.author_id,
      ja.voter_id,
      ja.permlink_id,
      ja.rshares,
      ja.source_op,
      CASE
        WHEN ja.prev_rshares != 0
          AND (ja.last_delete_source_op IS NULL OR ja.last_delete_source_op < ja.prev_source_op)
          THEN ja.prev_rshares
        ELSE 0
      END AS prev_rshares,
      ja.row_num
    FROM find_prev_votes_in_table ja
  ),
  delete_votes AS (
    DELETE FROM active_votes av
    USING ranked_data dp
    WHERE
      av.author_id = dp.author_id AND
      av.permlink_serial_id = dp.permlink_id AND
      dp.op_type_id != __op_vote AND
      dp.row_num = 1
    RETURNING av.author_id, av.permlink_serial_id
  ),
  upsert_votes AS (
    INSERT INTO active_votes AS av
      (author_id, voter_id, permlink_serial_id, rshares)
    SELECT
      uv.author_id,
      uv.voter_id,
      uv.permlink_id,
      uv.rshares
    FROM ranked_data uv
    WHERE
      uv.row_num = 1 AND
      uv.op_type_id = __op_vote AND
      (uv.final_delete_source_op IS NULL OR uv.final_delete_source_op < uv.source_op)
    ON CONFLICT ON CONSTRAINT pk_active_votes DO UPDATE SET
      rshares = EXCLUDED.rshares
    RETURNING av.author_id, av.voter_id, av.permlink_serial_id
  ),
  votes_to_process AS (
    SELECT
      array_agg(author_id ORDER BY source_op) AS author_ids,
      array_agg(voter_id ORDER BY source_op) AS voter_ids,
      array_agg(rshares ORDER BY source_op) AS rshares,
      array_agg(prev_rshares ORDER BY source_op) AS prev_rshares,
      count(*) AS vote_count
    FROM check_if_prev_balances_canceled
  )
  SELECT
    (SELECT count(*) FROM delete_votes),
    (SELECT count(*) FROM upsert_votes),
    vtp.vote_count,
    vtp.author_ids,
    vtp.voter_ids,
    vtp.rshares,
    vtp.prev_rshares
  INTO __delete_votes, __upsert_votes, __rep_change, __author_ids, __voter_ids, __rshares, __prev_rshares
  FROM votes_to_process vtp;

  PERFORM reptracker_backend.calculate_account_reputations(
    __author_ids,
    __voter_ids,
    __rshares,
    __prev_rshares
  );
END
$$;

-- The entry points the coordinator calls on its own connections and in the driver's
-- transaction resolve the schema's tables and functions whoever calls them; pg_temp,
-- not named, is still searched first for relations.
DO $$
DECLARE
  __schema_name TEXT := current_schema();
  __function TEXT;
BEGIN
  FOREACH __function IN ARRAY ARRAY[
    'staged_range_complete(INT, INT)',
    'stage_vote_permlinks(INT, INT)',
    'stage_vote_operations(INT, INT)',
    'begin_parallel_range(INT, INT)',
    'claim_staged_range(INT, INT)'
  ] LOOP
    EXECUTE format('ALTER FUNCTION %I.%s SET search_path = %I, pg_catalog', __schema_name, __function, __schema_name);
  END LOOP;
END
$$;

RESET ROLE;
