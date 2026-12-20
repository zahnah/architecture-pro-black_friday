# Задание 9. Настройка чтения с реплик и консистентность

Документ определяет бизнес-политику чтений для `products`, `orders` и `carts`. Допуски lag — проектные бизнес-допущения, а не результаты измерений и не гарантия MongoDB. Команды только иллюстративные и не выполнялись.

## 1. Семантика read preference в sharded cluster

Клиент задаёт read preference на операцию к **mongos**. Для targeted или scatter/gather запроса mongos применяет выбор к каждому затронутому data-bearing replica set (`rsShard1`, `rsShard2`): primary операция направляется в primary соответствующего RS, а secondaryAllowed режим может выбрать eligible secondary в каждом RS. Mongos не заменяет этот выбор единой глобальной репликой.

- `primary` — чтение primary; secondary fallback отсутствует.
- `secondaryPreferred` — сначала eligible secondary, но при его недоступности/непригодности допускается fallback на primary. Поэтому режим не обещает, что каждый ответ физически получен с secondary.
- `secondary` — строго secondary без primary fallback; при отсутствии eligible secondary операция может завершиться ошибкой. Это не выбранный режим для матрицы.
- `primaryPreferred` и `nearest` не используются для strict primary-чтений: они могут выбрать secondary.

Read preference не следует задавать только как неизменный глобальный connection default. Реальные drivers поддерживают per-operation настройку; ею и нужно различать строки матрицы в рамках одного приложения.

### Качественный профиль частоты обновлений

| Коллекция/данные | Профиль изменений | Связь с выбором чтения |
|---|---|---|
| `products.stock` и `price` | Часто меняются в процессе покупок; повышенный replication lag повышает вероятность stale решения, CAS/write conflict и oversell | Перед покупкой требуется `primary`, даже если каталог допускает secondary |
| Каталог `products` с ценами | Содержит более чувствительные и потенциально чаще устаревающие данные, чем статическое описание | `secondaryPreferred` сохранён с более строгим бизнес-допуском 30 секунд |
| Статическое описание `products` | Меняется относительно редко по сравнению с покупками и остатками | `secondaryPreferred` с допуском 60 секунд |
| `orders.status` | За lifecycle заказа проходит несколько переходов; для пользователя важна актуальность текущего состояния | Текущий статус и read-your-writes читаются с `primary` |
| `carts` | Интенсивно мутируют при действиях пользователя, writer CAS и COW/seal transitions | Все перечисленные cart-чтения используют `primary` для актуальных items/version/seal |

Это качественная модель, а не предположение о конкретной числовой частоте изменений.

## 2. Полная матрица операций

`Lag = 0` у primary означает **не допускать secondary staleness**, а не нулевую задержку выполнения и не глобальную linearizable consistency.

| Коллекция | Операция | Read preference per operation | Допустимый secondary lag | Обоснование и fallback |
|---|---|---|---|---|
| `products` | Каталог: поиск по категории и диапазону цен | `secondaryPreferred` | **30 секунд** | Допустима краткая задержка каталога; eligible secondary, иначе primary fallback. Cache TTL добавляет собственную staleness |
| `products` | Текущие `price` и `stock` перед покупкой | `primary` | **0 — secondary не используется** | Устаревшие цена/остаток создают риск неверной продажи и oversell |
| `products` | Только статическое описание: `name`, `category`, `color`, `size`, без `price/stock` | `secondaryPreferred` | **60 секунд** | Небольшая задержка описания приемлема; fallback primary сохраняет доступность |
| `products` | Единая карточка: описание вместе с актуальными `price` и `stock` | `primary` | **0 — secondary не используется** | Нельзя смешивать актуальные коммерческие данные с устаревшим описанием ради secondaryAllowed |
| `orders` | Обычный просмотр истории заказов пользователя | `secondaryPreferred` | **30 секунд** | Недавно созданный заказ может временно отсутствовать; это явно принятый UX-риск, fallback primary разрешён |
| `orders` | Текущий статус конкретного заказа | `primary` | **0 — secondary не используется** | Устаревший статус вводит пользователя в заблуждение |
| `orders` | Немедленная проверка после create/update, read-your-writes | `primary` | **0 — secondary не используется** | Secondary может ещё не содержать только что подтверждённое изменение |
| `carts` | Получение текущей guest cart | `primary` | **0 — secondary не используется** | Нужны актуальные `items`, `version` и lifecycle/seal state |
| `carts` | Получение текущей user cart | `primary` | **0 — secondary не используется** | Нужны актуальные `items`, `version`, mapping lineage и seal state |
| `carts` | Чтение перед add/replace/delete item | `primary` | **0 — secondary не используется** | Snapshot для writer CAS должен быть актуальным; stale version/items ведут к конфликтам и lost updates |
| `carts` | Чтение source/main при COW+CAS merge | `primary` | **0 — secondary не используется** | Нужны согласованные актуальные items/version/seal и lineage; stale snapshot нельзя публиковать |
| `carts` | Чтение перед переводом status в `ordered` | `primary` | **0 — secondary не используется** | Решение должно использовать актуальные items/version/seal, иначе возможен заказ неактуального состава |

