# Усі команди виконуються всередині контейнера через Sail (див. CLAUDE.md).
SAIL := ./vendor/bin/sail

.DEFAULT_GOAL := help
.PHONY: help up up-ollama up-obs up-workers up-all down test stan pint pint-check artisan shell composer check test-js queue-setup worker worker-generation workers-restart reverb-logs build reindex ai-usage search-eval search-stats openapi openapi-check demo-up demo-url demo-check demo-down tf-fmt tf-validate aws-login aws-whoami tf-bootstrap-plan tf-bootstrap-apply tf-init tf-plan tf-apply tf-destroy prod-build prod-up prod-migrate prod-seed prod-down prod-ps prod-logs prod-stats prod-smoke prod-push prod-backup restore-drill prod-restore backup-list restore-drill-s3 obs-check secrets-test

help: ## Список команд
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-12s\033[0m %s\n",$$1,$$2}'

up: ## Базові сервіси (app, reverb, pgsql, redis, rabbitmq)
	$(SAIL) up -d

up-ollama: ## + Ollama (profile ollama)
	$(SAIL) --profile ollama up -d

up-obs: ## + Prometheus/Loki/Grafana (profile obs)
	$(SAIL) --profile obs up -d

up-workers: ## + воркери embeddings і generation окремими контейнерами (profile workers)
	$(SAIL) --profile workers up -d

up-all: ## Усе разом (обережно з RAM)
	$(SAIL) --profile ollama --profile obs --profile workers up -d

down: ## Зупинити всі сервіси (включно з profiles)
	$(SAIL) --profile ollama --profile obs --profile workers --profile demo down

test: ## Pest
	$(SAIL) pest

stan: ## PHPStan/Larastan
	$(SAIL) php vendor/bin/phpstan analyse --memory-limit=1G

test-js: ## JS-тести фронту (Vitest + jsdom): стани деградації, WebSocket, помилки API
	$(SAIL) npm test

pint: ## Pint (виправляє стиль)
	$(SAIL) pint

pint-check: ## Pint без змін файлів (для CI)
	$(SAIL) pint --test

check: pint-check stan openapi-check test test-js ## Pint → PHPStan → OpenAPI → Pest → JS-тести

queue-setup: ## RabbitMQ: failed-exchange, DLQ і прив'язки (ідемпотентно)
	$(SAIL) artisan dwellio:rabbitmq-setup

reindex: ## Поставити в чергу квартири без ембединга (потім make worker)
	$(SAIL) artisan listings:reindex

worker: ## Воркер черги embeddings у laravel.test (queue:work; rabbitmq:consume не використовуємо)
	$(SAIL) artisan queue:work rabbitmq --queue=embeddings --timeout=120

worker-generation: ## Воркер черги generation у laravel.test (--timeout 270 > timeout Job-а 240 с)
	$(SAIL) artisan queue:work rabbitmq --queue=generation --timeout=270

workers-restart: ## М'який перезапуск воркерів після зміни коду (дочекаються поточних Job)
	$(SAIL) artisan queue:restart

reverb-logs: ## Логи Reverb
	$(SAIL) logs -f reverb

ai-usage: ## Денне споживання токенів проти бюджетів (лічильники в Redis)
	$(SAIL) artisan ai:usage

search-eval: ## Якість пошуку на golden set; make search-eval c="--rrf-k=10,30,60 --candidates=20,50,100 --details"
	$(SAIL) artisan search:eval $(c)

search-stats: ## Hit rate кешів пошуку за сьогодні (розбір запиту LLM і ембединг)
	$(SAIL) artisan search:cache-stats

openapi: ## Згенерувати docs/openapi.json з коду (Scramble); закомітити разом зі зміною API
	$(SAIL) artisan scramble:export

openapi-check: ## Чи збігається закомічена специфікація з кодом (те саме, що в CI)
	$(SAIL) artisan scramble:export
	git diff --exit-code -- docs/openapi.json

# ---- Публічне демо через Cloudflare Tunnel (День 12) ----
# Змінні shell пріоритетніші за .env при інтерполяції compose.yaml (x-app-env): .env не міняємо.
# Саме `docker compose`, а не sail: скрипт sail робить `source .env` і перетер би APP_ENV/APP_DEBUG.
# Окремий файл кешу конфігу — локальна розробка після демо не підхопить demo-налаштування.
DEMO_ENV := DEMO_MODE=true APP_ENV=production APP_DEBUG=false APP_CONFIG_CACHE=bootstrap/cache/config.demo.php
DEMO_PROFILES := --profile ollama --profile workers --profile demo
DEMO_APP := laravel.test reverb ollama worker-embeddings worker-generation

demo-up: ## Демо: збірка фронту, кеш конфігу, чеклист, прогрів моделей, тунель → публічний URL
	$(DEMO_ENV) docker compose $(DEMO_PROFILES) up -d $(DEMO_APP)
	$(SAIL) npm run build
	rm -f public/hot
	$(SAIL) artisan config:cache
	$(SAIL) artisan demo:check
	@# Довгоживучі процеси читають конфіг лише при старті: перезапускаємо вже з кешем.
	$(DEMO_ENV) docker compose $(DEMO_PROFILES) restart reverb worker-embeddings worker-generation
	-$(SAIL) artisan ai:warmup
	$(DEMO_ENV) docker compose $(DEMO_PROFILES) up -d demo-proxy tunnel
	@$(MAKE) --no-print-directory demo-url

demo-url: ## Публічна адреса тунелю (нова при кожному старті Quick Tunnel)
	@# api.trycloudflare.com — службова адреса з логів (запит тунелю), не адреса демо.
	@for i in $$(seq 1 60); do \
		url=$$($(SAIL) logs tunnel 2>&1 | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | grep -v '//api\.' | tail -1); \
		if [ -n "$$url" ]; then echo "Demo: $$url  (API docs: $$url/docs/api)"; exit 0; fi; \
		sleep 1; \
	done; echo "Tunnel URL not found yet: $(SAIL) logs tunnel"; exit 1

demo-check: ## Передпольотний чеклист демо (у demo-оточенні)
	$(SAIL) artisan demo:check

demo-down: ## Закрити тунель і повернути контейнери до звичайного .env (локальна розробка)
	$(SAIL) --profile demo rm -sf tunnel demo-proxy
	rm -f bootstrap/cache/config.demo.php
	$(SAIL) $(DEMO_PROFILES) up -d $(DEMO_APP)

# Terraform — у Docker-контейнері, без локальної установки. fmt/validate — без AWS-акаунта (state не потрібен).
TF_IMAGE := hashicorp/terraform:1.13
TF := docker run --rm -u $$(id -u):$$(id -g) -e HOME=/tmp -v $(CURDIR)/terraform:/tf $(TF_IMAGE)
# Окремий .terraform для офлайн-перевірки: після `tf-init` з S3-бекендом validate інакше лізе по креди.
TF_OFFLINE := docker run --rm -u $$(id -u):$$(id -g) -e HOME=/tmp -e TF_DATA_DIR=.terraform-offline -v $(CURDIR)/terraform:/tf $(TF_IMAGE)
TF_STACKS := bootstrap envs/prod

tf-fmt: ## terraform fmt (виправляє форматування)
	$(TF) -chdir=/tf fmt -recursive

tf-validate: ## terraform fmt -check + init -backend=false + validate (bootstrap і prod)
	$(TF) -chdir=/tf fmt -check -recursive -diff
	@for s in $(TF_STACKS); do \
		echo "== $$s"; \
		$(TF_OFFLINE) -chdir=/tf/$$s init -backend=false -input=false >/dev/null && \
		$(TF_OFFLINE) -chdir=/tf/$$s validate || exit 1; \
	done

# AWS — без IAM-користувачів і без access keys. `aws login` дає тимчасові ключі (сесія до 12 год).
# dwellio-owner — `aws login` під Builder ID (MFA), лише bootstrap; dwellio-tf — роль dwellio-terraform-deployer (least privilege).
# Акаунт у моделі AWS «Projects»: SCP організації AWS забороняє IAM-користувачам консольний вхід (terraform/bootstrap/deployer_role.tf).
AWS_PROFILE_ADMIN ?= dwellio-owner
AWS_PROFILE_TF    ?= dwellio-tf
AWS_LOGIN_REGION  ?= eu-north-1
p ?= $(AWS_PROFILE_TF)
# -t лише з терміналом: інакше docker падає в CI/скриптах ("stdin is not a terminal").
DOCKER_TTY := $(shell [ -t 0 ] && echo -it || echo -i)
AWS_DOCKER = docker run --rm $(DOCKER_TTY) -u $$(id -u):$$(id -g) -e HOME=/tmp -v $(HOME)/.aws:/tmp/.aws
AWS_IMAGE = amazon/aws-cli:2.32.0
AWS_CLI = $(AWS_DOCKER) $(AWS_IMAGE)
# В образі Terraform немає AWS CLI: ключі дістає CLI, а Terraform отримує їх через env (не в аргументах і не на диску).
# Без -t: TTY додав би зайвий \r у значення. Terraform не оновить ключі сам — довгий apply може не вкластися в їхній строк.
AWS_EXPORT = creds=$$(docker run --rm -u $$(id -u):$$(id -g) -e HOME=/tmp -v $(HOME)/.aws:/tmp/.aws $(AWS_IMAGE) configure export-credentials --profile $(1) --format env) || { echo "Спершу увійдіть: make aws-login p=$(1)" >&2; exit 1; }; eval "$$creds"
TF_AWS = @$(call AWS_EXPORT,$(1)); docker run --rm $(DOCKER_TTY) -u $$(id -u):$$(id -g) -e HOME=/tmp -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN -v $(CURDIR)/terraform:/tf $(TF_IMAGE) -chdir=/tf/$(2)

$(HOME)/.aws:
	mkdir -p $@

aws-login: $(HOME)/.aws ## Увійти в AWS (посилання + код, MFA): make aws-login [p=dwellio-owner]
	$(AWS_CLI) login --remote --profile $(p) --region $(AWS_LOGIN_REGION)

aws-whoami: ## Під ким я зараз в AWS: make aws-whoami [p=dwellio-owner]
	$(AWS_CLI) sts get-caller-identity --profile $(p)

tf-bootstrap-plan: ## Bootstrap (state-бакет, бюджети, IAM): init + plan під адмін-профілем
	$(call TF_AWS,$(AWS_PROFILE_ADMIN),bootstrap) init -input=false
	$(call TF_AWS,$(AWS_PROFILE_ADMIN),bootstrap) plan -input=false -out=bootstrap.tfplan

tf-bootstrap-apply: ## Застосувати збережений план bootstrap
	$(call TF_AWS,$(AWS_PROFILE_ADMIN),bootstrap) apply -input=false bootstrap.tfplan

tf-init: ## Prod: init з remote state (envs/prod/backend.hcl)
	$(call TF_AWS,$(AWS_PROFILE_TF),envs/prod) init -input=false -backend-config=backend.hcl

tf-plan: ## Prod: plan у файл (apply застосує саме його)
	$(call TF_AWS,$(AWS_PROFILE_TF),envs/prod) plan -input=false -out=prod.tfplan

tf-apply: ## Prod: застосувати збережений план
	$(call TF_AWS,$(AWS_PROFILE_TF),envs/prod) apply -input=false prod.tfplan

tf-destroy: ## Prod: згорнути все після демо (FinOps). State і бюджети з bootstrap лишаються
	$(call TF_AWS,$(AWS_PROFILE_TF),envs/prod) destroy -input=false

# ---- Прод-стек (День 16): той самий compose.prod.yaml, що й на EC2 — локальна перевірка перед деплоєм ----
# Потрібні .env.prod (конфігурація) і .env.prod.secrets (мок SSM): scripts/init-env-prod.sh localhost 8443.
# `docker compose`, а не sail: прод-образ самодостатній, Sail тут ні до чого.
PROD_TAG ?= $(shell git rev-parse --short=12 HEAD)
# --profile obs: локальний прод-стек разом з observability (День 19), як і на сервері (deploy.sh).
PROD_COMPOSE_CMD = docker compose -p dwellio-prod -f compose.prod.yaml --env-file .env.prod --env-file .env.prod.secrets --profile obs
PROD_COMPOSE = DWELLIO_TAG=$(PROD_TAG) $(PROD_COMPOSE_CMD)
PROD_URL ?= https://localhost:8443

prod-build: ## Зібрати образи app і web з тегом git SHA (multi-stage Dockerfile)
	$(PROD_COMPOSE) build
	@docker images --format '{{.Repository}}:{{.Tag}}  {{.Size}}' | grep -E -- '-(app|web):$(PROD_TAG)'

secrets-test: ## Перевірка scripts/fetch-secrets.sh на моку SSM (moto), без AWS
	scripts/test-fetch-secrets.sh

prod-up: ## Підняти прод-стек і дочекатися healthcheck-ів (міграції — make prod-migrate)
	@mkdir -p backups/metrics # bind-mount для Alloy: інакше Docker створить каталог від root
	$(PROD_COMPOSE) up -d --wait

prod-migrate: ## Міграції + топологія RabbitMQ (DLQ) + роль експортера (pg_monitor)
	$(PROD_COMPOSE) run --rm app php artisan migrate --force
	$(PROD_COMPOSE) run --rm app php artisan dwellio:rabbitmq-setup
	@EXPORTER_DB_PASSWORD="$$(sed -n "s/^EXPORTER_DB_PASSWORD='\(.*\)'$$/\1/p" .env.prod.secrets)" \
		DWELLIO_TAG=$(PROD_TAG) scripts/pg-exporter-role.sh $(PROD_COMPOSE_CMD)

prod-seed: ## 300 демо-квартир + ембединги в черзі (на Voyage — менше $0.01)
	$(PROD_COMPOSE) run --rm app php artisan db:seed --force
	$(PROD_COMPOSE) run --rm app php artisan listings:reindex

prod-ps: ## Статус контейнерів прод-стеку
	$(PROD_COMPOSE) ps

prod-logs: ## Логи: make prod-logs s=app
	$(PROD_COMPOSE) logs -f --tail=100 $(s)

prod-stats: ## RAM/CPU контейнерів проти лімітів (звірка з ADR-006)
	docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.CPUPerc}}' $$($(PROD_COMPOSE) ps -q)

