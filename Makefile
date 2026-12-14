.PHONY: up down reload logs ps smoke smoke-live names omp-send omp-schedule-install omp-schedule-uninstall test-config test-dashboards test-telemetry test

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

smoke-live:
	bash scripts/smoke.sh live

names:
	bash scripts/smoke.sh names

omp-send:
	@python3 scripts/omp-send.py

omp-schedule-install:
	@python3 scripts/omp-schedule.py install

omp-schedule-uninstall:
	@python3 scripts/omp-schedule.py uninstall

test-config:
	bash scripts/test-config.sh
	bash scripts/test-dashboards.sh

test-dashboards:
	bash scripts/test-dashboards.sh

test-telemetry:
	bash scripts/test-telemetry.sh

test: test-config test-telemetry
