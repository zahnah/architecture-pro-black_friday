# Задание 8. Выявление и устранение горячих шардов

Документ описывает диагностику и управляемое устранение перегрузки для модели Задания 7. Все пороги ниже — настраиваемые начальные гипотезы, а не результат измерений конкретного стенда. Команды приведены только как иллюстрации и не выполнялись.

## 1. Что считать горячим шардом

**Hot shard** — шард, который устойчиво получает disproportionate нагрузку относительно доступной ёмкости peers: запросы, работу storage/CPU/IO или их сочетание, из-за чего растут latency и очереди. Само по себе большее число документов или chunks ещё не доказывает перегрузку.

| Состояние | Признак | Типовой ответ |
|---|---|---|
| **Data imbalance** | Неравномерные data size, chunk count/ranges, jumbo chunks; нагрузка может оставаться близкой | Проверить balancer и пригодность диапазонов к split/migration |
| **Request/load hotspot** | Данные распределены равномерно, но QPS, CPU/IO, latency или lock/storage work выше на одном шарде | Искать access pattern, hot key/document, план запроса, contention и различия capacity; перемещение данных не всегда помогает |

В принятой модели `products` использует `{_id: "hashed"}`. Категория **Electronics** не является диапазоном shard key: популярность категории не задаёт один chunk и не позволяет выбрать диапазон для миграции. Cache-aside для данных/ответов категории означает, что cache hit вообще не обращается к MongoDB, а cache miss остаётся scatter/gather с локальными индексами и merge на `mongos`.

Поэтому утверждение «70% HTTP-запросов относятся к Electronics» не эквивалентно «70% MongoDB-запросов идёт на один шард». Нужно отдельно измерить cache hit/miss, фактические обращения к `products`, распределение по `mongos`/шардам и остальные операции, включая обновления `stock`.

## 2. Метрики и источники

Счётчики сравниваются как **rates за одинаковые окна**, а не как накопленные значения с разных моментов запуска. Условное базовое окно — 5 минут; его длительность и сезонные baseline настраиваются.

| Метрика/сигнал | Источник | Назначение |
|---|---|---|
| `opcounters`: query/insert/update/delete/getmore и command rates | `serverStatus` на каждом mongod и отдельно на mongos | Сравнить фактическую работу shards и входящий контур, а не считать накопленные counters напрямую |
| `opLatencies`, application/storage latency, p95–p99 | `serverStatus`, логи и APM | Связать долю операций с пользовательским эффектом и хвостовой latency |
| Активные/ожидающие операции, число connections, длительные операции | `currentOp`, `serverStatus.connections` | Найти очереди, накопление запросов и конкуренцию за ресурсы |
| `keysExamined`, `docsExamined`, `nreturned`, `millis`, `planSummary` | Slow query log и осторожно включённый profiler | Отличить плохой план/большой scan от дисбаланса данных |
| CPU, memory, disk latency/utilization, IOPS, network throughput/retransmits | Host/container/node telemetry | Нормализовать нагрузку по capacity и обнаружить infrastructure bottleneck |
| WiredTiger cache usage, dirty bytes, evictions, checkpoints | `serverStatus.wiredTiger` | Выявить memory/dirty cache pressure и IO-источник latency |
| Chunk count/ranges, data size, jumbo flag, distribution по shards | `sh.status()` через mongos и `balancerCollectionStatus` | Отличить data imbalance и определить реальные bounds |
| Migration success/failure, duration, IO и ошибки | `serverStatus.shardingStatistics`, `config.changelog`, логи shard/config nodes | Понять, не вызвана ли текущая деградация самой миграцией |
| Configured balancer state и активная balancer work | `sh.getBalancerState()`, `sh.isBalancerRunning()`, `config.settings` | Различить «balancer включён» и «работа/миграция выполняется сейчас» |
| Scatter/gather fan-out, число shards в ответе и merge latency | Диагностика `mongos`, логи и трассировка запросов | Оценить стоимость cache miss категории и отделить её от работы одного shard |
| Доля Electronics, category QPS, namespace QPS, cache hit/miss | Метрики приложения/cache и access logs | Связать бизнес-популярность с реальным MongoDB traffic |
| Конфликт обновлений `stock`, retries и write latency | Приложение, slow log, `currentOp` | Обнаружить contention на популярных товарных документах |

