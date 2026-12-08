"""Tiny versioned migration runner.

Runs as an init container of every new pod (`python -m src.migrate`), so the schema
is updated before the app container starts. A Postgres advisory lock makes concurrent
pods wait for each other instead of racing; already-applied versions are skipped.
(A Helm pre-upgrade hook Job is the other common option, but pre-install hooks run
before the chart's Secrets/ServiceAccount exist, which breaks the first install.)
Each migration runs once and is recorded in schema_migrations.
Rule for zero-downtime deploys: migrations must be backward compatible with the
previous app version (add columns/tables; never drop or rename in the same release),
because old pods keep serving traffic during the rolling update and after a rollback.
"""
import logging
import os
import sys
import time

from sqlalchemy import text
from sqlalchemy.exc import OperationalError

from src.db import make_engine

log = logging.getLogger("migrate")

MIGRATIONS = [
    ("001_create_orders", """
        CREATE TABLE IF NOT EXISTS orders (
            id          VARCHAR(36) PRIMARY KEY,
            item        VARCHAR(200) NOT NULL,
            quantity    INTEGER NOT NULL CHECK (quantity > 0),
            status      VARCHAR(20) NOT NULL DEFAULT 'CREATED',
            created_at  TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP
        )"""),
    ("002_orders_created_at_idx",
     "CREATE INDEX IF NOT EXISTS idx_orders_created_at ON orders (created_at)"),
]


def wait_for_db(engine, attempts=int(os.getenv("DB_WAIT_ATTEMPTS", "30")), delay=2):
    """Init containers start before the DB is reachable (new RDS, dev Postgres pod starting)."""
    for attempt in range(1, attempts + 1):
        try:
            with engine.connect() as conn:
                conn.execute(text("SELECT 1"))
            return
        except OperationalError as exc:
            log.warning("database not ready (%s/%s): %s", attempt, attempts, str(exc)[:200])
            if attempt == attempts:
                raise
            time.sleep(delay)


def run(engine=None):
    engine = engine or make_engine()
    applied_now = []
    with engine.begin() as conn:
        if engine.dialect.name == "postgresql":
            # Only one migration Job may run at a time (e.g. two pipelines racing).
            conn.execute(text("SELECT pg_advisory_xact_lock(724242)"))
        conn.execute(text("""CREATE TABLE IF NOT EXISTS schema_migrations (
            version VARCHAR(100) PRIMARY KEY,
            applied_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP)"""))
        done = {r[0] for r in conn.execute(text("SELECT version FROM schema_migrations"))}
        for version, sql in MIGRATIONS:
            if version in done:
                continue
            log.info("applying %s", version)
            conn.execute(text(sql))
            conn.execute(text("INSERT INTO schema_migrations (version) VALUES (:v)"), {"v": version})
            applied_now.append(version)
    return applied_now


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, stream=sys.stdout)
    eng = make_engine()
    wait_for_db(eng)
    applied = run(eng)
    log.info("migrations complete; applied this run: %s", applied or "none")
