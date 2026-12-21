# MongoDB sharding, replica sets and Redis cache

Изолированный стенд Задания 4: CSRS `configSrv`, шесть узлов в `rsShard1`/`rsShard2`, `mongos_router`, один disposable Redis и `pymongo_api` — всего 10 сервисов. Приложение подключается к MongoDB только через `mongos_router:27017`. Наружу опубликован только API: `http://localhost:18082`.

## Основной сценарий

Все команды выполняются из каталога `sharding-repl-cache`:

```shell
make up
make init
make check
make check-idempotency
```

`make up` сначала запускает config server и шесть shard-узлов, выполняет идемпотентный `--bootstrap`, затем запускает `mongos_router`, `redis` и API. `make init` сохраняет полные replica set connection strings, hashed sharding `somedb.helloDoc` по `_id` и 1000 детерминированных upsert без дубликатов. Redis в инициализацию MongoDB не входит.

`make check` повторяет все проверки replica sets, полных hosts, общего и пошардового распределения и независимых count через `replicaSet=rsShard1`/`rsShard2`. Дополнительно проверяется реальный Redis cache:

1. выполняется warm-up `GET /`, затем `FLUSHDB` только выделенного disposable Redis;
2. cold `GET /helloDoc/users` может занимать около 1 секунды из-за намеренно сохранённого `time.sleep(1)`;
3. пять последовательных warm-запросов внутри TTL должны иметь исходный `curl time_total < 0.100` секунды каждый, без усреднения, retry и параллельности;
4. тела warm-ответов совпадают с cold, существует ключ `api:cache:*` с TTL от 1 до 60 секунд, а `keyspace_hits` увеличивается.

FastAPI cache использует `expire=60` и prefix `api:cache`. Итоговый вывод содержит counts, replica counts, `cache_enabled: true`, Redis counters и cold/warm timings.

## Управление и сохранность

```shell
make status
make logs
make down
```

`make down` не удаляет volumes. После `make up` MongoDB counts и документы сохраняются, повторное наполнение не требуется. Redis не имеет persistent volume и после перезапуска начинает с пустого cache: первый запрос снова cold, последующие warm.

Cache invalidation после `POST /helloDoc/users` не реализована: закешированный список может оставаться прежним до истечения TTL 60 секунд.

Для удаления контейнеров, сети и только volumes этого compose-проекта:

```shell
make clean CONFIRM=sharding-repl-cache
```

Без точного подтверждения очистка отклоняется до вызова Docker Compose. После `clean` ресурсы проекта удалены; запуск снова начинается с `make up` и `make init`.

Makefile доступен из корня репозитория:

```shell
make -f sharding-repl-cache/Makefile status
```

## Пояснение через raw commands

```shell
docker compose exec shard1-1 mongosh --port 27018 --eval 'rs.status()'
docker compose exec shard2-1 mongosh --port 27018 --eval 'rs.status()'
docker compose exec mongos_router mongosh --eval 'sh.status()'
docker compose exec redis redis-cli ping
docker compose exec redis redis-cli --scan --pattern 'api:cache:*'
curl http://localhost:18082/helloDoc/count
```