## 3. Обнаружение устойчивой аномалии

1. Собрать одинаковые оконные rates для всех shards, нормализуя QPS/CPU/IO по фактической capacity узлов. Нельзя сравнивать raw counters разных по мощности или времени работы узлов.
2. Совместно оценить:
   - долю MongoDB QPS шарда против peer median;
   - нормализованные CPU/IO/WiredTiger pressure;
   - p95/p99 latency и очередь операций.
3. Проверить, что аномалия сохраняется несколько окон подряд и не совпадает с уже идущей миграцией, backup или иным maintenance событием.
4. Для выхода из состояния использовать hysteresis: несколько нормальных окон и cooldown, чтобы не запускать чередующиеся действия.
5. Не запускать новую миграцию поверх активной миграции и не реагировать автоматически на единичный spike.

**Начальные configurable hypotheses:** QPS share `70%`, отклонение от peer median `2x`, подтверждение `3` окнами по 5 минут и cooldown `30` минут. Это примеры для первичной настройки; реальные значения должны быть откалиброваны по baseline и error budget, они не являются измеренными фактами.

## 4. Decision tree

### A. Данные и chunks распределены неравномерно

- Проверить balancer state, ошибки последних migrations и `balancerCollectionStatus`.
- Если диапазоны пригодны — настроить штатные split/migration через balancer и окно активности.
- Split имеет смысл только при подходящих ranged bounds и достаточной кардинальности; `moveChunk` вручную — исключение после проверки metadata и destination capacity.
- Для текущего hashed `_id` нельзя выбирать «диапазон Electronics»: такого диапазона нет.

### B. Данные равны, но горячий request/load

Проверить по очереди:

- один или несколько hot documents/keys;
- слишком мало полезных chunks или неравномерные ranges;
- другую коллекцию, создающую нагрузку на том же shard;
- contention обновлений `stock`;
- плохой query plan и чрезмерные `keysExamined/docsExamined`;
- отличия hardware/IO/network;
- merge/fan-out или очередь на `mongos`, ошибочно принятые за shard problem.

Ответ зависит от причины: индекс/план, изменение access pattern, устранение contention или capacity issue. Произвольная миграция равномерных данных не исправляет hot request path.

### C. Горячий одиночный key/document

Перемещение chunk часто лишь переносит hotspot на другой shard. Для read-heavy ключа рассматриваются access pattern и кеширование reads; для write-heavy — перераспределение writes, модель документа и, после тяжёлой оценки, resharding. Один hot key невозможно масштабировать бесследно простым `moveChunk`.

### D. Категорийный ranged domain

Только в **будущей гипотетической схеме**, не в текущем `{_id: hashed}`, можно исследовать ranged key с категорией и суффиксом, допускающим splits. Потребуются осторожные split bounds, balancer и, при обоснованной необходимости, zoning с учётом риска переноса популярной категории целиком. Это не рекомендация менять принятый shard key и не команда для текущей модели.

## 5. Автоматическое перераспределение

Штатный balancer использует распределение chunks/data и migration thresholds, а не QPS, CPU или popularity категории. Он не «понимает», какой shard горячий по запросам. Сама миграция потребляет disk/network IO и может увеличить latency, поэтому включать её как реакцию на CPU/QPS нельзя.

С MongoDB 6.0.3 прежний automatic chunk splitting больше не выполняется; `enableAutoSplit`/`disableAutoSplit` являются no-op и не предлагаются как решение. Современный balancer может делить chunks при подготовке migrations по распределению данных, но не по QPS/CPU hotspot.

Опциональный внешний controller — только концепт, без реализации:

1. Получить sustained metrics и подтвердить аномалию несколькими окнами.
2. Классифицировать data imbalance vs request hotspot и проверить активные migrations.
3. Сначала использовать штатные balancer settings, если проблема относится к распределению данных.
4. Запретить arbitrary moves только по QPS/CPU; если ranges не связаны с нагрузкой — no move и escalation к key/access pattern.
5. Для исключительного move применить allowlist коллекций, cooldown, concurrency limit, проверку destination capacity и maintenance window.
6. Остановить/не начинать действие при росте latency или IO pressure.
7. После действия повторить измерения shards, latency и migrations, затем соблюдать cooldown.

## 6. Сценарий Electronics от сигнала до результата

