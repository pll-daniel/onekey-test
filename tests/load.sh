#!/usr/bin/env bash
#
# Throughput test against the mock upstream.
#
# The production rate limits (60/min per client id) would turn most requests
# into 429s, so this script temporarily raises the limits for zerion-read,
# runs ApacheBench, then puts the original limit rules back.
#
# Restoration runs from an EXIT trap, so a failing, interrupted or otherwise
# aborted load test does not leave the gateway with raised limits. The
# untouched service definition is also written to reports/ for manual
# recovery if the script is killed with SIGKILL (EXIT traps cannot run then).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-onekey-admin-key-change-me}"
BASE_URL="${BASE_URL:-http://127.0.0.1:9080}"
SERVICE="${SERVICE:-zerion-read}"
REQUESTS="${REQUESTS:-5000}"
CONCURRENCY="${CONCURRENCY:-50}"
OUT="${OUT:-reports/load-test.txt}"
BACKUP="${BACKUP:-reports/${SERVICE}.service-backup.json}"

mkdir -p reports
tmp_service="$(mktemp)"
tmp_service_envelope="${tmp_service}.envelope"
tmp_service_original="${tmp_service}.original"
tmp_service_current="${tmp_service}.current"
tmp_service_merged="${tmp_service}.merged"

restored=0

restore_limits() {
    # Called on the success path and from the EXIT trap. Must never abort the
    # shell: disable errexit locally and check every HTTP status explicitly.
    set +e
    if [[ "${restored}" == "1" ]]; then
        return 0
    fi
    if [[ ! -s "${tmp_service_original}" ]]; then
        echo "skip restoring limits: no original service definition captured" >&2
        return 0
    fi

    local code
    code=$(curl -sS -o "${tmp_service_current}" -w '%{http_code}' \
        -H "X-API-KEY: ${ADMIN_KEY}" \
        "${ADMIN_URL}/services/${SERVICE}")

    # Merge the original limit plugins into the *current* service definition,
    # so changes made to upstreams / other plugins during the test survive.
    if [[ "${code}" == "200" ]] && python3 - "${tmp_service_original}" "${tmp_service_current}" "${tmp_service_merged}" <<'PY'
import json
import sys

original = json.load(open(sys.argv[1]))  # already unwrapped by the snapshot step
current = json.load(open(sys.argv[2]))["value"]
for readonly in ("create_time", "update_time"):
    current.pop(readonly, None)
original_plugins = original.get("plugins", {})
current_plugins = current.setdefault("plugins", {})
for name in ("limit-count", "limit-conn"):
    if name in original_plugins:
        current_plugins[name] = original_plugins[name]
json.dump(current, open(sys.argv[3], "w"))
PY
    then
        code=$(curl -sS -o /dev/null -w '%{http_code}' \
            -X PUT "${ADMIN_URL}/services/${SERVICE}" \
            -H "X-API-KEY: ${ADMIN_KEY}" \
            -H 'Content-Type: application/json' \
            --data-binary @"${tmp_service_merged}")
    else
        # Service unreadable (deleted, admin API down): fall back to the
        # snapshot captured before the limits were raised.
        code=$(curl -sS -o /dev/null -w '%{http_code}' \
            -X PUT "${ADMIN_URL}/services/${SERVICE}" \
            -H "X-API-KEY: ${ADMIN_KEY}" \
            -H 'Content-Type: application/json' \
            --data-binary @"${tmp_service_original}")
    fi

    if [[ "${code}" =~ ^2 ]]; then
        restored=1
        rm -f "${BACKUP}"
        echo "restored limits: HTTP ${code}"
    else
        echo "WARN: restoring limits failed (HTTP ${code:-000}); ${SERVICE} may still have raised limits" >&2
        echo "WARN: manual recovery:" >&2
        echo "  curl -sS -X PUT '${ADMIN_URL}/services/${SERVICE}' -H 'X-API-KEY: ${ADMIN_KEY}' -H 'Content-Type: application/json' --data-binary @'${BACKUP}'" >&2
    fi
    return 0
}

cleanup() {
    restore_limits
    rm -f "${tmp_service}" "${tmp_service_envelope}" "${tmp_service_original}" \
        "${tmp_service_current}" "${tmp_service_merged}"
}
trap cleanup EXIT

curl -sS -H "X-API-KEY: ${ADMIN_KEY}" \
    "${ADMIN_URL}/services/${SERVICE}" > "${tmp_service_envelope}"

# Persist the untouched definition before touching anything, so the EXIT trap
# can roll back even if the script dies right after raising the limits.
python3 - "${tmp_service_envelope}" "${tmp_service_original}" "${BACKUP}" <<'PY'
import json
import sys

envelope = json.load(open(sys.argv[1]))
service = envelope["value"]
for readonly in ("create_time", "update_time"):
    service.pop(readonly, None)
payload = json.dumps(service)
for path in sys.argv[2:]:
    with open(path, "w") as out:
        out.write(payload)
PY

# Raise the limits: limit-count counts and limit-conn conn/burst.
python3 - "${tmp_service_original}" "${tmp_service}" <<'PY'
import json
import sys

service = json.load(open(sys.argv[1]))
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

raise_code=$(curl -sS -o /dev/null -w '%{http_code}' \
    -X PUT "${ADMIN_URL}/services/${SERVICE}" \
    -H "X-API-KEY: ${ADMIN_KEY}" \
    -H 'Content-Type: application/json' \
    --data-binary @"${tmp_service}")
if [[ ! "${raise_code}" =~ ^2 ]]; then
    echo "failed to raise limits: HTTP ${raise_code}" >&2
    exit 1
fi
echo "raised limits: HTTP ${raise_code}"

if ! {
    echo "OneKey gateway load test"
    echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "target: ${BASE_URL}/zerion/v1/wallets (mock upstream, kept-alive)"
    echo "requests: ${REQUESTS}, concurrency: ${CONCURRENCY}, logging: enabled, rate limit: raised"
    echo

    ab -k -n "${REQUESTS}" -c "${CONCURRENCY}" \
        -H 'x-onekey-client-id: load-test' \
        "${BASE_URL}/zerion/v1/wallets"
} | tee "${OUT}"; then
    echo "load test failed; see ${OUT}" >&2
    exit 1
fi

restore_limits
echo "report written to ${OUT}"
