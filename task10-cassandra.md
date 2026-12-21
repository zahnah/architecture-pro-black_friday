# Задание 10. Данные для Cassandra

Документ рассматривает **условную** предметную модель Cassandra для целевой нагрузки **50 000 req/s** как архитектурную гипотезу, а не benchmark. В фактической модели Заданий 7–9 были только `products`, `orders` и `carts`; отдельных коллекций `user_sessions` и `order_history` в текущем MongoDB/стенде нет.

В постановке Задания 10.1 «история заказов» и «пользовательские сессии» прямо приведены как примеры данных. Поэтому ниже они используются как допустимые гипотетические сущности: **если бы** бизнес хранил пользовательские сессии и append-only историю заказов, каким принципам моделирования следовало бы приложение и почему. Документ не утверждает их существование, не описывает фактическую миграцию, не добавляет runtime и не меняет принятые MongoDB-модели. CQL только иллюстративный и не выполнялся.

## 10.1. Выбор сущностей и критерии целостности

Критерии выбора: ожидаемый масштаб маленьких read/write, геораспределённый доступ, ключевой шаблон запросов, допустимость eventual consistency и стоимость нарушения целостности. Cassandra не объявляется доказанно быстрее MongoDB без нагрузочных испытаний на сопоставимой топологии и данных.

### Потенциальные преимущества для исходной проблемы

- **Leaderless replicas:** отказ одного узла не обязан останавливать запись, если нужное число replicas доступно для выбранного CL. Это потенциал availability, а не абсолютная гарантия при любой комбинации отказов.
- **Hash partition key и token ring:** высококардинальные `session_id` и правильно выбранные history buckets распределяются по partitions; topology change перераспределяет соответствующие token ranges, а не обязательно весь dataset. Streaming, IO и repair всё равно стоят ресурсов.
- **Горизонтальное масштабирование заранее определённых операций:** single-partition reads/writes и append-only history соответствуют модели Cassandra без универсального координатора транзакций. Hotspot всё же возможен при неравномерном доступе или плохом bucket.
- **Multi-DC potential и local policies:** replicas в нескольких DC допускают local CL и геораспределённую доступность, но не дают автоматической global immediate consistency.
- **Соответствие жизненному циклу:** TTL удобен для условных sessions, а новые события с `timeuuid` — для append-only history.

Cassandra не реляционная и не аналитическая СУБД. CQL не предоставляет JOIN, relational constraints или универсальный multi-partition ACID; эти преимущества не универсальны и не заменяют benchmark/проектирование целостности.

| Сущность | Рассматривать в условной Cassandra-модели? | Обоснование scale/geo/write-read/integrity |
|---|---|---|
| `user_sessions` | **Да** | Частые малые чтения и обновления по `session_id`; UUID даёт высокую кардинальность; TTL соответствует жизненному циклу; geo-доступ и eventual consistency допустимы для session metadata |
| `order_history` | **Да, как append-only projection** | Много добавлений; основной доступ — история пользователя по времени; buckets ограничивают partition; текущий заказ/status остаются в MongoDB как system of record |
| Текущий `order` и его `status` | **Нет** | Строгая актуальность и business transitions важнее преимуществ append/store; условно рассматривается только историческая projection |
| `products.stock` | **Нет** | Списание остатков и риск oversell требуют дисциплины обновлений; LWW не заменяет атомарное списание и проверку доступности |
| `carts` | **Нет** | Версии, seal, COW+CAS и lineage нельзя заменить обычным LWW без потери принятой семантики |

### MongoDB Range-Based Sharding и Cassandra tokens

| Аспект | MongoDB Range-Based Sharding | Cassandra |
|---|---|---|
| Единица распределения | Chunks с диапазонами shard key | Hash partitions и token ranges в token ring |
| Перераспределение | Balancer/moveChunk переносит выбранные ranges/chunks | Partitioner назначает token ranges узлам; topology change затрагивает соответствующие ranges |
| Изменение topology | Может требовать migrations для баланса | Перемещаются только соответствующие token ranges, но streaming, IO и repair потребляют ресурсы |
| Горячая нагрузка | Hot key/range может концентрировать запросы | Hot partition остаётся горячей независимо от равномерного token ring |
| Вывод для 50 000 req/s | Проблему могут усиливать ranges и migrations | Нет автоматического превосходства: query design, partition size, CL и capacity должны быть проверены benchmark |

Cassandra уменьшает необходимость глобального перераспределения всех данных при изменении topology, но не делает его бесплатным и не устраняет hot partitions.

