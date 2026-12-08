"""orders-api: a small order service used to demo the platform.

Emits structured JSON logs (one line per request) so CloudWatch Logs metric
filters and Logs Insights queries can work on fields like status and latency.
"""
import json
import logging
import os
import sys
import time
import uuid

import redis
from flask import Flask, g, jsonify, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

APP_VERSION = os.getenv("APP_VERSION", "dev")

REQUESTS = Counter("http_requests_total", "HTTP requests", ["method", "path", "status"])
LATENCY = Histogram("http_request_duration_seconds", "Request latency", ["path"])


class JsonFormatter(logging.Formatter):
    def format(self, record):
        payload = {
            "ts": self.formatTime(record, "%Y-%m-%dT%H:%M:%S"),
            "level": record.levelname,
            "logger": record.name,
            "msg": record.getMessage(),
            "version": APP_VERSION,
        }
        payload.update(getattr(record, "extra_fields", {}))
        return json.dumps(payload)


def _logger():
    log = logging.getLogger("orders-api")
    if not log.handlers:
        handler = logging.StreamHandler(sys.stdout)
        handler.setFormatter(JsonFormatter())
        log.addHandler(handler)
        log.setLevel(os.getenv("LOG_LEVEL", "INFO"))
        log.propagate = False
    return log


def create_app(redis_client=None):
    app = Flask(__name__)
    log = _logger()
    store = redis_client or redis.Redis(
        host=os.getenv("REDIS_HOST", "localhost"),
        port=int(os.getenv("REDIS_PORT", "6379")),
        decode_responses=True,
        socket_connect_timeout=2,
    )

    @app.before_request
    def _start():
        g.start = time.perf_counter()
        g.request_id = request.headers.get("X-Request-ID", str(uuid.uuid4()))

    @app.after_request
    def _log(resp):
        elapsed = time.perf_counter() - g.start
        path = request.url_rule.rule if request.url_rule else "unmatched"
        REQUESTS.labels(request.method, path, resp.status_code).inc()
        LATENCY.labels(path).observe(elapsed)
        resp.headers["X-Request-ID"] = g.request_id
        if path != "/metrics":
            log.info("request", extra={"extra_fields": {
                "request_id": g.request_id,
                "method": request.method,
                "path": path,
                "status": resp.status_code,
                "latency_ms": round(elapsed * 1000, 2),
            }})
        return resp

    @app.get("/healthz")
    def healthz():
        # Liveness: the process is up. Does not touch dependencies.
        return jsonify(status="ok", version=APP_VERSION)

    @app.get("/readyz")
    def readyz():
        # Readiness: only take traffic when Redis is reachable.
        try:
            store.ping()
            return jsonify(status="ready")
        except redis.RedisError as exc:
            log.error("redis not reachable", extra={"extra_fields": {"error": str(exc)}})
            return jsonify(status="not-ready"), 503

    @app.get("/metrics")
    def metrics():
        return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}

    @app.post("/orders")
    def create_order():
        body = request.get_json(silent=True) or {}
        item, qty = body.get("item"), body.get("quantity", 1)
        if not item or not isinstance(qty, int) or qty < 1:
            return jsonify(error="item (string) and quantity (int >= 1) are required"), 400
        order_id = str(uuid.uuid4())
        order = {"id": order_id, "item": item, "quantity": qty, "status": "CREATED"}
        store.hset(f"order:{order_id}", mapping={k: str(v) for k, v in order.items()})
        store.incr("stats:orders_created")
        return jsonify(order), 201

    @app.get("/orders/<order_id>")
    def get_order(order_id):
        data = store.hgetall(f"order:{order_id}")
        if not data:
            return jsonify(error="not found"), 404
        data["quantity"] = int(data["quantity"])
        return jsonify(data)

    @app.get("/stats")
    def stats():
        return jsonify(orders_created=int(store.get("stats:orders_created") or 0))

    @app.get("/chaos/error")
    def chaos_error():
        # Used in demos to trigger the 5xx CloudWatch alarm on purpose.
        if os.getenv("CHAOS_ENABLED", "false").lower() != "true":
            return jsonify(error="chaos disabled"), 403
        return jsonify(error="injected failure"), 500

    return app


if __name__ == "__main__":
    create_app().run(host="0.0.0.0", port=int(os.getenv("PORT", "8080")))
