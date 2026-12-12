"""A tiny HTTP service with metrics, logs and a way to fail on demand.

It exists so the observability stack has something real to watch: every request
is counted, timed and logged, and /work?fail=1 returns a 500 so the error-rate
alert can be triggered in a test instead of waiting for a real incident.
"""

from __future__ import annotations

import logging
import os
import random
import time

from flask import Flask, jsonify, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

SERVICE = os.environ.get("SERVICE_NAME", "api")

logging.basicConfig(
    level=logging.INFO,
    format='{"time":"%(asctime)s","level":"%(levelname)s","service":"'
    + SERVICE
    + '","msg":"%(message)s"}',
)
log = logging.getLogger(SERVICE)

REQUEST_COUNT = Counter(
    "http_requests_total",
    "HTTP requests by method, route and status.",
    ["method", "path", "status"],
)
REQUEST_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency.",
    ["method", "path"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5),
)
JOBS_DONE = Counter("api_jobs_total", "Units of work completed.")

app = Flask(__name__)


@app.before_request
def _start():
    request.started_at = time.perf_counter()


@app.after_request
def _record(response):
    route = request.url_rule.rule if request.url_rule else request.path
    elapsed = time.perf_counter() - getattr(request, "started_at", time.perf_counter())
    REQUEST_COUNT.labels(request.method, route, str(response.status_code)).inc()
    REQUEST_LATENCY.labels(request.method, route).observe(elapsed)
    log.info("%s %s %s %.3fs", request.method, route, response.status_code, elapsed)
    return response


@app.get("/healthz")
def healthz():
    return {"status": "ok", "service": SERVICE}


@app.get("/metrics")
def metrics():
    return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}


@app.get("/work")
def work():
    # A little latency so the p95 panel has something to show.
    time.sleep(random.uniform(0.005, 0.06))
    if request.args.get("fail") == "1":
        log.error("work failed on purpose")
        return jsonify(error="deliberate failure"), 500
    JOBS_DONE.inc()
    return {"status": "done", "service": SERVICE}