## 10.2. Query-first модель и ключи

Если бы эти данные хранились, модель начиналась бы с разрешённых запросов. **Query-first и denormalization** означают проектирование partition layout под конкретный доступ, а не нормализацию relational-сущности и последующий JOIN. Ключи выбираются по access patterns: `session_id` для одиночной сессии, `(user_id, time_bucket)` для известного среза истории. Partition size ограничивается single-session layout и buckets, а freshness/availability явно связываются с CL и recovery.

Для условной history projection отдельно требуются доставка, повторы и reconciliation с MongoDB system of record; denormalized projection не является атомарной копией текущего заказа. Каждая таблица ниже обслуживает конкретный partition access; произвольные сканы и запросы «все сущности пользователя» не добавляются без отдельной модели.

| Таблица | Запрос | Partition key | Clustering |
|---|---|---|---|
| `user_sessions` | Получить/создать/обновить одну сессию по `session_id` | `session_id` | Нет |
| `order_history` | Получить события пользователя в известном bucket и диапазоне времени | `(user_id, time_bucket)` | `occurred_at DESC, event_id DESC` |

### `user_sessions`

Поля: `session_id uuid`, `user_id uuid` (`null` для guest), `created_at timestamp`, `last_seen_at timestamp`, `attributes map<text,text>`.

Одна сессия — одна небольшая partition. UUID распределяет partitions по tokens, но одна особенно активная сессия всё равно может быть hot partition. Запрос всех sessions пользователя намеренно не моделируется.

```sql
CREATE TABLE shop.user_sessions (
  session_id uuid PRIMARY KEY,
  user_id uuid,
  created_at timestamp,
  last_seen_at timestamp,
  attributes map<text,text>
);

SELECT session_id, user_id, created_at, last_seen_at, attributes
FROM shop.user_sessions
WHERE session_id = ?;

INSERT INTO shop.user_sessions (
  session_id, user_id, created_at, last_seen_at, attributes
) VALUES (?, ?, ?, ?, ?)
USING TTL ?;

UPDATE shop.user_sessions
USING TTL ?
SET last_seen_at = ?
WHERE session_id = ?;
```

TTL задаётся через `USING TTL`; `created_at` и `last_seen_at` — timestamp-поля, а не механизм TTL сами по себе. Обновление session metadata использует LWW по timestamp: более поздняя запись может перезаписать предыдущую, поэтому схема не подходит для строгих state transitions.

### `order_history`

Поля: `user_id uuid`, `time_bucket text`, `occurred_at timestamp`, `event_id timeuuid`, `order_id uuid`, `event_type text`, `status_at_event text`, `details text`.

Полный partition key `(user_id, time_bucket)` ограничивает поиск пользователем и bucket. Кластеризация по `occurred_at` и уникальному `event_id` поддерживает обратный временной порядок. Bucket должен выбираться по ожидаемому объёму: слишком крупный bucket создаёт большую/hot partition, слишком мелкие buckets увеличивают число запросов. Читатель обязан знать схему buckets и формировать нужные partition queries.

```sql
CREATE TABLE shop.order_history (
  user_id uuid,
  time_bucket text,
  occurred_at timestamp,
  event_id timeuuid,
  order_id uuid,
  event_type text,
  status_at_event text,
  details text,
  PRIMARY KEY ((user_id, time_bucket), occurred_at, event_id)
) WITH CLUSTERING ORDER BY (occurred_at DESC, event_id DESC);

INSERT INTO shop.order_history (
  user_id, time_bucket, occurred_at, event_id,
  order_id, event_type, status_at_event, details
) VALUES (?, ?, ?, ?, ?, ?, ?, ?);

SELECT occurred_at, event_id, order_id, event_type, status_at_event, details
FROM shop.order_history
WHERE user_id = ?
  AND time_bucket = ?
  AND occurred_at >= ?
  AND occurred_at < ?
ORDER BY occurred_at DESC, event_id DESC
LIMIT ?;
```

**Append-only discipline:** Cassandra `INSERT` физически является upsert. Приложение всегда создаёт новый `event_id`, не выполняет UPDATE и не переиспользует идентификатор события. Это снижает LWW-конфликты по сравнению с изменяемыми sessions, но не превращает INSERT в отдельный append-only storage primitive.

