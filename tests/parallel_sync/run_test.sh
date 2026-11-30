#!/bin/bash
# The concurrent massive sync (scripts/reptracker_parallel.py, db/parallel_sync.sql) against the
# serial one, on a database where the serial sync has already synced the reputation tracker in
# --serial-schema (reptracker_app):
#
#   1. installs a second reputation tracker in schema reptracker_parallel (registered under its
#      schema name, the first one holding reputation_tracker);
#   2. syncs it to the serial schema's block with haf_app_driver.py and the concurrent range
#      processor, as scripts/process_blocks.sh runs it with REPTRACKER_SYNC_PARALLELISM above 1,
#      interrupted twice: first the worker backends of stagings held on a lock are killed (their
#      ranges are processed serially, the sync goes on), then the driver process itself is
#      killed while it applies a range with ranges staged ahead of it (nothing of that range is
#      committed; started again, the driver applies it once, from the staging); more than one
#      staging must be seen running at once;
#   3. compares its account_reputations and active_votes with the serial schema's
#      (compare_schemas.sql);
#   4. uninstalls reptracker_parallel and reinstalls the serial schema (the second install
#      repointed the shared reptracker_endpoints and reptracker_backend at reptracker_parallel).
#
# Needs haf_app_driver.py (with --process-python) on PATH, psql, and python3 with psycopg2.
#
#   tests/parallel_sync/run_test.sh --postgres-url=URL [--source-dir=DIR] [--parallelism=N]
#                                   [--serial-schema=NAME]
#
# URL connects as a role that may install the application (haf_admin); DIR holds the sources to
# install from (scripts/, db/, ...), by default this checkout.

set -euo pipefail

SOURCE_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
POSTGRES_URL=""
PARALLELISM=4
SERIAL_SCHEMA=reptracker_app

SCHEMA=reptracker_parallel
APPLICATION_NAME=reptracker_parallel_test
LOCKER_NAME=reptracker_parallel_test_lock

while [ $# -gt 0 ]; do
    case "$1" in
        --postgres-url=*) POSTGRES_URL="${1#*=}" ;;
        --source-dir=*) SOURCE_DIR="${1#*=}" ;;
        --parallelism=*) PARALLELISM="${1#*=}" ;;
        --serial-schema=*) SERIAL_SCHEMA="${1#*=}" ;;
        *) echo "ERROR: '$1' is not a valid option"; exit 2 ;;
    esac
    shift
done
[ -n "$POSTGRES_URL" ] || { echo "ERROR: --postgres-url is required"; exit 2; }

with_params() {
    case "$1" in
        *\?*) echo "$1&$2" ;;
        *) echo "$1?$2" ;;
    esac
}

# The workers inherit the driver's connection options: its role, and no NOTICE per range.
DRIVER_URL="$(with_params "$POSTGRES_URL" "application_name=$APPLICATION_NAME&options=-c%20role%3Dreptracker_owner%20-c%20client_min_messages%3Dwarning")"

q() { psql "$POSTGRES_URL" -v ON_ERROR_STOP=on -X -q "$@"; }

current_block() { q -Atc "SELECT hive.app_get_current_block_num('$1')"; }

# wait_for SECONDS WHAT SQL: until SQL returns t.
wait_for() {
    local deadline=$((SECONDS + $1)) what="$2" sql="$3"
    until [ "$(q -Atc "$sql")" = t ]; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "timed out after $1s waiting for $what"
            return 1
        fi
        sleep 0.5
    done
}

# Run as "${DRIVER[@]}" --stop-at-block=N, never through a function: started with &, $! is then
# the driver process itself (env execs it), which the test kills.
DRIVER=(env REPTRACKER_SCHEMA="$SCHEMA" REPTRACKER_SYNC_PARALLELISM="$PARALLELISM"
        PYTHONPATH="$SOURCE_DIR/scripts${PYTHONPATH:+:$PYTHONPATH}"
        haf_app_driver.py --app="$SCHEMA" --postgres-url="$DRIVER_URL" --lock=reputation_tracker
        --startup-marker='' --server-messages=WARNING --retry-delay=1
        --process-python=reptracker_parallel:process_blocks)

