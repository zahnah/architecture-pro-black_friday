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
for service in shard1-1 shard1-2 shard1-3 shard2-1 shard2-2 shard2-3; do
  retry "${service} ping" \
    docker compose exec -T "$service" mongosh --port 27018 --quiet --eval "db.adminCommand('ping').ok"
done

if ! docker compose exec -T configSrv mongosh --port 27019 --quiet --eval \
  "try { if (rs.status().ok) quit(0); } catch (e) {} quit(1)" >/dev/null 2>&1; then
  docker compose exec -T configSrv mongosh --port 27019 --quiet --eval \
    "rs.initiate({_id: 'config_server', configsvr: true, members: [{_id: 0, host: 'configSrv:27019'}]})" >/dev/null
fi
retry "config server primary" \
  docker compose exec -T configSrv mongosh --port 27019 --quiet --eval \
  "if (!db.hello().isWritablePrimary) quit(1)"

for replica_set in rsShard1 rsShard2; do
  if [[ "$replica_set" == "rsShard1" ]]; then
    first=shard1-1
    services=(shard1-1 shard1-2 shard1-3)
  else
    first=shard2-1
    services=(shard2-1 shard2-2 shard2-3)
  fi

  if ! docker compose exec -T "$first" mongosh --port 27018 --quiet --eval \
    "try { if (rs.status().ok) quit(0); } catch (e) {} quit(1)" >/dev/null 2>&1; then
    docker compose exec -T "$first" mongosh --port 27018 --quiet --eval \
      "rs.initiate({_id: '${replica_set}', members: [{_id: 0, host: '${services[0]}:27018'}, {_id: 1, host: '${services[1]}:27018'}, {_id: 2, host: '${services[2]}:27018'}]})" >/dev/null
  fi

  expected_hosts="${services[0]}:27018,${services[1]}:27018,${services[2]}:27018"
  retry "${replica_set} one primary and three configured healthy members" \
    docker compose exec -T "$first" mongosh --port 27018 --quiet --eval \
    "const status = rs.status(); const expected = '${expected_hosts}'.split(',').sort(); const hosts = status.members.map((member) => member.name).sort(); if (status.members.length !== 3 || JSON.stringify(hosts) !== JSON.stringify(expected) || status.members.filter((member) => member.stateStr === 'PRIMARY').length !== 1 || status.members.filter((member) => member.health === 1).length !== 3) quit(1)" >/dev/null 2>&1
done

if [[ "${1:-}" == "--bootstrap" ]]; then
  exit 0
fi

retry "mongos ping" \
  docker compose exec -T mongos_router mongosh --port 27017 --quiet --eval \
  "if (!db.adminCommand('ping').ok) quit(1)"

docker compose exec -T mongos_router mongosh --port 27017 --quiet --file /dev/stdin <<'MONGOSH'
const admin = db.getSiblingDB('admin');
const expectedShards = [
  {name: 'rsShard1', host: 'rsShard1/shard1-1:27018,shard1-2:27018,shard1-3:27018'},
  {name: 'rsShard2', host: 'rsShard2/shard2-1:27018,shard2-2:27018,shard2-3:27018'}
];
for (const expected of expectedShards) {
  const existing = (admin.runCommand({listShards: 1}).shards || []).find((shard) => shard._id === expected.name);
  if (existing) {
    if (existing.host !== expected.host) {
      throw new Error(`Shard ${expected.name} has unexpected hosts: ${existing.host}`);
    }
  } else {
    const result = admin.runCommand({addShard: expected.host});
    if (!result.ok) {
      throw new Error(`Cannot add ${expected.name}: ${JSON.stringify(result)}`);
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
for (const expected of expectedShards) {
  const actual = finalShards.find((shard) => shard._id === expected.name);
  if (!actual || actual.host !== expected.host) {
    throw new Error(`Missing or invalid shard ${expected.name}`);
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