prod-smoke: ## Smoke-тест: make prod-smoke [PROD_URL=https://<домен>]
	scripts/smoke.sh $(PROD_URL)

prod-push: ## Запушити образи в GHCR (потрібен docker login ghcr.io; День 17 — з CI)
	$(PROD_COMPOSE) push app web

prod-down: ## Зупинити прод-стек (томи з даними лишаються)
	$(PROD_COMPOSE) down

# ---- Бекапи (День 20): той самий scripts/backup.sh, що на сервері під systemd timer; тут — без S3 ----
prod-backup: ## pg_dump локального прод-стеку в backups/ (зі снапшотом і маніфестом), без S3
	COMPOSE_PROJECT=dwellio-prod BACKUP_LOCAL_ONLY=1 scripts/backup.sh

LAST_DUMP = $$(ls -1t backups/dwellio-*.dump | head -1)
restore-drill: ## Restore drill в одноразовій базі: make restore-drill [f=backups/dwellio-….dump] (за замовчуванням — останній)
	scripts/restore-drill.sh $(or $(f),$(LAST_DUMP))

prod-restore: ## Перезаписує базу локального прод-стеку дампом (репетиція аварії): make prod-restore [f=…]
	COMPOSE_PROJECT=dwellio-prod scripts/restore-prod.sh $(or $(f),$(LAST_DUMP))

