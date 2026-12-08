import fakeredis
import pytest
import redis
from sqlalchemy import create_engine
from sqlalchemy.pool import StaticPool

from src import migrate
from src.app import create_app


def sqlite_engine():
    # One shared in-memory DB across connections
    engine = create_engine("sqlite://", connect_args={"check_same_thread": False}, poolclass=StaticPool)
    migrate.run(engine)
    return engine


@pytest.fixture
def client():
    app = create_app(redis_client=fakeredis.FakeRedis(decode_responses=True), engine=sqlite_engine())
    app.testing = True
    return app.test_client()


@pytest.fixture
def client_no_redis():
    broken = redis.Redis(host="127.0.0.1", port=1, socket_connect_timeout=0.1)
    app = create_app(redis_client=broken, engine=sqlite_engine())
    return app.test_client()


def test_healthz(client):
    resp = client.get("/healthz")
    assert resp.status_code == 200
    assert resp.get_json()["status"] == "ok"


def test_readyz_all_ok(client):
    resp = client.get("/readyz")
    assert resp.status_code == 200
    assert resp.get_json()["checks"] == {"database": "ok", "cache": "ok"}


def test_readyz_redis_down_is_still_ready(client_no_redis):
    resp = client_no_redis.get("/readyz")
    assert resp.status_code == 200
    assert resp.get_json()["checks"]["cache"] == "degraded"


def test_readyz_database_down():
    engine = create_engine("postgresql+psycopg://u:p@127.0.0.1:1/x", connect_args={"connect_timeout": 1})
    app = create_app(redis_client=fakeredis.FakeRedis(decode_responses=True), engine=engine)
    assert app.test_client().get("/readyz").status_code == 503


def test_create_and_get_order_uses_cache(client):
    resp = client.post("/orders", json={"item": "keyboard", "quantity": 2})
    assert resp.status_code == 201
    order = resp.get_json()
    first = client.get(f"/orders/{order['id']}")
    second = client.get(f"/orders/{order['id']}")
    assert first.headers["X-Cache"] == "MISS"
    assert second.headers["X-Cache"] == "HIT"
    assert second.get_json()["item"] == "keyboard"
    assert second.get_json()["quantity"] == 2


def test_works_without_redis(client_no_redis):
    order = client_no_redis.post("/orders", json={"item": "mouse"}).get_json()
    resp = client_no_redis.get(f"/orders/{order['id']}")
    assert resp.status_code == 200
    assert resp.headers["X-Cache"] == "MISS"


def test_list_and_stats(client):
    for i in range(3):
        client.post("/orders", json={"item": f"item-{i}", "quantity": 1})
    assert len(client.get("/orders?limit=2").get_json()) == 2
    stats = client.get("/stats").get_json()
    assert stats["orders_total"] == 3
    assert stats["orders_created_counter"] == 3


@pytest.mark.parametrize("body", [{}, {"item": "x", "quantity": 0}, {"item": "x", "quantity": "2"},
                                  {"item": "x" * 201}])
def test_create_order_validation(client, body):
    assert client.post("/orders", json=body).status_code == 400


def test_unknown_order_404(client):
    assert client.get("/orders/does-not-exist").status_code == 404


def test_request_id_propagated(client):
    resp = client.get("/healthz", headers={"X-Request-ID": "abc-123"})
    assert resp.headers["X-Request-ID"] == "abc-123"


def test_metrics_exposed(client):
    client.get("/healthz")
    assert b"http_requests_total" in client.get("/metrics").data


def test_chaos_disabled_by_default(client):
    assert client.get("/chaos/error").status_code == 403


def test_password_file_is_read_for_each_new_connection(tmp_path, monkeypatch):
    from src import db
    pw = tmp_path / "password"
    pw.write_text("first\n")
    monkeypatch.setenv("DB_PASSWORD_FILE", str(pw))
    engine = db.make_engine("postgresql+psycopg://u@127.0.0.1:1/x")
    seen = []
    monkeypatch.setattr(engine.dialect, "connect", lambda *a, **kw: seen.append(kw["password"]) or 1 / 0)
    for value in ("first", "rotated"):
        pw.write_text(value)
        with pytest.raises(Exception):
            engine.connect()
    assert seen == ["first", "rotated"]


def test_migrations_are_idempotent():
    engine = create_engine("sqlite://")
    assert migrate.run(engine) == ["001_create_orders", "002_orders_created_at_idx"]
    assert migrate.run(engine) == []
