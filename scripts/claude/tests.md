# Reptracker Tests Documentation

## Overview

Reptracker has seven test suites validating different aspects:

| Suite | Purpose | Framework | Location |
|-------|---------|-----------|----------|
| **Tavern API** | REST endpoint validation | pytest + Tavern | `tests/tavern/` |
| **Rewriter** | Public REST paths through the postgrest-rewriter | pytest | `tests/rewriter/` |
| **Performance** | Load testing & benchmarks | JMeter | `tests/performance/` |
| **Regression** | Compare against hived reference data | SQL + Python | `tests/regression/` |
| **Functional** | Shell script validation | Bash | `tests/functional/` |
| **Early block processing** | Processing while hived replays (keep-monotonic) | SQL | `tests/early_block_processing/` |
| **Parallel sync** | Concurrent massive sync equals the serial one, survives kills | Bash + SQL | `tests/parallel_sync/` |

## Test Categories

### Tavern API Tests (`tests/tavern/`)

Pattern-based API tests using Tavern framework. Tests compare REST responses against expected JSON patterns.

**Structure:**
```
tests/tavern/
├── pytest.ini              # Test markers (patterntest, negative)
├── common.yaml             # Shared config (server address/port)
├── get_reputation/         # Reputation endpoint tests
│   ├── blocktrades.tavern.yaml   # Test definition
│   ├── blocktrades.pat.json      # Expected response pattern
│   ├── gtg.tavern.yaml
│   ├── gtg.pat.json
│   ├── negative_reputation.*     # wang: negative raw reputation
│   ├── no_reputation_row.*       # steem: existing account, no row -> 25
│   ├── zero_reputation.*         # inbamnn: row with raw reputation 0 -> 25
│   ├── non_existent_account.tavern.yaml
│   └── non_existent_account.pat.json
└── get_rep_last_synced_block/    # Sync status tests
    ├── block_hash.tavern.yaml
    └── block_hash.pat.json
```

**How tests work:**
1. `.tavern.yaml` files define test scenarios (HTTP requests)
2. `.pat.json` files contain expected response patterns
3. Tests use `validate_response:compare_rest_response_with_pattern` for comparison

**Environment variables:**
- `REPTRACKER_ADDRESS` - API server host (default: localhost)
- `REPTRACKER_PORT` - API server port (default: 3000)

### Rewriter Tests (`tests/rewriter/`)

Plain pytest (no Tavern) for the public REST paths through the postgrest-rewriter image,
which the other suites bypass by calling PostgREST directly. Each GET through the rewriter
must answer exactly as a direct JSON POST of the same arguments (the oracle):