# Ім'я бакета — з terraform.tfvars (state читати не треба). Інстанс не може читати бакет (лише PutObject),
# deployer dwellio-tf — теж (лише ListBucket): дамп завантажує dwellio-owner — аварійний профіль.
# Ключ: make backup-list → make restore-drill-s3 key=pg_dump/2026/12/04/dwellio-….dump
BACKUP_BUCKET ?= $(shell sed -n 's/^backup_bucket_name *= *"\(.*\)"/\1/p' terraform/envs/prod/terraform.tfvars 2>/dev/null)
NEED_BUCKET = @test -n "$(BACKUP_BUCKET)" || { echo "BACKUP_BUCKET unknown: no terraform/envs/prod/terraform.tfvars (or pass BACKUP_BUCKET=…)" >&2; exit 1; }

backup-list: ## Бекапи в S3 (профіль dwellio-tf: лише перелік): make backup-list
	$(NEED_BUCKET)
	$(AWS_CLI) s3 ls --recursive --profile $(p) s3://$(BACKUP_BUCKET)/pg_dump/

restore-drill-s3: p = $(AWS_PROFILE_ADMIN)
restore-drill-s3: ## Завантажити дамп і маніфест з S3 у backups/s3/ і прогнати drill: make restore-drill-s3 key=…
	$(NEED_BUCKET)
	@test -n "$(key)" || { echo "usage: make restore-drill-s3 key=pg_dump/YYYY/MM/DD/dwellio-….dump" >&2; exit 1; }
	@mkdir -p backups/s3 && chmod 700 backups
	time $(AWS_DOCKER) -v $(CURDIR)/backups/s3:/out $(AWS_IMAGE) s3 cp --profile $(p) s3://$(BACKUP_BUCKET)/$(key) /out/
	$(AWS_DOCKER) -v $(CURDIR)/backups/s3:/out $(AWS_IMAGE) s3 cp --profile $(p) s3://$(BACKUP_BUCKET)/$(key:.dump=.manifest.json) /out/
	scripts/restore-drill.sh backups/s3/$(notdir $(key))