driver_pid=""
locker_pid=""
sampler_pid=""
installed=""
work_dir="$(mktemp -d)"

# hold_lock TABLE MODE: in a session of its own until release_lock.
hold_lock() {
    psql "$(with_params "$POSTGRES_URL" "application_name=$LOCKER_NAME&options=-c%20role%3Dreptracker_owner")" -X -q -v ON_ERROR_STOP=on \
        -c "BEGIN" -c "LOCK TABLE $1 IN $2 MODE" -c "SELECT pg_sleep(3600)" > /dev/null 2>&1 &
    locker_pid=$!
    wait_for 120 "the lock on $1" \
        "SELECT EXISTS (SELECT FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
          WHERE a.application_name = '$LOCKER_NAME' AND l.relation = '$1'::regclass AND l.granted)"
}

release_lock() {
    q -Atc "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = '$LOCKER_NAME'" > /dev/null
    wait "$locker_pid" 2> /dev/null || true
    locker_pid=""
}

# The test's backends waiting for the lock on TABLE.
waiting_on() {
    echo "SELECT l.pid FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
          WHERE a.application_name = '$APPLICATION_NAME' AND l.relation = '$1'::regclass AND NOT l.granted"
}

# The most stagings seen running at once, written to $1 whenever it grows.
sample_concurrency() {
    local max=0 n
    echo 0 > "$1"
    while :; do
        n="$(q -Atc "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$APPLICATION_NAME'
                     AND state = 'active' AND query LIKE '%stage_vote_%'" 2> /dev/null || echo 0)"
        if [ "$n" -gt "$max" ]; then max=$n; echo "$max" > "$1"; fi
        sleep 0.2
    done
}

# install_app.sh loads scripts/set_version_in_sql.pgsql, which is generated, not committed.
# Generate it only when absent: the AIDEV checks stage the source without .git and write it.
if [ ! -f "$SOURCE_DIR/scripts/set_version_in_sql.pgsql" ]; then
    bash "$SOURCE_DIR/scripts/generate_version_sql.sh" "$SOURCE_DIR"
fi

cleanup() {
    local pid
    for pid in "$driver_pid" "$sampler_pid"; do
        [ -n "$pid" ] && kill -9 "$pid" 2> /dev/null && wait "$pid" 2> /dev/null
    done
    [ -n "$locker_pid" ] && release_lock
    rm -rf "$work_dir"
    [ -n "$installed" ] || return 0
    echo "== uninstall $SCHEMA, reinstall $SERIAL_SCHEMA"
    q -c "SET ROLE reptracker_owner; SELECT hive.app_unregister('$SCHEMA') FROM hafd.applications WHERE name = '$SCHEMA'" > /dev/null
    bash "$SOURCE_DIR/scripts/uninstall_app.sh" --postgres-url="$POSTGRES_URL" --schema="$SCHEMA" > /dev/null
    bash -e "$SOURCE_DIR/scripts/install_app.sh" --postgres-url="$POSTGRES_URL" --schema="$SERIAL_SCHEMA" > /dev/null
}
trap cleanup EXIT

stop_at="$(current_block "$SERIAL_SCHEMA")"
[ "$stop_at" -gt 0 ] || { echo "$SERIAL_SCHEMA has not processed any block"; exit 1; }
if [ "$(q -Atc "SELECT to_regnamespace('$SCHEMA') IS NOT NULL")" = t ]; then
    echo "schema $SCHEMA exists already; this test installs its own"
    exit 1
fi
# Two interruptions well inside the range, 40% and 70% of the way.
first_stop=$((stop_at * 2 / 5))
second_stop=$((stop_at * 7 / 10))

echo "== install $SCHEMA"
installed=yes
bash -e "$SOURCE_DIR/scripts/install_app.sh" --postgres-url="$POSTGRES_URL" --schema="$SCHEMA"

concurrency_file="$work_dir/concurrency"
sample_concurrency "$concurrency_file" &
sampler_pid=$!

echo "== concurrent sync of $SCHEMA to block $first_stop (parallelism $PARALLELISM)"
"${DRIVER[@]}" --stop-at-block="$first_stop"

