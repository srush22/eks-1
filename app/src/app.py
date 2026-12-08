"""orders-api: a small order service used to demo the platform.

* PostgreSQL (Amazon RDS) is the system of record for orders.
* Redis (ElastiCache) is a read-through cache and a counter. It is optional:
  if Redis is down the API keeps working from the database (graceful degradation).
* Emits structured JSON logs (one line per request) so CloudWatch Logs metric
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
from sqlalchemy import insert, select, text
from sqlalchemy.exc import SQLAlchemyError

from src.db import make_engine, orders

APP_VERSION = os.getenv("APP_VERSION", "dev")

REQUESTS = Counter("http_requests_total", "HTTP requests", ["method", "path", "status"])
LATENCY = Histogram("http_request_duration_seconds", "Request latency", ["path"])
CACHE = Counter("orders_cache_total", "Order cache lookups", ["result"])
CACHE_TTL = int(os.getenv("CACHE_TTL_SECONDS", "300"))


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


def create_app(redis_client=None, engine=None):
    app = Flask(__name__)
    log = _logger()
    engine = engine or make_engine()
    cache = redis_client or redis.Redis(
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

    def cache_call(fn, *args, **kwargs):
        """Redis is best-effort: log and carry on if it is unavailable."""
        try:
            return getattr(cache, fn)(*args, **kwargs)
        except redis.RedisError as exc:
            log.warning("redis unavailable", extra={"extra_fields": {"op": fn, "error": str(exc)}})
            return None

    def serialize(row):
        return {"id": row.id, "item": row.item, "quantity": row.quantity, "status": row.status,
                "created_at": row.created_at.isoformat() if row.created_at else None}

    @app.get("/readyz")
    def readyz():
        # Readiness: the database is required; Redis is reported but optional.
        checks = {}
        try:
            with engine.connect() as conn:
                conn.execute(text("SELECT 1"))
            checks["database"] = "ok"
        except SQLAlchemyError as exc:
            log.error("database not reachable", extra={"extra_fields": {"error": str(exc)[:300]}})
            checks["database"] = "down"
        checks["cache"] = "ok" if cache_call("ping") else "degraded"
        ready = checks["database"] == "ok"
        return jsonify(status="ready" if ready else "not-ready", checks=checks), (200 if ready else 503)

    @app.get("/metrics")
    def metrics():
        return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}

    @app.post("/orders")
    def create_order():
        body = request.get_json(silent=True) or {}
        item, qty = body.get("item"), body.get("quantity", 1)
        if not item or not isinstance(item, str) or len(item) > 200 or not isinstance(qty, int) or qty < 1:
            return jsonify(error="item (string <= 200 chars) and quantity (int >= 1) are required"), 400
        order_id = str(uuid.uuid4())
        with engine.begin() as conn:
            conn.execute(insert(orders).values(id=order_id, item=item, quantity=qty, status="CREATED"))
            row = conn.execute(select(orders).where(orders.c.id == order_id)).one()
        cache_call("incr", "stats:orders_created")
        return jsonify(serialize(row)), 201

    @app.get("/orders/<order_id>")
    def get_order(order_id):
        cached = cache_call("get", f"order:{order_id}")
        if cached:
            CACHE.labels("hit").inc()
            return app.response_class(cached, mimetype="application/json", headers={"X-Cache": "HIT"})
        CACHE.labels("miss").inc()
        with engine.connect() as conn:
            row = conn.execute(select(orders).where(orders.c.id == order_id)).one_or_none()
        if row is None:
            return jsonify(error="not found"), 404
        payload = json.dumps(serialize(row))
        cache_call("setex", f"order:{order_id}", CACHE_TTL, payload)
        return app.response_class(payload, mimetype="application/json", headers={"X-Cache": "MISS"})

    @app.get("/orders")
    def list_orders():
        limit = min(request.args.get("limit", 20, type=int), 100)
        with engine.connect() as conn:
            rows = conn.execute(select(orders).order_by(orders.c.created_at.desc()).limit(limit)).all()
        return jsonify([serialize(r) for r in rows])

    @app.get("/stats")
    def stats():
        with engine.connect() as conn:
            total = conn.execute(text("SELECT COUNT(*) FROM orders")).scalar_one()
        return jsonify(orders_total=total,
                       orders_created_counter=int(cache_call("get", "stats:orders_created") or 0))

    @app.get("/chaos/error")
    def chaos_error():
        # Used in demos to trigger the 5xx CloudWatch alarm on purpose.
        if os.getenv("CHAOS_ENABLED", "false").lower() != "true":
            return jsonify(error="chaos disabled"), 403
        return jsonify(error="injected failure"), 500

    return app


if __name__ == "__main__":
    create_app().run(host="0.0.0.0", port=int(os.getenv("PORT", "8080")))
