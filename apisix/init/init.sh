#!/usr/bin/env sh
set -eu

ADMIN_URL="${ADMIN_URL:-http://apisix:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-onekey-admin-key-change-me}"

echo "waiting for APISIX Admin API at ${ADMIN_URL} ..."
tries=0
until curl -sf -H "X-API-KEY: ${ADMIN_KEY}" "${ADMIN_URL}/routes" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "${tries}" -ge 60 ]; then
        echo "APISIX Admin API did not become ready in time" >&2
        exit 1
    fi
    sleep 2
done

put_dir() {
    kind="$1"
    for file in /init/"${kind}"/*.json; do
        echo "PUT ${kind}/$(basename "${file}")"
        code=$(curl -sS -o /tmp/apisix-init-response -w '%{http_code}' \
            -X PUT "${ADMIN_URL}/${kind}/$(basename "${file}" .json)" \
            -H "X-API-KEY: ${ADMIN_KEY}" \
            -H "Content-Type: application/json" \
            -d @"${file}")
        if [ "${code}" != "200" ] && [ "${code}" != "201" ]; then
            echo "failed to PUT ${file}: HTTP ${code}" >&2
            cat /tmp/apisix-init-response >&2 || true
            exit 1
        fi
    done
}

# Dependencies first: routes reference services, services reference upstreams.
put_dir upstreams
put_dir services
put_dir routes

echo "gateway configuration loaded"
