#!/usr/bin/env bash
set -euo pipefail

retry() {
  local description="$1"
  shift
  local attempt
  for attempt in $(seq 1 30); do
    if "$@"; then
      return 0
    fi
    if [[ "$attempt" -eq 30 ]]; then
      echo "FAILED: ${description} after ${attempt} attempts" >&2
      return 1
    fi
    echo "Waiting for ${description} (${attempt}/30)..."
    sleep 2
  done
}

retry "config server ping" \
  docker compose exec -T configSrv mongosh --port 27019 --quiet --eval "db.adminCommand('ping').ok"

if ! docker compose exec -T configSrv mongosh --port 27019 --quiet --eval \
  "try { if (rs.status().ok) quit(0); } catch (e) {} quit(1)" >/dev/null 2>&1; then
  docker compose exec -T configSrv mongosh --port 27019 --quiet --eval \
    "rs.initiate({_id: 'config_server', configsvr: true, members: [{_id: 0, host: 'configSrv:27019'}]})"
fi

retry "config server primary" \
  docker compose exec -T configSrv mongosh --port 27019 --quiet --eval \
  "if (!db.hello().isWritablePrimary) quit(1)"

for shard_spec in shard1:27018:shard1 shard2:27018:shard2; do
  IFS=: read -r service port replica_set <<<"$shard_spec"
  if ! docker compose exec -T "$service" mongosh --port "$port" --quiet --eval \
    "try { if (rs.status().ok) quit(0); } catch (e) {} quit(1)" >/dev/null 2>&1; then
    docker compose exec -T "$service" mongosh --port "$port" --quiet --eval \
      "rs.initiate({_id: '${replica_set}', members: [{_id: 0, host: '${service}:${port}'}]})" >/dev/null
  fi
  retry "${service} primary" \
    docker compose exec -T "$service" mongosh --port "$port" --quiet --eval \
    "if (!db.hello().isWritablePrimary) quit(1)"
done

if [[ "${1:-}" == "--bootstrap" ]]; then
  exit 0
fi

retry "mongos ping" \
  docker compose exec -T mongos_router mongosh --port 27017 --quiet --eval \
  "if (!db.adminCommand('ping').ok) quit(1)"

docker compose exec -T mongos_router mongosh --port 27017 --quiet --file /dev/stdin <<'MONGOSH'
const admin = db.getSiblingDB('admin');
const existingShards = admin.runCommand({listShards: 1}).shards || [];
for (const shard of [
  {name: 'shard1', host: 'shard1:27018'},
  {name: 'shard2', host: 'shard2:27018'}
]) {
  if (!existingShards.some((existing) => existing.host.split('/').pop() === shard.host)) {
    const result = admin.runCommand({addShard: `${shard.name}/${shard.host}`});
    if (!result.ok) {
      throw new Error(`Cannot add ${shard.host}: ${JSON.stringify(result)}`);
    }
  }
}

sh.enableSharding('somedb');
if (!db.getSiblingDB('config').collections.findOne({_id: 'somedb.helloDoc'})) {
  sh.shardCollection('somedb.helloDoc', {_id: 'hashed'});
}

const operations = [];
for (let i = 0; i < 1000; i++) {
  operations.push({
    updateOne: {
      filter: {_id: i},
      update: {$setOnInsert: {_id: i, age: i, name: `ly${i}`}},
      upsert: true
    }
  });
}
db.getSiblingDB('somedb').helloDoc.bulkWrite(operations, {ordered: false});

const finalShards = admin.runCommand({listShards: 1}).shards || [];
for (const shardHost of ['shard1:27018', 'shard2:27018']) {
  if (!finalShards.some((shard) => shard.host.split('/').pop() === shardHost)) {
    throw new Error(`Missing required shard ${shardHost}`);
  }
}
const count = db.getSiblingDB('somedb').helloDoc.countDocuments({});
const distribution = db.getSiblingDB('somedb').helloDoc.aggregate([
  {$collStats: {count: {}}}
]).toArray().map((row) => ({shard: row.shard, count: row.count}));
print(JSON.stringify({shards: finalShards, count, documents_count_by_shard: distribution}, null, 2));
if (count < 1000) {
  throw new Error(`Expected at least 1000 documents, got ${count}`);
}
MONGOSH
