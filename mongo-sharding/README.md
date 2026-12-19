# MongoDB sharding

Изолированный стенд Задания 2: один CSRS `configSrv`, два одноузловых shard replica set без secondary-узлов, `mongos_router` и `pymongo_api`. Приложение подключается только к `mongos_router:27017`; наружу опубликован только API на `http://localhost:18080`.

## Основной сценарий

Все команды выполняются из каталога `mongo-sharding`:

```shell
make up
make init
make check
make check-idempotency
```

`make up` запускает базовые узлы и при необходимости инициализирует CSRS и одноузловые replica sets шардов до старта `mongos`. `make init` добавляет отсутствующие шарды, включает sharding для `somedb.helloDoc` по `{_id: "hashed"}` и записывает 1000 детерминированных документов через идемпотентный `bulkWrite`. Повторный запуск не создаёт дубликаты.

`make check` проверяет сервисы, JSON API и независимо сверяет общее и пошардовое количество документов через `mongosh`. Ожидаемый результат содержит:

```json
{
  "status": "OK",
  "mongo_topology_type": "Sharded",
  "items_count": 1000,
  "documents_count_by_shard": {
    "shard1": 494,
    "shard2": 506
  },
  "cache_enabled": false
}
```

Конкретное распределение зависит от hashed sharding, но оба шарда должны быть непустыми, а сумма пошардовых значений равна общему `items_count`. Ответ `GET /` также содержит исходные поля приложения и `collections.helloDoc.documents_count_by_shard`; `GET /helloDoc/count` возвращает `items_count`.

## Управление

```shell
make status
make logs
make down
```

`make down` останавливает стенд без удаления volumes. После повторного `make up` данные сохраняются.

Для удаления контейнеров и только volumes этого compose-проекта:

```shell
make clean CONFIRM=mongo-sharding
```

Без точного `CONFIRM=mongo-sharding` очистка отклоняется до вызова Docker Compose.

Makefile можно вызывать и из корня репозитория:

```shell
make -f mongo-sharding/Makefile status
```

## Пояснение через raw mongosh

Эти команды не нужны для основного сценария, но показывают состояние напрямую через `mongos`:

```shell
docker compose exec mongos_router mongosh --eval 'sh.status()'
docker compose exec mongos_router mongosh --eval \
  'db.getSiblingDB("somedb").helloDoc.countDocuments({})'
```