Если бы использовался dual write текущего MongoDB order и условной Cassandra history, он **не был бы атомарным**. Доставка projection, повторы и reconciliation требуют отдельного проектирования; здесь не вводится реализация или новая коллекция. Текущий order/status остаётся в MongoDB.

### Hot partitions и topology

- Высокая кардинальность `session_id` распределяет sessions, но не спасает от одной чрезмерно активной session partition.
- `order_history` buckets ограничивают размер, но активный пользователь/bucket остаётся источником горячей partition.
- Token ring распределяет данные, а не гарантирует равный request rate.
- Topology changes вызывают streaming соответствующих token ranges, IO и repair; эти работы нужно учитывать вместе с latency.

## 10.3. Consistency level, geo и восстановление

### Начальная политика CL

Для обеих выбранных таблиц начальная гипотеза — **`LOCAL_QUORUM` для read и write**, при условии, что RF, число DC и фактическая topology ещё не заданы и должны быть проверены перед применением.

| CL | Компромисс |
|---|---|
| `ONE` | Ниже coordination/latency, но выше риск stale read и зависимости доступности от конкретных replicas |
| `QUORUM` | Более широкое согласование replicas; в multi-DC/wider topology может увеличить latency |
| `LOCAL_QUORUM` | Кворум внутри локального DC; не обещает global immediate consistency между DC |

`LOCAL_QUORUM` не устраняет LWW overwrite в sessions. History менее подвержена конфликтам благодаря новым `event_id`, но доступность и видимость projection всё равно зависят от CL и задержки между DC.

### Hinted Handoff, Read Repair и Anti-Entropy Repair

| Механизм | `user_sessions` | `order_history` | Latency/consistency и ограничения |
|---|---|---|---|
| **Hinted Handoff** | Помогает при временной недоступности replica для частых session writes | Помогает доставить временно пропущенные append events | Не доказательство durability/delivery; hint expiry/loss требует repair; не заменяет выбранный CL |
| **Read Repair** | Наиболее полезен для активно читаемых sessions и обнаруженного digest mismatch | Может согласовать replicas при чтении истории | Blocking read repair добавляет latency; cold keys не восстанавливаются этим путём; не происходит как полное согласование на каждом SELECT |
| **Anti-Entropy Repair** | Периодический background repair, включая редко читаемые sessions | Особенно важен для старых/cold history partitions и пропущенных append events | Ресурсоёмкий scheduling/streaming/IO; не per-read механизм и не заменяет CL |

Иллюстративные команды без выдуманного расписания, RF или topology:

```bash
# Пример ручного запуска после отдельной оценки окна и capacity:
# nodetool repair shop user_sessions
# nodetool repair shop order_history
```

Repair не выполняется на каждый запрос и не отменяет необходимость корректных CL, контроля hint expiry и проектирования reconciliation для dual write.

## Риски итогового выбора

- **Sessions:** hot single-session partition, LWW overwrite и eventual visibility между DC.
- **History:** hot user/bucket, компромисс между размером buckets и числом запросов, неатомарный dual write и задержка projection.
- **Topology/CL:** streaming и repair расходуют IO; локальный кворум не является глобальной immediate consistency.
- **Эксплуатация:** hints и read repair не восстанавливают все cold/потерянные данные; нужен anti-entropy repair.
- **Производительность:** преимущество при 50 000 req/s остаётся гипотезой до benchmark с реальными partitions, payload, RF/CL и topology.

Итог: **если бы** бизнес хранил такие сессии и историю, Cassandra рассматривалась бы только для условных `user_sessions` и append-only `order_history`; stock, carts и текущий order/status сохраняют свои более строгие модели вне Cassandra. Это примеры моделирования, а не заявление о существующих данных или выполненной миграции.

**P.S.** Просадка latency при экстренном масштабировании в пик в описанном сценарии прежде всего демонстрирует недостаточную эксплуатационную готовность и capacity planning, а не доказывает непригодность архитектуры MongoDB или необходимость смены СУБД. Поскольку рост трафика был ожидаемым, следовало заранее прогнозировать нагрузку, проводить нагрузочное тестирование и выполнить pre-scale инфраструктуры/шардов с подтверждённым запасом ёмкости до пика, проверяя фактические SLO/latency. Тогда перемещение данных не пришлось бы выполнять аварийно в пиковый период.

Cassandra также требует предварительного capacity planning, pre-scaling и проверки нагрузки и не устраняет эту подготовку автоматически. Этот эксплуатационный вывод не отменяет условный ответ 10.1–10.3 и не является отказом от предложенных Cassandra-моделей.