Переход **«оформил заказ → сразу Мои заказы»** относится к read-your-writes: первичное чтение только что созданного или изменённого заказа выполняется с `primary`. `secondaryPreferred` для history применяется только к последующему фоновому/повторному просмотру, где временное отсутствие нового заказа в пределах принятых 30 секунд осознанно допущено.

## 3. Lag и fallback policy

1. Для каждого data-bearing RS отдельно наблюдаются heartbeat и **фактический lag каждого secondary-кандидата**, которого может выбрать mongos. Усреднённого lag по RS недостаточно: один свежий узел не доказывает свежесть остальных, а один RS не доказывает свежесть другого.
2. Допуски 30/60 секунд — бизнес-политики, применяемые к **каждому eligible secondary-кандидату каждого затронутого RS**. Если хотя бы один возможный кандидат превышает допуск или его свежесть неизвестна, безопасная прикладная политика переводит эту операцию на `primary`, чтобы mongos не выбрал другой stale secondary. Нельзя продолжать secondary read только потому, что режим называется `secondaryPreferred`.
3. Для primary-строк fallback на secondary запрещён, даже при росте нагрузки. Нужно учитывать обратный риск: частые fallback увеличивают нагрузку на primary и могут потребовать регулирования трафика.
4. Приложение фиксирует выбранный узел/RS, lag/eligibility и fallback для диагностики; бизнес-метрика HTTP staleness не заменяет telemetry каждого RS.
5. Cache-aside категорий добавляет cache age к возможному replication lag. Итоговая свежесть ответа ограничена обоими механизмами, поэтому допуск secondary не является end-to-end SLA.

Практически custom per-candidate допуск не обеспечивается driver автоматически вызовом `secondaryPreferred`: приложение должно заранее оценить candidate set по свежей telemetry и при сомнении выставить per-operation `primary`. Если актуальный candidate set проверить невозможно, выбирается консервативный primary fallback; не предполагается, что driver сам отфильтрует узлы по бизнес-порогам 30/60 секунд.

### Почему `maxStalenessSeconds` не реализует эту матрицу

- Его нельзя указать с `primary`.
- Минимальное допустимое значение — 90 секунд, дополнительно действуют ограничения, связанные с heartbeat и оценкой staleness. Поэтому нельзя корректно выразить политики 30 и 60 секунд этой настройкой.
- Оценка по heartbeat/oplog приблизительна и не является per-query доказательством фактического lag.
- `maxStalenessSeconds` не заменяет readConcern/writeConcern и не даёт бизнес-гарантию свежести ответа.

## 4. Бизнес-риски по коллекциям

| Коллекция | Риск secondary/fallback |
|---|---|
| `products` | Stale price/stock приводят к неверной цене и oversell; catalog fallback увеличивает primary load; cache плюс replication lag увеличивает end-to-end staleness |
| `orders` | Stale status вводит в заблуждение; stale history скрывает недавний заказ; primary fallback для history повышает нагрузку, но сохраняет доступность |
| `carts` | Stale items/version/seal вызывают CAS conflicts, повторные попытки, lost updates или неверный ordered status; для этих операций риск неприемлем, поэтому secondary не используется |

## 5. Primary и более строгие гарантии

`primary` не равен автоматически linearizable read: обычный primary read может не иметь требуемой majority durability/visibility и зависит от read/write concern и протокола операции. Если конкретной операции нужны более строгие гарантии, отдельно проектируются `readConcern`/`writeConcern`, например `majority`, и их стоимость. Нет необходимости применять максимальный уровень ко всем чтениям без разбора.

## 6. Иллюстративные per-operation примеры

```javascript
// Текущий статус заказа: strict primary.
db.getSiblingDB("shop").orders.find(
  {_id: order_id, user_id: user_id}
).readPref("primary")

// Cache miss каталога: eligible secondary, допустим primary fallback.
db.getSiblingDB("shop").products.find(
  {category_id: category_id, price: {$gte: min_price, $lte: max_price}}
).readPref("secondaryPreferred")

// Обычная история заказов: eligible secondary, fallback primary допустим.
db.getSiblingDB("shop").orders.find(
  {user_id: user_id}
).sort({created_at: -1}).readPref("secondaryPreferred")

// Только синтаксис не выбранного строгого режима без primary fallback:
// db.getSiblingDB("shop").orders.find({user_id: user_id}).readPref("secondary")
```

Числовые допуски 30/60 не передаются этими вызовами: их обеспечивает описанная прикладная eligibility/fallback policy, а не `secondaryPreferred` сам по себе.
