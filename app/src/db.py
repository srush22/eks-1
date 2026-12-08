"""Database access (PostgreSQL in every real environment, SQLite in unit tests)."""
import os
from urllib.parse import quote_plus

from sqlalchemy import Column, DateTime, Integer, MetaData, String, Table, create_engine, event, func

metadata = MetaData()

orders = Table(
    "orders", metadata,
    Column("id", String(36), primary_key=True),
    Column("item", String(200), nullable=False),
    Column("quantity", Integer, nullable=False),
    Column("status", String(20), nullable=False, server_default="CREATED"),
    Column("created_at", DateTime(timezone=True), nullable=False, server_default=func.now()),
)


def database_url():
    """DATABASE_URL wins; otherwise build it from the DB_* variables the Helm chart injects.

    In EKS, DB_USERNAME / DB_PASSWORD come from a Kubernetes Secret that External Secrets
    syncs from the RDS-managed secret in AWS Secrets Manager.
    """
    if os.getenv("DATABASE_URL"):
        return os.environ["DATABASE_URL"]
    user = quote_plus(os.getenv("DB_USERNAME", "orders"))
    password = quote_plus(os.getenv("DB_PASSWORD", "orders"))
    host = os.getenv("DB_HOST", "localhost")
    port = os.getenv("DB_PORT", "5432")
    name = os.getenv("DB_NAME", "orders")
    sslmode = os.getenv("DB_SSLMODE", "prefer")
    return f"postgresql+psycopg://{user}:{password}@{host}:{port}/{name}?sslmode={sslmode}"


def read_password_file(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read().strip()


def make_engine(url=None):
    url = url or database_url()
    kwargs = {"pool_pre_ping": True}
    if url.startswith("postgresql"):
        # Small pool per pod: pods x workers x pool_size must stay under RDS max_connections.
        kwargs.update(pool_size=int(os.getenv("DB_POOL_SIZE", "5")), max_overflow=5,
                      pool_recycle=1800, connect_args={"connect_timeout": 3})
    engine = create_engine(url, **kwargs)

    password_file = os.getenv("DB_PASSWORD_FILE")
    if password_file and engine.dialect.name == "postgresql":
        # RDS rotates the managed master password (every 7 days by default). The password is
        # mounted from a Kubernetes Secret volume, which the kubelet updates in place, and is
        # re-read for every *new* connection, so rotation needs no pod restart.
        @event.listens_for(engine, "do_connect")
        def _fresh_password(dialect, conn_rec, cargs, cparams):
            cparams["password"] = read_password_file(password_file)
    return engine
