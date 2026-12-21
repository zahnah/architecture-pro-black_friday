PROJECT_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
COMPOSE ?= docker compose
API_URL ?= http://localhost:18081

.PHONY: up init check check-idempotency status logs down clean

up:
	cd "$(PROJECT_DIR)" && $(COMPOSE) up -d --build configSrv shard1-1 shard1-2 shard1-3 shard2-1 shard2-2 shard2-3
	cd "$(PROJECT_DIR)" && ./scripts/mongo-init.sh --bootstrap
	cd "$(PROJECT_DIR)" && $(COMPOSE) up -d --build mongos_router pymongo_api

init:
	cd "$(PROJECT_DIR)" && ./scripts/mongo-init.sh

check:
	cd "$(PROJECT_DIR)" && API_URL="$(API_URL)" ./scripts/verify.sh

check-idempotency:
	@cd "$(PROJECT_DIR)" && \
	before="$$($(COMPOSE) exec -T mongos_router mongosh --quiet --eval 'db.getSiblingDB("somedb").helloDoc.countDocuments({})')" && \
	./scripts/mongo-init.sh && \
	after="$$($(COMPOSE) exec -T mongos_router mongosh --quiet --eval 'db.getSiblingDB("somedb").helloDoc.countDocuments({})')" && \
	printf 'Count before repeated init: %s; after: %s\n' "$$before" "$$after" && \
	test "$$before" = "$$after" && \
	API_URL="$(API_URL)" ./scripts/verify.sh

status:
	cd "$(PROJECT_DIR)" && $(COMPOSE) ps

logs:
	cd "$(PROJECT_DIR)" && $(COMPOSE) logs

down:
	cd "$(PROJECT_DIR)" && $(COMPOSE) down

clean:
	@test "$(notdir $(PROJECT_DIR))" = "mongo-sharding-repl" || { echo "Refusing to clean unexpected project directory: $(PROJECT_DIR)" >&2; exit 1; }
	@test "$(CONFIRM)" = "mongo-sharding-repl" || { echo "Refusing to remove volumes without CONFIRM=mongo-sharding-repl" >&2; exit 1; }
	cd "$(PROJECT_DIR)" && $(COMPOSE) down -v --remove-orphans
