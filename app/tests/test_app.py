import fakeredis
import pytest

from src.app import create_app


@pytest.fixture
def client():
    app = create_app(redis_client=fakeredis.FakeRedis(decode_responses=True))
    app.testing = True
    return app.test_client()


def test_healthz(client):
    resp = client.get("/healthz")
    assert resp.status_code == 200
    assert resp.get_json()["status"] == "ok"


def test_readyz_when_redis_up(client):
    assert client.get("/readyz").status_code == 200


def test_readyz_when_redis_down():
    import redis
    broken = redis.Redis(host="127.0.0.1", port=1, socket_connect_timeout=0.1)
    app = create_app(redis_client=broken)
    assert app.test_client().get("/readyz").status_code == 503


def test_create_and_get_order(client):
    resp = client.post("/orders", json={"item": "keyboard", "quantity": 2})
    assert resp.status_code == 201
    order = resp.get_json()
    fetched = client.get(f"/orders/{order['id']}").get_json()
    assert fetched["item"] == "keyboard"
    assert fetched["quantity"] == 2
    assert client.get("/stats").get_json()["orders_created"] == 1


@pytest.mark.parametrize("body", [{}, {"item": "x", "quantity": 0}, {"item": "x", "quantity": "2"}])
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
