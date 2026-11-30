"""Concurrent massive sync: haf_app_driver.py's range processor when REPTRACKER_SYNC_PARALLELISM > 1.

    REPTRACKER_SCHEMA=<schema> REPTRACKER_SYNC_PARALLELISM=<n> PYTHONPATH=<this directory> \\
        haf_app_driver.py --app=<application> ... --process-python=reptracker_parallel:process_blocks

The driver opens a transaction, calls hive.app_next_iteration, calls process_blocks(conn, first,
last) on the same connection and commits; that commit is what moves the HAF context. Votes must be
applied in blockchain order, so the ordered, stateful part of a range (previous votes from
active_votes, active_votes' updates, calculate_account_reputations) stays in the driver's
transaction, one range after another. What runs concurrently is the state-free part of the ranges
after it, staged ahead (db/parallel_sync.sql). For one range of the reputation tracker installed in
REPTRACKER_SCHEMA:

  * <schema>.begin_parallel_range decides, in the driver's transaction, whether the range may be
    applied from the staging (it may not outside massive sync, while the context is attached, or in
    a transaction that locked the schema's relations);
  * if it may, the staging of exactly this range, when one is in flight, is waited for, and the
    next REPTRACKER_SYNC_PARALLELISM ranges (as long as the longest range delivered so far, right
    after this one) are staged ahead at once, one per worker connection: the range's permlinks, then
    its ranked operations, each committed on its own. claim_staged_range then marks a staged range
    for the driver's transaction;
  * either way the application's registered entry procedure then runs in the driver's transaction,
    as the driver would run it without this module. It applies a claimed range from the staging and
    processes any other one serially (reptracker_block_range_data), so a range that was not staged
    ahead, or whose staging failed, costs no more than the serial sync.

A staging that fails is logged and its range processed serially; nothing is ever applied outside the
driver's transaction, so a failure anywhere leaves nothing to repair. A range not delivered as
guessed (a shorter range, a restart) is not claimed, and the staging deletes it once the context has
passed its first block.

The worker connections use the driver's connection parameters (conn.get_dsn_parameters(), so the
same user, options and application_name) and the password the driver's connection authenticated with
(conn.info.password): conn.dsn masks it. Each one, when it opens, takes HAF's shared block-processor
lock on reputation_tracker, as the driver's --lock does for its own connection, so an install waits
for every worker backend too; and sets client_connection_check_interval, so a backend whose process
is gone stops within seconds instead of finishing its staging. Their server messages are written to
stdout as the driver writes its own.
"""

from __future__ import annotations

import datetime
import os
import queue
import re
import sys
import threading
import time
from collections.abc import Callable, Mapping
from concurrent.futures import Future, ThreadPoolExecutor
from typing import Any, Protocol

PARALLELISM_ENV = "REPTRACKER_SYNC_PARALLELISM"
SCHEMA_ENV = "REPTRACKER_SCHEMA"
DEFAULT_PARALLELISM = 4

# The lock scripts/process_blocks.sh passes to the driver (--lock), whatever the schema.
_LOCK_NAME = "reputation_tracker"

_IDENTIFIER = re.compile(r"[a-z_][a-z0-9_]*")

_SESSION_SQL = """DO $$
BEGIN
  IF current_setting('server_version_num')::INT >= 140000 THEN
    PERFORM set_config('client_connection_check_interval', '10s', false);
  END IF;
  IF to_regprocedure('hive.acquire_app_block_processor_locks(text[])') IS NOT NULL THEN
    PERFORM hive.acquire_app_block_processor_locks(ARRAY['""" + _LOCK_NAME + """']);
  END IF;
END
$$"""

Range = tuple[int, int]


class _Cursor(Protocol):
    def execute(self, sql: str, params: Any = ...) -> Any: ...

    def fetchone(self) -> Any: ...


class _ConnectionInfo(Protocol):
    password: str | None


class _Connection(Protocol):
    info: _ConnectionInfo
    notices: Any
    autocommit: bool

    def get_dsn_parameters(self) -> dict[str, str]: ...

    def cursor(self) -> _Cursor: ...

    def close(self) -> None: ...


def parallelism_from_env(environ: Mapping[str, str] = os.environ) -> int:
    """REPTRACKER_SYNC_PARALLELISM as a positive integer; DEFAULT_PARALLELISM when unset or empty.

    :raises ValueError: the value is not a positive integer.
    """
    raw = environ.get(PARALLELISM_ENV, "").strip()
    if not raw:
        return DEFAULT_PARALLELISM
    if not raw.isdigit() or int(raw) < 1:
        raise ValueError(f"{PARALLELISM_ENV} must be a positive integer, not {raw!r}")
    return int(raw)


