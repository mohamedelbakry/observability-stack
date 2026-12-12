.PHONY: up down logs verify lint rules

up:
	docker compose up -d --build

down:
	docker compose down -v

logs:
	docker compose logs -f api worker

verify:
	bash scripts/verify-alerts.sh

lint:
	ruff check services && ruff format --check services && shellcheck scripts/*.sh

rules:
	docker run --rm --entrypoint promtool -v "$PWD/observability/prometheus:/etc/prometheus:ro" prom/prometheus:v3.17.0 check rules /etc/prometheus/rules/api.rules.yml /etc/prometheus/rules/worker.rules.yml
