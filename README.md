# observability-stack

Prometheus, Grafana, Loki and Alertmanager around two small services that really
run, with one dashboard per service and alert rules that are proven to fire. The
proof is `scripts/verify-alerts.sh`: it starts the stack, checks nothing is
firing, breaks two things on purpose, and fails unless both alerts reach firing
state and Alertmanager, the logs arrive in Loki, and both dashboards are
provisioned. That script is what the pipeline runs.

## What is in the stack

| Piece | Port | What it is |
| --- | --- | --- |
| `api` | 8081 | Flask service with metrics, JSON logs and a `/work?fail=1` endpoint that returns 500 on demand |
| `worker` | 8082 | Background worker with jobs processed, job duration and a queue depth that can be set over HTTP |
| Prometheus | 9090 | Scrapes both services every 5 seconds, evaluates four alert rules |
| Alertmanager | 9093 | Groups the alerts; no external receiver, so nothing leaves your machine |
| Loki | 3100 | Log store, filesystem backend |
| Promtail | 9080 | Follows the Docker container logs and labels them with the compose service name |
| Grafana | 3000 | Provisions the Prometheus and Loki datasources and both dashboards (admin / admin, local only) |

## Run it

```bash
docker compose up -d --build
```

Then open http://localhost:3000 for Grafana and http://localhost:9090 for
Prometheus. To watch an alert go from inactive to pending to firing:

```bash
curl "http://localhost:8081/work?fail=1"   # once, to see the counter move
for _ in $(seq 1 60); do curl -s -o /dev/null "http://localhost:8081/work?fail=1"; sleep 0.5; done &
curl -X POST -H 'Content-Type: application/json' -d '{"depth": 200}' http://localhost:8082/control/queue
open http://localhost:9090/alerts
```

## The test

```bash
bash scripts/verify-alerts.sh
```

It takes about two minutes and does this:

1. brings the stack up and waits for all six endpoints
2. asserts all four rules are `inactive` before anything is broken
3. sends failing requests to the api for 30 seconds and pushes the worker queue
   to 200, so `ApiErrorRateHigh` and `WorkerQueueBacklog` must fire
4. waits for both to reach `firing` in Prometheus
5. waits for Alertmanager to hold both alerts
6. waits for Loki to return log lines for `{service="api"}`
7. checks both dashboards are provisioned in Grafana
8. tears the stack down and writes every container log to
   `/tmp/observability-stack.log`, which the pipeline uploads when a run fails

Nothing is stubbed. The alerts fire because the metrics really crossed their
thresholds.

## The rules

| Alert | Expression | Fires when |
| --- | --- | --- |
| `ApiDown` | `up{job="api"} == 0` | Prometheus cannot scrape the api for 20 seconds |
| `ApiErrorRateHigh` | 5xx ratio over one minute > 10% | More than a tenth of requests fail for 15 seconds |
| `WorkerQueueBacklog` | `worker_queue_depth > 10` | The queue stays above ten for 15 seconds |
| `WorkerStalled` | no jobs processed in two minutes with work queued | The worker is stuck with work to do |

The intervals are short (5 second scrape, 5 second evaluation) because the point
is a test that finishes quickly. A production stack would use 15 or 30 seconds
and longer `for` windows, and the same rules would work unchanged.

## Design decisions, and why

**Two dashboards, not one.** Each service gets the panels that describe it and
its own log stream. A single "everything" dashboard is where signals go to hide.

**Logs are labelled by compose service, not by container id.** Promtail rewrites
the Docker labels into `service`, so `{service="api"}` in Grafana means the same
thing after a container restart. Container ids change; service names do not.

**Alertmanager is included with no receivers.** Alerts are accepted and grouped,
and nothing is sent anywhere. Wiring a real receiver means an endpoint and a
credential, and neither belongs in a public repository.

**The test drives the metrics, not the clock.** It sets the worker queue depth
over an HTTP endpoint and makes the api return 500s on demand, so the alerts are
triggered in seconds instead of waiting for real traffic to go wrong. The
services have those control surfaces only because they are demo services; the
alert rules themselves are ordinary.

**Prometheus keeps two hours of data.** Enough to see the test work and not
enough to fill a laptop disk.

## What this deliberately does not do

No TLS, no authentication in front of Prometheus, Loki or Alertmanager, no
long-term storage and no production retention. Running this beyond a laptop
means putting Grafana behind a proxy, giving Loki an object store, and adding a
real Alertmanager receiver.