def schema_from_env(environ: Mapping[str, str] = os.environ) -> str:
    """REPTRACKER_SCHEMA; reptracker_app when unset or empty.

    :raises ValueError: the value is not a lower-case SQL identifier.
    """
    schema = environ.get(SCHEMA_ENV, "").strip() or "reptracker_app"
    if not _IDENTIFIER.fullmatch(schema):
        raise ValueError(f"{SCHEMA_ENV} must be a lower-case SQL identifier, not {schema!r}")
    return schema


class ParallelCoordinator:
    """Applies each range in the driver's transaction, from a staging that up to `parallelism`
    connections of its own prepared ahead of it.

    `connect` opens a worker connection from libpq connection parameters given as keyword arguments
    (psycopg2.connect); `db_error` is the base class of what its connections raise (psycopg2.Error).
    """

    def __init__(
        self, schema: str, parallelism: int, connect: Callable[..., _Connection], db_error: type[Exception]
    ) -> None:
        if parallelism < 1:
            raise ValueError(f"parallelism must be at least 1, not {parallelism}")
        if not _IDENTIFIER.fullmatch(schema):
            raise ValueError(f"schema must be a lower-case SQL identifier, not {schema!r}")
        self._schema = schema
        self._parallelism = parallelism
        self._connect = connect
        self._db_error = db_error
        self._idle: queue.SimpleQueue[_Connection] = queue.SimpleQueue()
        self._executor = (
            ThreadPoolExecutor(max_workers=parallelism, thread_name_prefix="reptracker_staging")
            if parallelism > 1
            else None
        )
        self._procedure: str | None = None
        self._stagings: dict[Range, Future[bool]] = {}
        self._batch_blocks = 0
        self._out_lock = threading.Lock()

    def process(self, conn: _Connection, first_block: int, last_block: int) -> None:
        started = time.monotonic()
        cur = conn.cursor()
        if self._procedure is None:
            self._procedure = self._entry_procedure(cur)
        cur.execute(f"SELECT {self._schema}.begin_parallel_range(%s, %s)", (first_block, last_block))
        if self._executor is not None and bool(cur.fetchone()[0]):
            claimed = self._claim(cur, conn, first_block, last_block)
            applying = time.monotonic()
            cur.execute(f"CALL {self._procedure}(%s::hive.blocks_range)", (f"({first_block},{last_block})",))
            self._log(
                f"blocks {first_block}..{last_block}: "
                f"{'applied from the staging' if claimed else 'not staged, processed serially'}, "
                f"waited {applying - started:.3f}s, applied in {time.monotonic() - applying:.3f}s"
            )
            return
        # Nothing is waited for here: a staging in flight may wait for this transaction's locks.
        self._forget_stagings()
        cur.execute(f"CALL {self._procedure}(%s::hive.blocks_range)", (f"({first_block},{last_block})",))

    def _claim(self, cur: _Cursor, conn: _Connection, first_block: int, last_block: int) -> bool:
        """Waits for the range's staging when one is in flight, stages the ranges after it ahead,
        and claims the range for the driver's transaction when it is staged: by that staging, or
        before a restart of the driver."""
        staging = self._stagings.pop((first_block, last_block), None)
        if staging is not None:
            try:
                staging.result()
            except self._db_error:
                # _stage logged it; the range is processed serially.
                pass
        self._batch_blocks = max(self._batch_blocks, last_block - first_block + 1)
        self._stage_ahead(_worker_connection_params(conn), last_block)
        cur.execute(f"SELECT {self._schema}.claim_staged_range(%s, %s)", (first_block, last_block))
        return bool(cur.fetchone()[0])

    def _stage_ahead(self, params: Mapping[str, str], last_block: int) -> None:
        """Keeps the `parallelism` ranges after last_block staged or in flight. A range that
        could not be staged (past HAF's irreversible block, or failed) is tried again."""
        if self._executor is None:
            raise RuntimeError("the coordinator has no executor")
        for passed in [r for r in self._stagings if r[0] <= last_block]:
            self._stagings.pop(passed).cancel()
        for k in range(self._parallelism):
            ahead = (last_block + 1 + k * self._batch_blocks, last_block + (k + 1) * self._batch_blocks)
            staging = self._stagings.get(ahead)
            if staging is not None and not (staging.done() and _not_staged(staging)):
                continue
            self._stagings[ahead] = self._executor.submit(self._stage, params, ahead)

    def _forget_stagings(self) -> None:
        """Drops every staging, running ones without waiting for them."""
        for staging in self._stagings.values():
            staging.cancel()
        self._stagings.clear()

    def _entry_procedure(self, cur: _Cursor) -> str:
        cur.execute(
            "SELECT a.process_procedure FROM hafd.applications a WHERE a.contexts @> ARRAY[%s]::TEXT[]",
            (self._schema,),
        )
        row = cur.fetchone()
        if row is None or row[0] is None:
            raise RuntimeError(
                f"no application with an entry procedure holds context {self._schema} in the HAF registry"
            )
        return str(row[0])

    def _stage(self, params: Mapping[str, str], blocks: Range) -> bool:
        """Stages `blocks` on a worker connection: its permlinks, then its operations, each
        committed on its own. Returns whether the range is staged."""
        try:
            worker = self._idle.get_nowait()
        except queue.Empty:
            worker = self._open_worker(params)
        healthy = False
        try:
            cur = worker.cursor()
            cur.execute(f"SELECT {self._schema}.stage_vote_permlinks(%s, %s)", blocks)
            cur.execute(f"SELECT {self._schema}.stage_vote_operations(%s, %s)", blocks)
            staged = bool(cur.fetchone()[0])
            healthy = True
        except self._db_error as e:
            self._log(f"staging blocks {blocks[0]}..{blocks[1]} failed: {str(e).strip()}")
            healthy = self._rolled_back(worker)
            raise
        finally:
            self._forward_notices(worker)
            if healthy:
                self._idle.put(worker)
            else:
                self._close(worker)
        return staged

    def _open_worker(self, params: Mapping[str, str]) -> _Connection:
        """A new worker connection in autocommit mode, holding HAF's shared lock on the application."""
        worker = self._connect(**params)
        worker.autocommit = True
        worker.notices = []
        try:
            worker.cursor().execute(_SESSION_SQL)
        except self._db_error as e:
            self._log(f"a new worker connection could not take HAF's lock on {_LOCK_NAME}: {str(e).strip()}")
            self._close(worker)
            raise
        finally:
            self._forward_notices(worker)
        return worker

    def _rolled_back(self, worker: _Connection) -> bool:
        """Whether the worker connection is still usable after a statement failed: one that cannot
        run a statement (a lost connection) is closed and replaced on the next staging."""
        try:
            worker.cursor().execute("ROLLBACK")
            return True
        except self._db_error as e:
            self._log(f"discarding a worker connection that could not roll back: {str(e).strip()}")
            return False

    def _close(self, worker: _Connection) -> None:
        try:
            worker.close()
        except self._db_error as e:
            self._log(f"closing a discarded worker connection failed: {str(e).strip()}")

    def _forward_notices(self, worker: _Connection) -> None:
        for notice in worker.notices:
            lines = [line.rstrip() for line in notice.rstrip("\n").split("\n") if line.strip()]
            if lines:
                self._emit(lines)
        del worker.notices[:]

    def _log(self, message: str) -> None:
        self._emit([f"reptracker_parallel: {message}"])

    def _emit(self, lines: list[str]) -> None:
        ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
        with self._out_lock:
            sys.stdout.write(f"{ts} {lines[0]}\n" + "".join(f"    {extra}\n" for extra in lines[1:]))
            sys.stdout.flush()


def _not_staged(staging: Future[bool]) -> bool:
    """For a finished staging: whether it did not stage its range (cancelled, failed or refused)."""
    return staging.cancelled() or staging.exception() is not None or not staging.result()


def _worker_connection_params(conn: _Connection) -> dict[str, str]:
    params = dict(conn.get_dsn_parameters())
    password = conn.info.password
    # libpq reports "" for a connection that authenticated without a password.
    if password:
        params["password"] = password
    return params


_coordinator: ParallelCoordinator | None = None


def process_blocks(conn: _Connection, first_block: int, last_block: int) -> None:
    """haf_app_driver.py's --process-python entry point: one delivered range, in the driver's
    transaction on `conn`, which this does not commit."""
    global _coordinator
    if _coordinator is None:
        import psycopg2

        _coordinator = ParallelCoordinator(schema_from_env(), parallelism_from_env(), psycopg2.connect, psycopg2.Error)
    _coordinator.process(conn, first_block, last_block)
