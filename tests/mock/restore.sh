#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT}"

# Re-applying the checked-in upstreams (and the untouched routes) puts the
# gateway back on the real providers.
docker compose up -d --force-recreate apisix-init
docker compose logs --no-color apisix-init | tail -n 20
