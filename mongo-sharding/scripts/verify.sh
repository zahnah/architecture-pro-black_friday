#!/usr/bin/env bash
set -euo pipefail

API_URL="${API_URL:-http://localhost:18080}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

for service in configSrv shard1 shard2 mongos_router pymongo_api; do
  docker compose ps --status running --services | grep -Fx "$service" >/dev/null || {
    echo "Service is not running: $service" >&2
    docker compose ps
    exit 1
  }
done

curl --fail --silent --show-error --retry 10 --retry-connrefused --retry-delay 2 \
  "$API_URL/" >"$TMP_DIR/root.json"
curl --fail --silent --show-error \
  "$API_URL/helloDoc/count" >"$TMP_DIR/count.json"

docker compose exec -T mongos_router mongosh --port 27017 --quiet --eval \
  "print(JSON.stringify({count: db.getSiblingDB('somedb').helloDoc.countDocuments({}), distribution: db.getSiblingDB('somedb').helloDoc.aggregate([{\$collStats: {count: {}}}]).toArray().map((row) => ({shard: row.shard, count: row.count}))}))" \
  >"$TMP_DIR/mongosh.json"

python3 - "$TMP_DIR/root.json" "$TMP_DIR/count.json" "$TMP_DIR/mongosh.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as file:
    root = json.load(file)
with open(sys.argv[2], encoding="utf-8") as file:
    count_response = json.load(file)
with open(sys.argv[3], encoding="utf-8") as file:
    independent = json.load(file)

assert root["status"] == "OK", root
assert root["mongo_topology_type"] == "Sharded", root
assert root["mongo_is_mongos"] is True, root
assert root["cache_enabled"] is False, root
assert root["mongo_db"] == "somedb", root
assert {"shard1", "shard2"}.issubset(root["shards"]), root["shards"]

collection = root["collections"]["helloDoc"]
total = collection["documents_count"]
assert total >= 1000, total
assert count_response["items_count"] == total, count_response
assert count_response["items_count"] >= 1000, count_response

expected_shards = {"shard1", "shard2"}
by_shard = collection["documents_count_by_shard"]
assert expected_shards.issubset(by_shard), by_shard
assert all(by_shard[shard] > 0 for shard in expected_shards), by_shard
assert sum(by_shard.values()) == total, by_shard

assert independent["count"] == total, independent
independent_by_shard = {row["shard"]: row["count"] for row in independent["distribution"]}
assert expected_shards.issubset(independent_by_shard), independent_by_shard
assert all(independent_by_shard[shard] > 0 for shard in expected_shards), independent_by_shard
assert sum(independent_by_shard.values()) == independent["count"], independent_by_shard
assert independent_by_shard == by_shard, (independent_by_shard, by_shard)

print(json.dumps({
    "status": "OK",
    "mongo_topology_type": root["mongo_topology_type"],
    "items_count": total,
    "documents_count_by_shard": by_shard,
    "cache_enabled": root["cache_enabled"],
}, ensure_ascii=False, indent=2))
PY
