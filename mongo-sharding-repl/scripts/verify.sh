#!/usr/bin/env bash
set -euo pipefail

API_URL="${API_URL:-http://localhost:18081}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

services=(configSrv shard1-1 shard1-2 shard1-3 shard2-1 shard2-2 shard2-3 mongos_router pymongo_api)
for service in "${services[@]}"; do
  docker compose ps --status running --services | grep -Fx "$service" >/dev/null || {
    echo "Service is not running: $service" >&2
    docker compose ps
    exit 1
  }
done

for replica_set in rsShard1 rsShard2; do
  if [[ "$replica_set" == "rsShard1" ]]; then
    members=(shard1-1 shard1-2 shard1-3)
  else
    members=(shard2-1 shard2-2 shard2-3)
  fi
  expected_hosts="${members[0]}:27018,${members[1]}:27018,${members[2]}:27018"
  for service in "${members[@]}"; do
    docker compose exec -T "$service" mongosh --port 27018 --quiet --eval \
      "const status = rs.status(); const expected = '${expected_hosts}'.split(',').sort(); const hosts = status.members.map((member) => member.name).sort(); print(JSON.stringify({set: status.set, members: hosts, primary: status.members.filter((member) => member.stateStr === 'PRIMARY').length, secondary: status.members.filter((member) => member.stateStr === 'SECONDARY').length, healthy: status.members.filter((member) => member.health === 1).length, expected}));" \
      >"$TMP_DIR/${service}.json"
  done
done

curl --fail --silent --show-error --retry 10 --retry-connrefused --retry-delay 2 \
  "$API_URL/" >"$TMP_DIR/root.json"
curl --fail --silent --show-error \
  "$API_URL/helloDoc/count" >"$TMP_DIR/count.json"

docker compose exec -T mongos_router mongosh --port 27017 --quiet --eval \
  "print(JSON.stringify({count: db.getSiblingDB('somedb').helloDoc.countDocuments({}), shards: db.getSiblingDB('admin').runCommand({listShards: 1}).shards, distribution: db.getSiblingDB('somedb').helloDoc.aggregate([{\$collStats: {count: {}}}]).toArray().map((row) => ({shard: row.shard, count: row.count}))}))" \
  >"$TMP_DIR/mongosh.json"

for replica_set in rsShard1 rsShard2; do
  if [[ "$replica_set" == "rsShard1" ]]; then
    service=shard1-1
    hosts='shard1-1:27018,shard1-2:27018,shard1-3:27018'
  else
    service=shard2-1
    hosts='shard2-1:27018,shard2-2:27018,shard2-3:27018'
  fi
  docker compose exec -T "$service" mongosh \
    "mongodb://${hosts}/somedb?replicaSet=${replica_set}" --quiet --eval \
    "print(JSON.stringify({replicaSet: '${replica_set}', primary: db.hello().primary, count: db.helloDoc.countDocuments({})}))" \
    >"$TMP_DIR/direct-${replica_set}.json"
done

python3 - "$TMP_DIR" <<'PY'
import json
import pathlib
import sys

root_dir = pathlib.Path(sys.argv[1])
def load(name):
    return json.loads((root_dir / name).read_text(encoding="utf-8"))

root = load("root.json")
count_response = load("count.json")
independent = load("mongosh.json")

expected_hosts = {
    "rsShard1": ["shard1-1:27018", "shard1-2:27018", "shard1-3:27018"],
    "rsShard2": ["shard2-1:27018", "shard2-2:27018", "shard2-3:27018"],
}
for replica_set, hosts in expected_hosts.items():
    for host in hosts:
        service = host.split(":", 1)[0]
        status = load(f"{service}.json")
        assert status["set"] == replica_set, status
        assert status["members"] == sorted(hosts), status
        assert status["primary"] == 1, status
        assert status["secondary"] == 2, status
        assert status["healthy"] == 3, status

assert root["status"] == "OK", root
assert root["mongo_topology_type"] == "Sharded", root
assert root["mongo_is_mongos"] is True, root
assert root["cache_enabled"] is False, root
assert root["mongo_db"] == "somedb", root
expected_shard_hosts = {name: f"{name}/{','.join(hosts)}" for name, hosts in expected_hosts.items()}
assert root["shards"] == expected_shard_hosts, root["shards"]
assert {shard["_id"]: shard["host"] for shard in independent["shards"]} == expected_shard_hosts

for replica_set, hosts in expected_hosts.items():
    replica = root["replica_sets"][replica_set]
    assert replica["replica_count"] == 3, replica
    assert replica["members"] == hosts, replica
assert root["replica_count_total"] == 6, root["replica_count_total"]
assert set(root["replica_sets"]) == set(expected_hosts)

collection = root["collections"]["helloDoc"]
total = collection["documents_count"]
assert total >= 1000, total
assert count_response["items_count"] == total, count_response
assert count_response["items_count"] >= 1000, count_response

by_shard = collection["documents_count_by_shard"]
assert set(by_shard) == set(expected_hosts), by_shard
assert all(by_shard[shard] > 0 for shard in expected_hosts), by_shard
assert sum(by_shard.values()) == total, by_shard
assert independent["count"] == total, independent
independent_by_shard = {row["shard"]: row["count"] for row in independent["distribution"]}
assert independent_by_shard == by_shard, (independent_by_shard, by_shard)

for replica_set in expected_hosts:
    direct = load(f"direct-{replica_set}.json")
    assert direct["primary"] in expected_hosts[replica_set], direct
    assert direct["count"] == by_shard[replica_set], (direct, by_shard)

print(json.dumps({
    "status": "OK",
    "mongo_topology_type": root["mongo_topology_type"],
    "items_count": total,
    "documents_count_by_shard": by_shard,
    "replica_count_total": root["replica_count_total"],
    "replica_sets": root["replica_sets"],
    "cache_enabled": root["cache_enabled"],
}, ensure_ascii=False, indent=2))
PY
