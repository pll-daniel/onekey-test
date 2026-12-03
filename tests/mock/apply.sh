#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ADMIN_URL="${ADMIN_URL:-http://127.0.0.1:9180/apisix/admin}"
ADMIN_KEY="${ADMIN_KEY:-onekey-admin-key-change-me}"

cd "${ROOT}"

# The mock must run in the same compose project as the gateway so `mock`
# resolves on the gateway's Docker network without extra --alias wiring.
# Default to the project name used by the main compose file; override with
# COMPOSE_PROJECT_NAME if the stack was started under a different name.
PROJECT_NAME="${COMPOSE_PROJECT_NAME:-onekey-test}"
docker compose -p "${PROJECT_NAME}" -f tests/mock/docker-compose.mock.yml up -d --force-recreate

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

python3 - "${workdir}" <<'PY'
import glob
import json
import os
import sys

out_dir = sys.argv[1]
for path in glob.glob("apisix/init/upstreams/*.json"):
    upstream = json.load(open(path))
    upstream["scheme"] = "http"
    upstream["nodes"] = {"mock:8080": 1}
    upstream["upstream_host"] = "mock"
    upstream["checks"]["active"]["type"] = "http"
    upstream["checks"]["active"]["host"] = "mock"
    upstream["checks"]["active"]["http_path"] = "/"
    with open(os.path.join(out_dir, os.path.basename(path)), "w") as f:
        json.dump(upstream, f)
PY

for file in "${workdir}"/*.json; do
    id="$(basename "${file}" .json)"
    printf 'PUT upstreams/%s -> ' "${id}"
    curl -sS -o /dev/null -w '%{http_code}\n' \
        -X PUT "${ADMIN_URL}/upstreams/${id}" \
        -H "X-API-KEY: ${ADMIN_KEY}" \
        -H 'Content-Type: application/json' \
        --data-binary @"${file}"
done

echo "providers now point at the mock upstream"
