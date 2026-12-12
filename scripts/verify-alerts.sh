#!/usr/bin/env bash
# Brings the stack up, checks nothing is firing, breaks two things on purpose,
# and fails unless both alerts reach firing state and Alertmanager, and unless
# Loki has the service logs. This is the test that proves the stack works.
set -euo pipefail

# An array, so word splitting does not depend on the shell.
COMPOSE=(docker compose)
PROM=${PROM:-http://localhost:9090}
AM=${AM:-http://localhost:9093}
LOKI=${LOKI:-http://localhost:3100}
GRAFANA=${GRAFANA:-http://localhost:3000}

log() { printf '\n== %s\n' "$*"; }

cleanup() {
  log "collecting container logs into /tmp/observability-stack.log"
  "${COMPOSE[@]}" logs --no-color > /tmp/observability-stack.log 2>&1 || true
  "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_for_url() { # url, seconds, label
  local url=$1 deadline=$(( SECONDS + $2 )) label=$3
  until curl -fsS "$url" >/dev/null 2>&1; do
    if (( SECONDS > deadline )); then
      echo "timed out waiting for $label at $url" >&2
      return 1
    fi
    sleep 1
  done
  echo "  $label is up"
}

rule_state() { # alertname
  curl -fsS "$PROM/api/v1/rules" |
    jq -r --arg n "$1" '[.data.groups[].rules[] | select(.name == $n) | .state] | first // "absent"'
}

wait_for_state() { # alertname, expected, seconds
  local name=$1 expected=$2 deadline=$(( SECONDS + $3 ))
  while :; do
    local state
    state=$(rule_state "$name")
    echo "  $name: $state"
    if [ "$state" = "$expected" ]; then return 0; fi
    if (( SECONDS > deadline )); then
      echo "timed out waiting for $name to be $expected (last state: $state)" >&2
      return 1
    fi
    sleep 3
  done
}

log "starting the stack"
"${COMPOSE[@]}" up -d --build

log "waiting for the endpoints"
wait_for_url "$PROM/-/ready" 120 prometheus
wait_for_url "$AM/-/ready" 120 alertmanager
wait_for_url "$LOKI/ready" 120 loki
wait_for_url "http://localhost:8081/healthz" 120 api
wait_for_url "http://localhost:8082/healthz" 120 worker
wait_for_url "$GRAFANA/api/health" 120 grafana

log "nothing should be firing yet"
sleep 12
for name in ApiDown ApiErrorRateHigh WorkerQueueBacklog WorkerStalled; do
  state=$(rule_state "$name")
  if [ "$state" != "inactive" ]; then
    echo "$name should be inactive, it is $state" >&2
    exit 1
  fi
  echo "  $name: inactive"
done

log "sending failing requests to the api for 30 seconds"
(
  for _ in $(seq 1 60); do
    curl -s -o /dev/null "http://localhost:8081/work?fail=1" || true
    sleep 0.5
  done
) &
FAIL_LOOP=$!

log "pushing the worker queue to 200"
curl -fsS -X POST -H 'Content-Type: application/json' -d '{"depth": 200}' \
  http://localhost:8082/control/queue >/dev/null

log "waiting for ApiErrorRateHigh to fire"
wait_for_state ApiErrorRateHigh firing 120

log "waiting for WorkerQueueBacklog to fire"
wait_for_state WorkerQueueBacklog firing 120

wait "$FAIL_LOOP" || true

log "waiting for Alertmanager to receive both alerts"
deadline=$(( SECONDS + 60 ))
while :; do
  names=$(curl -fsS "$AM/api/v2/alerts" | jq -r '.[].labels.alertname' | sort -u | tr '\n' ' ')
  echo "  alertmanager has: ${names:-nothing}"
  case "$names" in
    *ApiErrorRateHigh*WorkerQueueBacklog*) break ;;
    *WorkerQueueBacklog*ApiErrorRateHigh*) break ;;
  esac
  if (( SECONDS > deadline )); then
    echo "Alertmanager did not receive both alerts" >&2
    exit 1
  fi
  sleep 3
done

log "waiting for Loki to hold the api logs"
deadline=$(( SECONDS + 60 ))
while :; do
  count=$(curl -fsS --get "$LOKI/loki/api/v1/query_range" \
    --data-urlencode 'query={service="api"}' \
    --data-urlencode 'limit=5' 2>/dev/null |
    jq -r '[.data.result[].values[]] | length' 2>/dev/null || echo 0)
  echo "  log lines from the api service: ${count:-0}"
  if [ "${count:-0}" -ge 1 ]; then break; fi
  if (( SECONDS > deadline )); then
    echo "Loki has no api logs" >&2
    exit 1
  fi
  sleep 3
done

log "checking both dashboards are provisioned"
curl -fsS -u admin:admin "$GRAFANA/api/search?type=dash-db" | jq -r '.[].title' > /tmp/dashboards.txt
cat /tmp/dashboards.txt
grep -q 'API overview' /tmp/dashboards.txt
grep -q 'Worker overview' /tmp/dashboards.txt

log "all checks passed: both alerts fired, both reached Alertmanager, logs arrived, dashboards exist"
