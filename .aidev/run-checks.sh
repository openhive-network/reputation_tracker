#!/usr/bin/env bash
# The step functions are called indirectly, through `step`.
# shellcheck disable=SC2317,SC2329
# The checks AIDEV's verification slots run (.aidev/project.yaml), as one junit
# report per suite: each named step is a test case, its log the failure body.
#
#   .aidev/run-checks.sh <suite> <step>...
#
#   - shellcheck      ShellCheck at error severity on the project's scripts, and at
#                     the default severity on .aidev/'s own scripts
#   - sql-registered  every .sql file under db/, backend/ and endpoints/ is applied
#                     by scripts/install_app.sh (a file it misses never reaches a
#                     database)
#   - install         a copy-on-write clone of the shared 5M-block HAF for this run
#                     (haf_shared.clone_run_database on AIDEV_EXTERNAL_HAF_HOST:_PORT,
#                     as haf_shared_consumer), scripts/install_app.sh into it, then
#                     .aidev/endpoint_volatility_check.sql (no reptracker_endpoints
#                     function is VOLATILE, the endpoints answer in a READ ONLY
#                     transaction as reptracker_user)
#   - sync            the candidate's block processing over the clone's 5,000,000
#                     blocks (haf_app_driver.py, as scripts/process_blocks.sh runs it
#                     with REPTRACKER_SYNC_PARALLELISM=1: the serial path), then
#                     ANALYZE, then the vacuum requests (no permlinks request, its
#                     reloptions, the post-sync freeze requests)
#   - parallel        tests/parallel_sync: a second instance (reptracker_parallel) synced
#                     to the same block by the concurrent massive sync
#                     (scripts/reptracker_parallel.py, parallelism 4), its stagings and
#                     then its driver killed mid-sync, equal to the serial sync in
#                     account_reputations and active_votes; then the second instance
#                     uninstalled and the serial schema reinstalled
#   - regression      tests/regression: every account's reputation at block 5,000,000
#                     against hived's reputation_api.get_account_reputations dump
#   - tavern          the tavern pattern tests (tests/tavern) against PostgREST over
#                     the clone, by .aidev/reptracker_tavern.py; one junit case per test
#   - rewriter        tests/rewriter (CI's rewriter-test) through the candidate's rewriter,
#                     in front of PostgREST over the clone, by .aidev/reptracker_rewriter.py:
#                     scripts/openapi_rewrite.sh must regenerate the committed
#                     endpoints/rewrite_rules.conf and rpc_arguments.lua, then the image
#                     Dockerfile.rewriter describes is assembled over its FROM, which the
#                     runtime image carries (there is no docker daemon to build it), and its
#                     entrypoint started; one junit case per test. Skipped, with the
#                     reason, on a runtime image without that base
#   - reinstall       scripts/install_app.sh again over the installed, synced schema
#                     (an upgrade in place, as CI's setup-scripts-test), then the
#                     synced block is checked to be unchanged and the volatility
#                     check is run again; it installs with REPTRACKER_API_VERSION set,
#                     as an AIDEV-published image does, and checks root() serves it
#   - uninstall       scripts/uninstall_app.sh, then the context and schemas are gone,
#                     then install again from scratch
#
# Every step after install needs the shared HAF (sandbox.external haf, provider
# haf/haf); the clone is dropped when the script exits, pass or fail. sync needs
# install; parallel, regression, tavern and rewriter need sync. Reports go to test-results/<suite>/:
# junit.xml (one case per step) plus tavern.xml and rewriter.xml. A step that exits
# SKIP (77) is reported skipped, with its log's last line as the reason.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

suite="${1:?usage: $0 <suite> <step>...}"; shift
out="test-results/$suite"
rm -rf "$out"; mkdir -p "$out"
cases="$out/cases.tsv"; : > "$cases"

SCHEMA=reptracker_app
STOP_AT_BLOCK=5000000

# The shared HAF trusts haf_shared_consumer from the fleet LAN: no password.
CONSUMER_URL="postgresql://haf_shared_consumer@${AIDEV_EXTERNAL_HAF_HOST:-}:${AIDEV_EXTERNAL_HAF_PORT:-5432}"
clone=""; clone_id=""
synced=""
# The script's own stderr, which a step's redirected output does not reach: where
# the clone's name and its drop are reported.
exec 3>&2

status=0
SKIP=77
# record CASES_FILE NAME RC SECONDS LOG
record() {
    if [ "$3" -eq 0 ]; then
        printf 'case\t%s\tpass\t%s\t\n' "$2" "$4" >> "$1"
    elif [ "$3" -eq "$SKIP" ]; then
        printf 'case\t%s\tskip\t%s\t%s\n' "$2" "$4" "$(tail -1 "$5" | tr '\t' ' ')" >> "$1"
    else
        printf 'case\t%s\tfail\t%s\texit %s\t%s\n' "$2" "$4" "$3" "$5" >> "$1"
    fi
}

