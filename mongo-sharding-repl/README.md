# MongoDB sharding with replica sets

Изолированный стенд Задания 3: CSRS `configSrv`, два шарда `rsShard1` и `rsShard2` по три узла, `mongos_router` и `pymongo_api`. Всего девять сервисов. Приложение подключается только к `mongos_router:27017`; наружу опубликован только API на `http://localhost:18081`.

## Основной сценарий

Все команды выполняются из каталога `mongo-sharding-repl`:

```shell
make up
make init
make check
make check-idempotency
```

`make up` сначала запускает config server и шесть shard-узлов, затем выполняет `--bootstrap`: инициализирует CSRS и оба replica set только при отсутствии конфигурации, ожидая ровно один PRIMARY и три configured/healthy члена в каждом шарде. PRIMARY не обязан находиться на первом узле. После этого запускаются `mongos_router` и API.

`make init` добавляет полные replica set connection strings в кластер, включает sharding `somedb.helloDoc` по `{_id: "hashed"}` и записывает 1000 детерминированных документов через идемпотентный `bulkWrite`. Повторный запуск не выполняет `rs.initiate`/`reconfig` и не создаёт дубликаты.

`make check` опрашивает все девять сервисов и каждый shard-узел через `rs.status()`, проверяет JSON API, общее и пошардовое распределение и независимо считает документы через `replicaSet=rsShard1` и `replicaSet=rsShard2`, выбирая текущий primary. Ожидаемый результат:

```json
{
  "status": "OK",
  "mongo_topology_type": "Sharded",
  "items_count": 1000,
  "documents_count_by_shard": {
    "rsShard1": 521,
    "rsShard2": 479
  },
  "replica_count_total": 6,
  "replica_sets": {
    "rsShard1": {
      "replica_count": 3,
      "members": ["shard1-1:27018", "shard1-2:27018", "shard1-3:27018"]
    },
    "rsShard2": {
      "replica_count": 3,
      "members": ["shard2-1:27018", "shard2-2:27018", "shard2-3:27018"]
    }
  },
  "cache_enabled": false
}
```

Распределение документов зависит от hashed sharding. Оба шарда должны быть непустыми, а сумма равна `items_count`. `replica_count` — число **configured data-bearing members** из `listShards`, а не число healthy/secondary узлов. `configSrv` в `replica_count_total` не входит. `GET /helloDoc/count` возвращает общий `items_count`.

## Управление и сохранность

```shell
make status
make logs
make down
```

`make down` останавливает стенд без удаления volumes. После повторного `make up` данные сохраняются.

Для удаления контейнеров и только volumes этого compose-проекта:

```shell
make clean CONFIRM=mongo-sharding-repl
```

Без точного подтверждения очистка отклоняется до вызова Docker Compose. После успешного `clean` контейнеры, сеть и volumes проекта удалены; для нового запуска снова выполните основной сценарий с `make up` и `make init`.

Makefile можно вызывать из корня репозитория:

```shell
make -f mongo-sharding-repl/Makefile status
```

## Пояснение через raw mongosh

```shell
docker compose exec shard1-1 mongosh --port 27018 --eval 'rs.status()'
docker compose exec shard2-1 mongosh --port 27018 --eval 'rs.status()'
docker compose exec mongos_router mongosh --eval 'sh.status()'
docker compose exec mongos_router mongosh --eval \
  'db.getSiblingDB("somedb").helloDoc.countDocuments({})'
```
