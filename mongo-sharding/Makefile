PROJECT_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
COMPOSE ?= docker compose
API_URL ?= http://localhost:18080

.PHONY: up init check check-idempotency status logs down clean

up:
	cd "$(PROJECT_DIR)" && $(COMPOSE) up -d --build configSrv shard1 shard2
	cd "$(PROJECT_DIR)" && ./scripts/mongo-init.sh --bootstrap
	cd "$(PROJECT_DIR)" && $(COMPOSE) up -d --build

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
	@test "$(notdir $(PROJECT_DIR))" = "mongo-sharding" || { echo "Refusing to clean unexpected project directory: $(PROJECT_DIR)" >&2; exit 1; }
	@test "$(CONFIRM)" = "mongo-sharding" || { echo "Refusing to remove volumes without CONFIRM=mongo-sharding" >&2; exit 1; }
	cd "$(PROJECT_DIR)" && $(COMPOSE) down -v --remove-orphans
