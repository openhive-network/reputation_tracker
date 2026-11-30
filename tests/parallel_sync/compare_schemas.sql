-- The concurrent massive sync's schema (:parallel) against the serial one's (:serial):
-- the same block, the same account_reputations row for row, and the same active_votes
-- row for row with the permlink as text (permlink_id is a surrogate key, assigned in
-- whatever order the stagings inserted the permlinks). Raises on the first difference.
--
--   psql -v serial=<schema> -v parallel=<schema> -f compare_schemas.sql

\set ON_ERROR_STOP on

SELECT
  hive.app_get_current_block_num(:'serial') AS serial_block,
  hive.app_get_current_block_num(:'parallel') AS parallel_block \gset
SELECT :serial_block = :parallel_block AS same_block \gset
\if :same_block
\echo same block: :serial_block
\else
\echo blocks differ: :serial  :serial_block, :parallel  :parallel_block
SELECT 1/0 AS blocks_differ;
\endif

-- Explicit columns: HAF adds hive_rowid to registered tables, which differs between syncs.
CREATE TEMP VIEW serial_reputations AS
  SELECT account_id, reputation, is_implicit FROM :"serial".account_reputations;
CREATE TEMP VIEW parallel_reputations AS
  SELECT account_id, reputation, is_implicit FROM :"parallel".account_reputations;
CREATE TEMP VIEW serial_votes AS
  SELECT av.author_id, av.voter_id, p.permlink, av.rshares
  FROM :"serial".active_votes av JOIN :"serial".permlinks p ON p.permlink_id = av.permlink_serial_id;
CREATE TEMP VIEW parallel_votes AS
  SELECT av.author_id, av.voter_id, p.permlink, av.rshares
  FROM :"parallel".active_votes av JOIN :"parallel".permlinks p ON p.permlink_id = av.permlink_serial_id;

SELECT
  (SELECT count(*) FROM :"serial".account_reputations) AS serial_accounts,
  (SELECT count(*) FROM :"parallel".account_reputations) AS parallel_accounts,
  (SELECT count(*) FROM (
     (TABLE serial_reputations EXCEPT ALL TABLE parallel_reputations)
     UNION ALL
     (TABLE parallel_reputations EXCEPT ALL TABLE serial_reputations)) d) AS accounts_differing,
  (SELECT count(*) FROM :"serial".active_votes) AS serial_votes,
  (SELECT count(*) FROM :"parallel".active_votes) AS parallel_votes,
  (SELECT count(*) FROM (
     (TABLE serial_votes EXCEPT ALL TABLE parallel_votes)
     UNION ALL
     (TABLE parallel_votes EXCEPT ALL TABLE serial_votes)) d) AS votes_differing \gset

\echo account_reputations: :serial_accounts serial, :parallel_accounts concurrent, :accounts_differing differing
\echo active_votes: :serial_votes serial, :parallel_votes concurrent, :votes_differing differing
SELECT :serial_accounts > 0 AND :serial_votes > 0 AND :accounts_differing = 0 AND :votes_differing = 0 AS equal \gset
\if :equal
\echo the concurrent massive sync equals the serial one
\else
SELECT 'serial only' AS side, * FROM (TABLE serial_reputations EXCEPT ALL TABLE parallel_reputations) d LIMIT 10;
SELECT 'concurrent only' AS side, * FROM (TABLE parallel_reputations EXCEPT ALL TABLE serial_reputations) d LIMIT 10;
SELECT 'serial only' AS side, * FROM (TABLE serial_votes EXCEPT ALL TABLE parallel_votes) d LIMIT 10;
SELECT 'concurrent only' AS side, * FROM (TABLE parallel_votes EXCEPT ALL TABLE serial_votes) d LIMIT 10;
SELECT 1/0 AS schemas_differ;
\endif