step() {
    local name="$1"; shift
    local log="$out/$name.log" t0=$SECONDS rc=0
    echo "== $name" >&2
    "$@" > "$log" 2>&1 < /dev/null || rc=$?
    if [ "$rc" -eq "$SKIP" ]; then
        tail -1 "$log" >&2
    elif [ "$rc" -ne 0 ]; then
        status=1; tail -40 "$log" >&2
    fi
    record "$cases" "$name" "$rc" "$((SECONDS - t0))" "$log"
}

run_shellcheck() {
    shellcheck --version | head -2
    find scripts docker tests -name '*.sh' -type f -print0 | sort -z \
        | xargs -0 shellcheck -S error -f gcc || return 1
    shellcheck -f gcc .aidev/*.sh
}

sql_registered() {
    local f missing=0
    while IFS= read -r f; do
        if ! grep -qF "\$SRCPATH/$f\"" scripts/install_app.sh; then
            echo "not applied by scripts/install_app.sh: $f"
            missing=1
        fi
    done < <(find db backend endpoints -name '*.sql' | sort)
    [ "$missing" -eq 0 ] && echo "every .sql file under db/, backend/ and endpoints/ is applied"
    return "$missing"
}

q() { psql "$REPTRACKER_TEST_DB_URL" -v ON_ERROR_STOP=on -X "$@"; }

# The install script reads its version file next to itself, which
# scripts/generate_version_sql.sh writes from git, which a workflow checkout may
# not have: stage the sources in a scratch directory and write the version there.
# The shared HAF provides reptracker_owner and reptracker_user and the consumer may
# neither create nor drop roles, so the staged db/builtin_roles.sql is empty and the
# staged uninstall drops no role: its DROP OWNED BY the two roles would also revoke
# their grants on every other run's clone (database privileges are cluster-wide).
stage=""
stage_sources() {
    [ -n "$stage" ] && return 0
    stage="$(mktemp -d)"
    cp -r db backend endpoints scripts "$stage/"
    echo "-- reptracker_owner and reptracker_user are provided by the shared HAF" > "$stage/db/builtin_roles.sql"
    sed -i '/DROP OWNED\|DROP ROLE/d' "$stage/scripts/uninstall_app.sh"
    local hash
    hash="$(git rev-parse HEAD 2>/dev/null || echo aidev)"
    printf "TRUNCATE TABLE version; INSERT INTO version(git_hash) VALUES ('%s');\n" \
        "$hash" > "$stage/scripts/set_version_in_sql.pgsql"
}

# This run's own clone of the shared HAF, named after the suite, the time and a
# random suffix so concurrent runs never share one.
open_clone() {
    [ -n "$clone" ] && return 0
    if [ -z "${AIDEV_EXTERNAL_HAF_HOST:-}" ]; then
        echo "AIDEV_EXTERNAL_HAF_HOST is unset: this slot needs sandbox.external haf (provider haf/haf)"
        return 1
    fi
    local run_id
    run_id="reptracker-$suite-$(date -u +%Y%m%d%H%M%S)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    clone="$(psql "$CONSUMER_URL/haf_shared" -v ON_ERROR_STOP=on -Atc "select haf_shared.clone_run_database('$run_id')")" || return 1
    clone_id="$run_id"
    export REPTRACKER_TEST_DB_URL="$CONSUMER_URL/$clone"
    echo "== shared HAF clone $clone ($CONSUMER_URL)" | tee /dev/fd/3
}

drop_clone() {
    [ -n "$clone" ] || return 0
    if psql "$CONSUMER_URL/haf_shared" -v ON_ERROR_STOP=on -qAtc "select haf_shared.drop_run_database('$clone_id')"; then
        echo "== dropped shared HAF clone $clone" >&3
    else
        echo "== could not drop shared HAF clone $clone; the provider reaps it after its TTL" >&3
    fi
}

cleanup() {
    drop_clone
    if [ -n "$stage" ]; then rm -rf "$stage"; fi
}
trap cleanup EXIT

# Run "$@" only when the step it depends on has produced its state.
needs_clone() {
    if [ -z "$clone" ]; then
        echo "no shared HAF clone: install did not run or could not create one"
        return 1
    fi
    "$@"
}
needs_sync() {
    if [ -z "$synced" ]; then
        echo "reputation tracker is not synced: the sync step did not run or failed"
        return 1
    fi
    "$@"
}

install() {
    stage_sources && open_clone || return 1
    # The consumer owns the clone; the app's roles need to create its schemas in it.
    q -c "GRANT CREATE, CONNECT ON DATABASE \"$clone\" TO reptracker_owner, reptracker_user" || return 1
    (cd "$stage" && bash scripts/install_app.sh --postgres-url="$REPTRACKER_TEST_DB_URL") || return 1
    q -Atc "select hive.app_context_exists('$SCHEMA')" | grep -qx t || { echo "context $SCHEMA was not created"; return 1; }
    q -Atc "select git_hash from $SCHEMA.version" || return 1
    check_endpoint_volatility
}

check_endpoint_volatility() {
    q -f .aidev/endpoint_volatility_check.sql
}

current_block() {
    q -Atc "select hive.app_get_current_block_num('$SCHEMA')"
}

# The candidate's own block processing over the clone's chain, as the production
# image's scripts/process_blocks.sh runs it (as reptracker_owner), then ANALYZE.
sync_blocks() {
    local block
    # the registry name is the lock name (#23), not the schema
    haf_app_driver.py --app=reputation_tracker \
        --postgres-url="$REPTRACKER_TEST_DB_URL?application_name=reptracker_block_processing&options=-c%20role%3Dreptracker_owner" \
        --lock=reputation_tracker --stop-at-block="$STOP_AT_BLOCK" --startup-marker='' \
        --server-messages=WARNING || return 1
    block="$(current_block)" || return 1
    echo "processed up to block $block"
    [ "$block" -ge "$STOP_AT_BLOCK" ] || { echo "expected block $STOP_AT_BLOCK"; return 1; }
    q -c "SET ROLE reptracker_owner; ANALYZE;" 2>&1 | grep -v 'WARNING:  permission denied to analyze' || true
    check_vacuum_requests || return 1
    synced=yes
}

# The insert-only permlinks is never requested a vacuum, keeps its autovacuum
# reloptions, and the end of the initial sync (finish_initial_sync, in a transaction
# rolled back here) requests one 'freeze' per table and no VACUUM FULL, or none at
# all on a HAF without request kinds.
check_vacuum_requests() {
    local reloptions permlinks has_kind result
    reloptions="$(q -Atc "select array_to_string(reloptions, ',') from pg_class where oid = '$SCHEMA.permlinks'::regclass")" || return 1
    echo "permlinks reloptions: $reloptions"
    [ "$reloptions" = "autovacuum_vacuum_insert_scale_factor=0,autovacuum_vacuum_insert_threshold=100000,autovacuum_freeze_min_age=0,autovacuum_analyze_scale_factor=0,autovacuum_analyze_threshold=1000000" ] \
        || { echo "permlinks lacks its insert-only reloptions"; return 1; }
    permlinks="$(q -Atc "select count(*) from hafd.vacuum_requests where schema_name = '$SCHEMA' and table_name = 'permlinks'")" || return 1
    echo "vacuum requests for permlinks after the sync: $permlinks"
    [ "$permlinks" = 0 ] || return 1
    has_kind="$(q -Atc "select exists (select 1 from information_schema.columns where table_schema = 'hafd' and table_name = 'vacuum_requests' and column_name = 'kind')")" || return 1
    if [ "$has_kind" = t ]; then
        result="$(q -At -c "BEGIN" -c "SET ROLE reptracker_owner" -c "SET search_path TO $SCHEMA" \
            -c "SELECT finish_initial_sync('$SCHEMA')" -c "RESET ROLE" \
            -c "SELECT string_agg(table_name || ':' || kind || ':' || status, ',' ORDER BY table_name, kind) FROM hafd.vacuum_requests WHERE schema_name = '$SCHEMA' AND (kind = 'freeze' OR table_name = 'permlinks')" \
            -c "ROLLBACK" | grep ':')" || return 1
        echo "requests after finish_initial_sync: $result"
        [ "$result" = "account_reputations:freeze:requested,active_votes:freeze:requested,permlinks:freeze:requested" ] || return 1
    else
        echo "this HAF has no vacuum request kinds: finish_initial_sync must request nothing"
        result="$(q -At -c "BEGIN" -c "SET ROLE reptracker_owner" -c "SET search_path TO $SCHEMA" \
            -c "SELECT finish_initial_sync('$SCHEMA')" -c "RESET ROLE" \
            -c "SELECT 'rows:' || count(*) FROM hafd.vacuum_requests WHERE schema_name = '$SCHEMA' AND table_name = 'permlinks'" \
            -c "ROLLBACK" | grep '^rows:')" || return 1
        [ "$result" = "rows:0" ] || return 1
    fi
}

# Right after sync, while the serial schema holds exactly what the serial sync wrote.
parallel_sync() {
    bash tests/parallel_sync/run_test.sh --postgres-url="$REPTRACKER_TEST_DB_URL" --source-dir="$stage"
}

# tests/regression/run_test.sh against the clone: install the test schema, load
# hived's reputation dump, compare every account, expect no difference. The dump is
# loaded server-side (one COPY, then dump_current_account_stats per row in one
# statement) instead of by data_insertion_script.py's one round trip per account,
# which takes minutes when the shared HAF is not on this host.
regression() {
    local dir=tests/regression f differing
    for f in "$dir"/sql/*.sql; do
        q -q -c "SET SEARCH_PATH TO $SCHEMA;" -f "$f" || return 1
    done
    q -c "TRUNCATE reptracker_account_dump.account_reputation; TRUNCATE reptracker_account_dump.differing_accounts;" || return 1
    gunzip -c "$dir/accounts_dump.json.gz" \
        | python3 -c 'import json, sys; [print(json.dumps(a)) for a in json.load(sys.stdin)["result"]["reputations"]]' \
        | q -c "CREATE TEMP TABLE accounts_dump(doc jsonb)" \
            -c "\\copy accounts_dump(doc) FROM STDIN WITH (FORMAT csv, QUOTE e'\\x01', DELIMITER e'\\x02')" \
            -c "SELECT count(reptracker_account_dump.dump_current_account_stats(doc)) AS loaded FROM accounts_dump" || return 1
    q -c "SET SEARCH_PATH TO $SCHEMA;" -c "SELECT reptracker_account_dump.compare_accounts();" || return 1
    differing="$(q -Atc "SELECT count(*) FROM reptracker_account_dump.differing_accounts")" || return 1
    echo "accounts differing from hived at block $STOP_AT_BLOCK: $differing"
    if [ "$differing" != 0 ]; then
        q -c "SELECT * FROM reptracker_account_dump.differing_accounts LIMIT 20"
        return 1
    fi
}

# The OpenAPI version an AIDEV-published image's config carries (stamp_env).
STAMPED_API_VERSION="v0.0.0-aidev-stamp-1-g0123abcd"

reinstall() {
    local before after served
    before="$(current_block)" || return 1
    (cd "$stage" && REPTRACKER_API_VERSION="$STAMPED_API_VERSION" bash scripts/install_app.sh --postgres-url="$REPTRACKER_TEST_DB_URL") || return 1
    after="$(current_block)" || return 1
    echo "synced block before $before, after $after"
    [ "$before" = "$after" ] || { echo "reinstalling over a synced schema moved its block"; return 1; }
    served="$(q -Atc "select reptracker_endpoints.root()->'info'->>'version'")" || return 1
    echo "OpenAPI info.version $served"
    [ "$served" = "$STAMPED_API_VERSION" ] || { echo "REPTRACKER_API_VERSION=$STAMPED_API_VERSION was not written into the OpenAPI document"; return 1; }
    check_endpoint_volatility
}

uninstall() {
    local left
    (cd "$stage" && bash scripts/uninstall_app.sh --postgres-url="$REPTRACKER_TEST_DB_URL") || return 1
    # The uninstall leaves reptracker_endpoints and reptracker_backend to its DROP
    # OWNED, which the staged copy cannot run.
    q -c "DROP SCHEMA IF EXISTS reptracker_endpoints, reptracker_backend CASCADE" || return 1
    left="$(q -Atc "select count(*) from pg_namespace where nspname in ('$SCHEMA','reptracker_endpoints','reptracker_backend')")" || return 1
    q -Atc "select hive.app_context_exists('$SCHEMA')" | grep -qx f || { echo "context $SCHEMA survived the uninstall"; return 1; }
    [ "$left" = 0 ] || { echo "$left reptracker schemas survived the uninstall"; return 1; }
    synced=""
    install
}

for s in "$@"; do
    case "$s" in
        shellcheck) step shellcheck run_shellcheck ;;
        sql-registered) step sql-registered sql_registered ;;
        install) step install install ;;
        sync) step sync needs_clone sync_blocks ;;
        parallel) step parallel needs_sync parallel_sync ;;
        regression) step regression needs_sync regression ;;
        tavern) step tavern needs_sync python3 .aidev/reptracker_tavern.py "$out" ;;
        rewriter) step rewriter needs_sync python3 .aidev/reptracker_rewriter.py "$out" ;;
        reinstall) step reinstall needs_clone reinstall ;;
        uninstall) step uninstall needs_clone uninstall ;;
        *) echo "unknown step: $s" >&2; exit 2 ;;
    esac
done
python3 .aidev/junit_cases.py "$out/junit.xml" "$suite" "$cases"
exit "$status"