echo "== stagings killed mid-range: their ranges are processed serially"
# Stagings mark their range complete last: an EXCLUSIVE lock on staged_ranges holds them there,
# while the driver still reads it (claim_staged_range).
hold_lock "$SCHEMA.staged_ranges" EXCLUSIVE
"${DRIVER[@]}" --stop-at-block="$second_stop" > "$work_dir/second.log" 2>&1 &
driver_pid=$!
wait_for 600 "a staging waiting for the lock on $SCHEMA.staged_ranges" \
    "SELECT EXISTS ($(waiting_on "$SCHEMA.staged_ranges"))"
echo "killing the stagings waiting after block $(current_block "$SCHEMA")"
q -Atc "SELECT count(pg_terminate_backend(w.pid)) FROM ($(waiting_on "$SCHEMA.staged_ranges")) w"
release_lock
status=0
wait "$driver_pid" || status=$?
driver_pid=""
cat "$work_dir/second.log"
[ "$status" -eq 0 ] || { echo "the driver did not survive its stagings' deaths (exit $status)"; exit 1; }
grep -q 'reptracker_parallel: staging blocks .* failed' "$work_dir/second.log" \
    || { echo "no staging failed: the kill did not hit one"; exit 1; }
[ "$(current_block "$SCHEMA")" = "$second_stop" ] || { echo "expected block $second_stop"; exit 1; }

echo "== the driver process killed while it applies a range, then started again"
# The apply's upsert waits for a SHARE lock on account_reputations; stagings do not touch it.
hold_lock "$SCHEMA.account_reputations" SHARE
"${DRIVER[@]}" --stop-at-block="$stop_at" > "$work_dir/killed.log" 2>&1 &
driver_pid=$!
wait_for 600 "the driver applying a range, with a range staged ahead of it" \
    "SELECT EXISTS ($(waiting_on "$SCHEMA.account_reputations"))
       AND EXISTS (SELECT FROM $SCHEMA.staged_ranges r
                   WHERE r.first_block > hive.app_get_current_block_num('$SCHEMA') + 1)"
before="$(current_block "$SCHEMA")"
q -c "SELECT * FROM $SCHEMA.staged_ranges ORDER BY first_block"
kill -9 "$driver_pid"
wait "$driver_pid" 2> /dev/null || true
driver_pid=""
release_lock
# Its backends end on their own (client_connection_check_interval, or at their next read).
wait_for 120 "the killed driver's backends to end" \
    "SELECT NOT EXISTS (SELECT FROM pg_stat_activity WHERE application_name = '$APPLICATION_NAME')"
[ "$(current_block "$SCHEMA")" = "$before" ] || { echo "the killed driver's range was committed"; exit 1; }
"${DRIVER[@]}" --stop-at-block="$stop_at" > "$work_dir/restarted.log" 2>&1 \
    || { cat "$work_dir/restarted.log"; echo "the restarted driver failed"; exit 1; }
cat "$work_dir/restarted.log"
grep -E "reptracker_parallel: blocks $((before + 1))\.\.[0-9]+: applied from the staging" "$work_dir/restarted.log" \
    || { echo "the restarted driver did not apply the killed range from the staging"; exit 1; }

kill "$sampler_pid"; wait "$sampler_pid" 2> /dev/null || true
sampler_pid=""
busy="$(cat "$concurrency_file")"
echo "most stagings running at once: $busy"
[ "$busy" -ge 2 ] || { echo "the concurrent sync never had two stagings running at once"; exit 1; }
applied="$(grep -c 'applied from the staging' "$work_dir/second.log" "$work_dir/restarted.log" | awk -F: '{ n += $2 } END { print n }')"
echo "ranges applied from the staging in the last two runs: $applied"
[ "$applied" -gt 0 ] || { echo "no range was applied from the staging"; exit 1; }

block="$(current_block "$SCHEMA")"
echo "$SCHEMA processed up to block $block"
[ "$block" = "$stop_at" ] || { echo "expected block $stop_at"; exit 1; }

echo "== compare $SCHEMA with $SERIAL_SCHEMA"
q -v serial="$SERIAL_SCHEMA" -v parallel="$SCHEMA" -f "$(dirname "$0")/compare_schemas.sql"