build: ## Зібрати фронтенд (Vite)
	$(SAIL) npm run build

artisan: ## make artisan c="migrate:status"
	$(SAIL) artisan $(c)

composer: ## make composer c="require x/y"
	$(SAIL) composer $(c)

shell: ## bash у контейнері
	$(SAIL) shell

# ---- Observability (День 19): конфіги перевіряються тими самими бінарниками, що працюють на сервері ----
PROMTOOL = docker run --rm -v $(CURDIR)/docker/prometheus:/p:ro -w /p --entrypoint promtool prom/prometheus:v3.16.0
obs-check: ## promtool: конфіги Prometheus, правила алертів і їхні unit-тести; синтаксис Alloy і Caddy
	$(PROMTOOL) check config --syntax-only prometheus.yml prometheus.prod.yml
	$(PROMTOOL) check rules rules/dwellio.yml
	$(PROMTOOL) test rules tests/dwellio_test.yml
	docker run --rm -v $(CURDIR)/docker/alloy:/a:ro grafana/alloy:v1.22.0 fmt /a/config.alloy >/dev/null
	docker run --rm -e APP_DOMAIN=localhost -v $(CURDIR)/docker/caddy/Caddyfile.prod:/etc/caddy/Caddyfile:ro caddy:2-alpine caddy validate --config /etc/caddy/Caddyfile >/dev/null
	@echo "obs-check: OK"
