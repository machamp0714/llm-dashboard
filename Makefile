.PHONY: up down reload logs ps smoke names test-config test-dashboards test-telemetry test

up:
	docker compose up -d

down:
	docker compose down

reload:
	docker compose up -d --force-recreate

logs:
	docker compose logs -f --tail=100

ps:
	docker compose ps

smoke:
	bash scripts/smoke.sh

names:
	@curl -s 'http://localhost:9090/api/v1/label/__name__/values' | tr ',' '\n' | grep claude_code || echo "no claude_code metrics yet"

test-config:
	bash scripts/test-config.sh
	bash scripts/test-dashboards.sh

test-dashboards:
	bash scripts/test-dashboards.sh

test-telemetry:
	bash scripts/test-telemetry.sh

test: test-config test-telemetry
