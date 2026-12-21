# pymongo-api

## Как запустить

Запускаем mongodb и приложение

```shell
docker compose up -d
```

Заполняем mongodb данными

```shell
./scripts/mongo-init.sh
```

## Как проверить

### Если вы запускаете проект на локальной машине

Откройте в браузере http://localhost:8080

### Если вы запускаете проект на предоставленной виртуальной машине

Узнать белый ip виртуальной машины

```shell
curl --silent http://ifconfig.me
```

Откройте в браузере http://<ip виртуальной машины>:8080

## Доступные эндпоинты

Список доступных эндпоинтов, swagger http://<ip виртуальной машины>:8080/docs

## Схемы задания 1

### Шардирование

![Шардирование MongoDB](schemas/diagrams/out/task1/01-sharding.svg)

Исходник: [01-sharding.puml](schemas/diagrams/src/task1/01-sharding.puml)

### Шардирование и репликация

![Шардирование и репликация MongoDB](schemas/diagrams/out/task1/02-sharding-replication.svg)

Исходник: [02-sharding-replication.puml](schemas/diagrams/src/task1/02-sharding-replication.puml)

### Шардирование, репликация и кеширование

![Шардирование, репликация и кеширование](schemas/diagrams/out/task1/03-sharding-replication-cache.svg)

Исходник: [03-sharding-replication-cache.puml](schemas/diagrams/src/task1/03-sharding-replication-cache.puml)

### Service Discovery и API Gateway

![Service Discovery и API Gateway](schemas/diagrams/out/task1/04-service-discovery-gateway.svg)

Исходник: [04-service-discovery-gateway.puml](schemas/diagrams/src/task1/04-service-discovery-gateway.puml)

### CDN

![CDN](schemas/diagrams/out/task1/05-cdn.svg)

Исходник: [05-cdn.puml](schemas/diagrams/src/task1/05-cdn.puml)

## Задание 7 — схемы и шардирование коллекций

Подготовлен архитектурный документ по коллекциям `products`, `orders` и `carts`: поля и типы, анализ кандидатов shard key, выбранные стратегии, targeted/scatter-gather операции, индексы, преимущества и риски, а также иллюстративные MongoDB-команды. Для `carts` дополнительно описан COW+CAS протокол слияния корзин.

Документ: [task7-sharding.md](./task7-sharding.md).

## Задание 8 — горячие шарды

Подготовлен документ о различении data imbalance и request/load hotspot, метриках и устойчивом detection, decision tree для диагностики, ограничениях balancer/migrations и согласованном сценарии разбора Electronics с cache-aside. Команды MongoDB приведены только как иллюстрации.

Документ: [task8-hot-shards.md](./task8-hot-shards.md).

## Задание 9 — консистентность чтений

Подготовлен документ с per-operation матрицей primary/secondaryPreferred для `products`, `orders` и `carts`, бизнес-допусками lag, eligibility/fallback policy, ограничениями `maxStalenessSeconds` и рисками консистентности. Примеры команд приведены только как иллюстрации.

Документ: [task9-read-consistency.md](./task9-read-consistency.md).

## Задание 10 — данные для Cassandra

Подготовлен документ с обоснованием выбора `user_sessions` и append-only `order_history`, query-first моделью, ключами и иллюстративным CQL, политиками consistency level и механизмами Hinted Handoff, Read Repair и Anti-Entropy Repair. Текущие orders/status, stock и carts не переносятся.

Документ: [task10-cassandra.md](./task10-cassandra.md).