1. Приложение сообщает рост Electronics HTTP traffic. Сначала проверить category QPS и cache hit/miss: cache hits не создают MongoDB operations.
2. На cache miss проверить scatter/gather и merge на `mongos`; нельзя приписать весь HTTP traffic одному shard.
3. Сопоставить namespace QPS, shard rates, p95/p99, CPU/IO/WiredTiger и slow plans.
4. Проверить `sh.status()`, chunks/data size/jumbo, balancer и текущие migrations.
5. Классифицировать root cause:
   - data imbalance — balancer/migration controls;
   - равномерные данные и read hotspot — усилить/проверить cache-aside и доступ;
   - stock write contention — менять запись/модель, а не произвольно двигать chunks;
   - плохой план или capacity — исправлять соответствующий слой.
6. После действия повторно измерить cache hit/miss, MongoDB QPS share, latency и IO, убедиться в отсутствии новых migration errors и выдержать cooldown.
7. Resharding рассматривается только как отдельная тяжёлая оценка при неразрешимом write/data распределении; это не автоматический ответ и не изменение принятого Задания 7.

## 7. Иллюстративные команды

Все обращения к `sh.*` и примеры диагностики кластера предполагают подключение к **mongos**, если отдельно не указано. Команды не нужно копировать в production без проверки версии MongoDB и реальной metadata.

### Состояние shards и balancer

```javascript
sh.status()
sh.balancerCollectionStatus("shop.products")

// Настройка: разрешён ли balancer конфигурацией.
sh.getBalancerState()

// Наблюдение: выполняется ли balancer work сейчас; не синоним configured state.
sh.isBalancerRunning()

db.getSiblingDB("config").settings.find({_id: {$in: ["balancer", "chunksize"]}})
```

`startBalancer`/`stopBalancer` — альтернативные способы управления, а не последовательность, которую нужно выполнять подряд:

```javascript
// Вариант shell helper:
// sh.startBalancer()  // или sh.stopBalancer()

// Альтернативный administrative command, выбрать один нужный вариант:
// db.adminCommand({balancerStart: 1})
// db.adminCommand({balancerStop: 1})

// Иллюстрация maintenance window; часовой пояс и пересечение суток проверить отдельно.
db.getSiblingDB("config").settings.updateOne(
  {_id: "balancer"},
  {$set: {activeWindow: {start: "23:00", stop: "06:00"}}},
  {upsert: true}
)
```

### Диагностические поля

```javascript
// Выполнять на соответствующем mongod; выбрать поля, а не полагаться только на totals.
db.serverStatus({
  opcounters: 1,
  opLatencies: 1,
  connections: 1,
  wiredTiger: 1,
  shardingStatistics: 1
})
db.currentOp({"secs_running": {$gte: 1}})
```

### Условный пример только для будущей ranged модели

Эти команды **не применимы** к текущему `{_id: hashed}`; значения должны быть реальными, а splits заранее обоснованы:

```javascript
// Только hypothetical ranged {category_id, _id}; не выполнять для текущей модели.
// sh.splitFind("shop.products", {category_id: "Electronics", _id: ObjectId("<real-id>")})
// sh.splitAt("shop.products", {category_id: "Electronics", _id: ObjectId("<real-split-id>")})

// find выбирает документ, чтобы определить chunk; destination проверить по capacity.
// sh.moveChunk(
//   "shop.products",
//   {category_id: "Electronics", _id: ObjectId("<real-id>")},
//   "<destinationShard>"
// )
```

Для hashed `_id` ручной administrative move требует **точных hashed bounds из актуальной `sh.status()`/metadata**, а не категории и не выдуманных чисел:

```text
НЕИСПОЛНЯЕМЫЙ ШАБЛОН:
db.adminCommand({
  moveChunk: "shop.products",
  bounds: [
    {_id: <REAL_LOWER_HASHED_BOUND_FROM_METADATA>},
    {_id: <REAL_UPPER_HASHED_BOUND_FROM_METADATA>}
  ],
  to: "<REAL_DESTINATION_SHARD>"
})
```

Нельзя переносить find/bounds из ranged-примера в hashed-команду или запускать шаблон буквально. Перед исключительным move необходимо проверить владельца chunk, реальные bounds, отсутствие активной migration и ёмкость destination; после — повторить `sh.status()` и latency/IO-проверки.