- `test_operator_prefixed_values.py` - account names starting with a PostgREST operator
  prefix (`not.`, `eq.`, `in.`, ...) reach `get_account_reputation` verbatim, on the path
  route and the catch-all route (#18).
- `test_reserved_parameters.py` - PostgREST's own parameters (`limit`, `offset`, `select`)
  and column filters stay in the URL, and no endpoint argument has a reserved name.
- `test_head.py` - a HEAD answers with its GET's status and no body, and a GET after it on
  the same keep-alive connection is framed correctly (#25).

The `rewriter` service in `docker/docker-compose-test.yml` (profile `rewriter`, port
`REWRITER_PORT`, default 3080) runs the image; `REPTRACKER_ADDRESS`/`REPTRACKER_PORT` still
point at PostgREST.
AIDEV's full and canary slots run the suite too (`.aidev/run-checks.sh`'s `rewriter` step,
see `.aidev/README.md`), with the rewriter assembled from `Dockerfile.rewriter` inside the
check runtime.

### Performance Tests (`tests/performance/`)

JMeter load tests for API benchmarking.

**Files:**
- `test_scenarios.jmx` - JMeter test plan
- `run_performance_tests.sh` - Test runner script

**Configuration options:**
- `--backend-host` - Target host (default: localhost)
- `--backend-port` - Target port (default: 3000)
- `--test-thread-count` - Concurrent threads (default: 8)
- `--test-loop-count` - Iterations per thread (default: 60)
- `--test-result-path` - Output file path
- `--test-report-dir` - HTML report directory

### Regression Tests (`tests/regression/`)

Compares computed reputation values against reference data from hived.

**Files:**
- `run_test.sh` - Main test runner
- `accounts_dump.json.gz` - Reference data (5M blocks)
- `data_insertion_script.py` - Loads reference data into DB
- `install_test_schema.sh` - Creates test schema
- `sql/00_schema.sql` - Test tables and helper functions
- `sql/01_compare.sql` - Comparison function

**How it works:**
1. Creates `reptracker_account_dump` schema
2. Loads reference reputation data from `accounts_dump.json.gz`
3. Calls `compare_accounts()` to find differences
4. Reports any accounts with mismatched reputation

**Requirements:**
- Reptracker must be synced to 5M blocks
- PostgreSQL access as `reptracker_owner`

### Functional Tests (`tests/functional/`)

Validates shell scripts work correctly.

**File:** `test_scripts.sh`

**Tests performed:**
1. `generate_version_sql.sh` - Version generation
2. `install_app.sh` - Schema installation
3. `uninstall_app.sh` - Schema removal

### Early Block Processing Test (`tests/early_block_processing/`)

Simulates in SQL what hived does during a massive sync, on a HAF database that holds no blocks (HAF with `hive.app_context_set_early_block_processing`, haf#379) and whose `hafd.operation_types` hived has not filled yet:

0. Install before hived has started (`skipped_registration.sql`): no partial index registered or built. `main('reptracker_app', 0)`, started as `reptracker_owner`, returns after its start; on a HAF with haf#510 it raises exactly one WARNING that the index is not registered (none on an older HAF). `run_test.sh` then fills `hafd.operation_types` as hived does and starts `main()` again: no WARNING, and on a HAF with haf#510 the index is registered for the context and not built (`registered_at_start.sql`), without a reinstall. That file then deletes the registration, and `run_test.sh` reinstalls, so that the steps below see the install's own registration.

1. The context is opted in to early block processing at install; on a HAF with `hive.register_op_type_partial_index` (haf#510) the install registers the partial index on `hafd.operations` for the context, without building it.
2. `drop-all` policy: a dump of 250 blocks is not delivered before the index restore. On a HAF with haf#510 the restore builds the registered index; the test then drops it again (status `missing`), so that the LIVE blocks below meet it registered but not built.
3. `keep-monotonic` policy (`hive.disable_indexes_of_irreversible('keep-monotonic')`, sync state `REINDEX`): reptracker processes the dump in `MASSIVE_PROCESSING`, then catches up with hived and processes 5 more blocks in the LIVE stage; its `process_blocks` transactions scan none of `hafd.transactions`, `hafd.transactions_multisig`, `hafd.account_operations` (all of their indexes are deferred), call neither `create_rep_indexes()` nor `hive.create_op_type_partial_index()` (`track_functions` counters), the reputations of the 3 synthetic votes are right, and the initial sync is **not** finished (no freeze requests, no partial index on `hafd.operations`).
4. HAF restores its indexes: the next LIVE block finishes the initial sync (3 freeze requests) and the partial index exists and is valid: built by HAF's restore (status `created`, block processing never called a builder) on a HAF with haf#510, by `create_rep_indexes()` on an older one.
5. On a HAF with haf#510 only, the test drops the index again (status `missing`, as when hived builds a later registration CONCURRENTLY): the next LIVE block of the ready HAF is processed, calls no index builder and leaves the index missing; `hive.restore_indexes('hafd.operations')`, standing in for hived's indexes controller, then builds it.

**Files:** `run_test.sh` (installs, starts `main()`, fills `hafd.operation_types` as hived does at start, starts `main()` again, reinstalls, then runs `early_block_processing.sql`), `skipped_registration.sql`, `registered_at_start.sql`, `early_block_processing.sql`. Fails at once if `hafd.operation_types` is not empty. The database is left modified: use a throwaway one. Requires a superuser (`haf_admin`).

### Parallel Sync Test (`tests/parallel_sync/`)

The concurrent massive sync (`scripts/reptracker_parallel.py`, `db/parallel_sync.sql`)
against the serial one, on a database where the serial sync has synced `reptracker_app`
(CI's `parallel-sync-test`, AIDEV's `parallel` step). `run_test.sh` installs a second
instance in schema `reptracker_parallel` and syncs it to the same block with
`haf_app_driver.py --process-python=reptracker_parallel:process_blocks` (parallelism 4):

1. to 40% of the block;
2. to 70%, with an EXCLUSIVE lock on `staged_ranges` holding the stagings before they mark
   their range complete; the waiting staging backends are killed: the driver must go on
   (their ranges processed serially) and log the failed staging;
3. to the end, with a SHARE lock on `account_reputations` holding the driver mid-apply while
   ranges are staged ahead; the driver process is killed (`kill -9`): its range must stay
   uncommitted, and the restarted driver must apply it from the staging;
4. at least two stagings seen running at once, some ranges applied from the staging;
5. `compare_schemas.sql`: same block, `account_reputations` and `active_votes` (permlinks as
   text, `permlink_id` being a surrogate) equal row for row, both ways.

It then uninstalls `reptracker_parallel` and reinstalls the serial schema (the second
install repointed `reptracker_endpoints` at it). Needs `haf_app_driver.py` with
`--process-python` on PATH and python3 with psycopg2.

`tests/process_blocks_selection` checks the driver arguments `scripts/process_blocks.sh`
derives from `REPTRACKER_SYNC_PARALLELISM` (default 4, `1`, an invalid value, a driver
without `--process-python`).

## Running Tests Locally

### Prerequisites

```bash
# Tavern tests
pip install tavern pytest pytest-xdist

# Performance tests
apt install jmeter  # or download from Apache

# Regression tests (Python deps)
pip install psycopg2-binary
```

### Tavern API Tests

```bash
export REPTRACKER_ADDRESS=localhost
export REPTRACKER_PORT=3000

cd tests/tavern

# Run all tests (parallel)
pytest -n 16 .

# Run specific endpoint
pytest get_reputation/ -v

# Run with verbose output
pytest -v --tb=short
```

### Performance Tests

```bash
# Requires running API server
./tests/performance/run_performance_tests.sh --backend-host=localhost

# With custom parameters
./tests/performance/run_performance_tests.sh \
  --backend-host=localhost \
  --backend-port=3000 \
  --test-thread-count=16 \
  --test-loop-count=100
```

### Regression Tests

```bash
# Requires synced database (5M blocks)
cd tests/regression
./run_test.sh --host=localhost --port=5432 --user=reptracker_owner
```

### Functional Tests

```bash
cd tests/functional
./test_scripts.sh --host=localhost
```

### Early Block Processing Test

```bash
# a HAF container without hived and without blocks
docker run -d --name haf-early -e PG_ACCESS='host haf_block_log haf_admin all trust\n' -p 5432:5432 registry.gitlab.syncad.com/hive/haf:<commit> --skip-hived
tests/early_block_processing/run_test.sh --host=localhost
```

## CI Pipeline Jobs

| Job | Stage | Test Suite | Description |
|-----|-------|------------|-------------|
| `pattern-test` | test | Tavern | API endpoint validation |
| `rewriter-test` | test | Rewriter | Public REST paths through this pipeline's postgrest-rewriter image |
| `performance-test` | test | Performance | Load testing with JMeter |
| `regression-test` | test | Regression | Compare against hived data |
| `setup-scripts-test` | test | Functional | Validate install/uninstall scripts |
| `early-block-processing-test` | test | Early block processing | Processing while hived replays, on an empty HAF service (`--skip-hived`) |
| `python_api_client_test` | test | Python | Installed wheel awaits `accounts_reputation` through `AsyncRemoteHandle` (the client is generated async) on a public endpoint |
| `test_python_api_wheel` | test | Python | Built wheel imports, carries a real version and pulls no wallet or hived API package |

The Python client `hiveio-reputation-api` (import `hiveio_reputation_api`, client in `hiveio_reputation_api.reputation_api_client`) has no project in this repo: hive/wax-spec-generator's `templates/python_api_package.gitlab-ci.yml` generates it from the `extract-swagger-json` artifact, builds, tests and publishes it, and pins the generator and the runtime package `hiveio_api_client`. The `PYTHON_API_*` variables in `.gitlab-ci.yml` configure it.

### CI Test Environment

Tests run in Docker-in-Docker (DinD) environment:
- HAF database synced to 5M blocks
- PostgREST API server running
- Tests connect to `docker` host inside containers

## Adding New Tests

### New Tavern Endpoint Test

1. Create test directory: `tests/tavern/{endpoint_name}/`
2. Add test file: `{test_name}.tavern.yaml`
3. Add pattern file: `{test_name}.pat.json`

**Example test file:**
```yaml
---
test_name: reptracker PostgREST

marks:
  - patterntest

includes:
  - !include ../common.yaml

stages:
  - name: test
    request:
      url: "{service.proto:s}://{service.server:s}:{service.port}/rpc/get_account_reputation"
      method: POST
      headers:
        content-type: application/json
        accept: application/json
      json:
        account-name: "username"
    response:
      status_code: 200
      verify_response_with:
        function: validate_response:compare_rest_response_with_pattern
```

### New Performance Scenario

Edit `tests/performance/test_scenarios.jmx` in JMeter GUI to add new test threads and samplers.

### New Regression Test Account

Add account to `accounts_dump.json.gz` (regenerate from hived if needed):
```bash
curl -s --data '{"jsonrpc":"2.0", "method":"reputation_api.get_account_reputations", "params": {"account_lower_bound": "", "limit": 10000000}, "id":1}' http://hived-node:8091 > accounts_dump.json
gzip accounts_dump.json
```

## Expansion Rules

When adding tests:
1. Add Tavern tests for new endpoints in `tests/tavern/{endpoint}/`
2. Update `test_scenarios.jmx` for performance-critical endpoints
3. Document test requirements in this file
4. Ensure CI jobs run new tests (check `.gitlab-ci.yml`)
