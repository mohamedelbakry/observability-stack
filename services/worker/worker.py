"""A background worker with a queue it can be told to build up.

The point is the metrics: jobs processed, job duration and queue depth. The
queue depth can be set over HTTP so a test can push it past the alert threshold
without waiting for real traffic.
"""

from __future__ import annotations

import logging
import os
import random
import threading
import time

from flask import Flask, jsonify, request
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    Counter,
    Gauge,
    Histogram,
    generate_latest,
)

SERVICE = os.environ.get("SERVICE_NAME", "worker")

logging.basicConfig(
    level=logging.INFO,
    format='{"time":"%(asctime)s","level":"%(levelname)s","service":"'
    + SERVICE
    + '","msg":"%(message)s"}',
)
log = logging.getLogger(SERVICE)

QUEUE_DEPTH = Gauge("worker_queue_depth", "Items waiting in the queue.")
JOBS_PROCESSED = Counter("worker_jobs_processed_total", "Jobs processed since start.")
JOB_DURATION = Histogram(
    "worker_job_duration_seconds",
    "How long a job took.",
    buckets=(0.01, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0),
)

app = Flask(__name__)

# The queue is a number in this process. A real worker would read it from a
# broker; here it has to be settable so a test can build a backlog on purpose.
_queue_depth = 0


def set_depth(depth: int) -> None:
    global _queue_depth
    _queue_depth = depth
    QUEUE_DEPTH.set(depth)


def _loop() -> None:
    """Process jobs forever, draining the queue we were told about."""
    while True:
        time.sleep(1)
        if _queue_depth <= 0:
            continue
        started = time.perf_counter()
        time.sleep(random.uniform(0.01, 0.05))
        JOB_DURATION.observe(time.perf_counter() - started)
        JOBS_PROCESSED.inc()
        set_depth(max(0, _queue_depth - 1))
        log.info("processed one job, %s left", _queue_depth)


@app.get("/healthz")
def healthz():
    return {"status": "ok", "service": SERVICE}


@app.get("/metrics")
def metrics():
    return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}


@app.post("/control/queue")
def set_queue():
    payload = request.get_json(silent=True) or {}
    depth = payload.get("depth")
    if not isinstance(depth, int) or depth < 0:
        return jsonify(
            error="field 'depth' is required and must be a non-negative integer"
        ), 400
    set_depth(depth)
    log.warning("queue depth set to %s", depth)
    return {"queue_depth": depth}


if __name__ == "__main__":
    threading.Thread(target=_loop, daemon=True).start()
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8000")))
