#!/usr/bin/env bash
#
# Throughput test against the mock upstream.
#
# The production rate limits (60/min per client id) would turn most requests
# into 429s, so this script temporarily raises the limits for zerion-read,
# runs ApacheBench, then puts the original service definition back.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-onekey-admin-key-change-me}"
BASE_URL="${BASE_URL:-http://127.0.0.1:9080}"
REQUESTS="${REQUESTS:-5000}"
CONCURRENCY="${CONCURRENCY:-50}"
OUT="${OUT:-reports/load-test.txt}"

mkdir -p reports
tmp_service="$(mktemp)"
trap 'rm -f "${tmp_service}"' EXIT

curl -sS -H "X-API-KEY: ${ADMIN_KEY}" \
    "${ADMIN_URL}/services/zerion-read" > "${tmp_service}.envelope"

python3 - "${tmp_service}.envelope" "${tmp_service}" <<'PY'
import json
import sys

envelope = json.load(open(sys.argv[1]))
service = envelope["value"]
for readonly in ("create_time", "update_time"):
    service.pop(readonly, None)
plugins = service.get("plugins", {})

if "limit-count" in plugins:
    for rule in plugins["limit-count"].get("rules", []):
        rule["count"] = 10000000

if "limit-conn" in plugins:
    for rule in plugins["limit-conn"].get("rules", []):
        rule["conn"] = 10000000
        rule["burst"] = 10000000

json.dump(service, open(sys.argv[2], "w"))
PY

curl -sS -o /dev/null -w 'raised limits: HTTP %{http_code}\n' \
    -X PUT "${ADMIN_URL}/services/zerion-read" \
    -H "X-API-KEY: ${ADMIN_KEY}" \
    -H 'Content-Type: application/json' \
    --data-binary @"${tmp_service}"

{
    echo "OneKey gateway load test"
    echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "target: ${BASE_URL}/zerion/v1/wallets (mock upstream, kept-alive)"
    echo "requests: ${REQUESTS}, concurrency: ${CONCURRENCY}, logging: enabled, rate limit: raised"
    echo

    ab -k -n "${REQUESTS}" -c "${CONCURRENCY}" \
        -H 'x-onekey-client-id: load-test' \
        "${BASE_URL}/zerion/v1/wallets"
} | tee "${OUT}"

# Restore the rate-limited service definition, keeping the current upstreams.
python3 - "${tmp_service}.envelope" "${tmp_service}.original" <<'PY'
import json
import sys

envelope = json.load(open(sys.argv[1]))
service = envelope["value"]
for readonly in ("create_time", "update_time"):
    service.pop(readonly, None)
json.dump(service, open(sys.argv[2], "w"))
PY

curl -sS -o /dev/null -w 'restored limits: HTTP %{http_code}\n' \
    -X PUT "${ADMIN_URL}/services/zerion-read" \
    -H "X-API-KEY: ${ADMIN_KEY}" \
    -H 'Content-Type: application/json' \
    --data-binary @"${tmp_service}.original"

echo "report written to ${OUT}"
