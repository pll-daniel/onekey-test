#!/usr/bin/env bash
#
# Functional smoke test against the mock upstream.
#
#   1. cp .env.example .env        # or use the TEST keys below
#   2. docker compose up -d
#   3. tests/mock/apply.sh
#   4. tests/smoke.sh
#
# It deliberately uses only curl + python3 (no jq) so it runs on a bare host.
set -euo pipefail

BASE_URL="${BASE_URL:-http://127.0.0.1:9080}"
METRICS_URL="${METRICS_URL:-http://127.0.0.1:9091/apisix/prometheus/metrics}"
ZERION_API_KEY="${ZERION_API_KEY:-test-zerion}"
COINGECKO_API_KEY="${COINGECKO_API_KEY:-test-cg}"
ALCHEMY_API_KEY="${ALCHEMY_API_KEY:-test-alchemy}"

pass=0
fail=0

ok() {
    pass=$((pass + 1))
    printf '  ok   %s\n' "$1"
}

bad() {
    fail=$((fail + 1))
    printf '  FAIL %s\n' "$1"
}

# http <method> <path> [curl args...]
# Prints "HTTP_CODE\nBODY" and records the response in globals RESP_CODE/RESP_BODY.
http() {
    local method="$1" path="$2"
    shift 2
    local raw
    raw="$(curl -sS -X "${method}" -w '\n%{http_code}' "${BASE_URL}${path}" "$@")"
    RESP_BODY="${raw%$'\n'*}"
    RESP_CODE="${raw##*$'\n'}"
}

json_get() {
    python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1], ""))' "$1" <<<"${RESP_BODY}"
}

check_eq() {
    local label="$1" actual="$2" expected="$3"
    if [ "${actual}" = "${expected}" ]; then
        ok "${label}"
    else
        bad "${label} (expected '${expected}', got '${actual}')"
    fi
}

check_contains() {
    local label="$1" haystack="$2" needle="$3"
    case "${haystack}" in
        *"${needle}"*) ok "${label}" ;;
        *) bad "${label} (missing '${needle}')" ;;
    esac
}

echo "=== credential injection and path rewriting ==="

http GET '/zerion/v1/wallets?limit=1' \
    -H 'x-onekey-client-id: smoke' \
    -H 'x-onekey-request-id: smoke-rid-1' \
    -H 'x-test-header: smoke' \
    -H 'Connection: keep-alive'
check_eq "zerion status" "${RESP_CODE}" "200"
check_eq "zerion method" "$(json_get method)" "GET"
check_eq "zerion path stripping" "$(json_get uri)" "/v1/wallets?limit=1"
expected_basic="Basic $(printf '%s' "${ZERION_API_KEY}:" | base64)"
check_eq "zerion Basic auth" "$(json_get authorization)" "${expected_basic}"
check_eq "client request id is propagated" "$(json_get request_id)" "smoke-rid-1"
check_eq "unknown header is forwarded" "$(json_get x_test_header)" "smoke"
check_eq "Connection header is not forwarded" "$(json_get connection)" ""
check_eq "Proxy-Connection header is not forwarded" "$(json_get proxy_connection)" ""
check_eq "Keep-Alive header is not forwarded" "$(json_get keep_alive)" ""

http GET '/coingecko/ping?x=1' -H 'X-Forwarded-Host: should-not-leak'
check_eq "coingecko status" "${RESP_CODE}" "200"
check_eq "coingecko path prefix" "$(json_get uri)" "/api/v3/ping?x=1"
check_eq "coingecko API key header" "$(json_get x_cg_demo_api_key)" "${COINGECKO_API_KEY}"
check_eq "CoinGecko X-Forwarded-Host is not forwarded" "$(json_get x_forwarded_host)" ""

http GET '/coingecko/ping' -H 'x-cg-pro-api-key: should-not-leak'
check_eq "conflicting CoinGecko header is removed" "$(json_get x_cg_pro_api_key)" ""

http POST '/alchemy/v3/abc?y=2' -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0"}'
check_eq "alchemy status" "${RESP_CODE}" "200"
check_eq "alchemy path with key" "$(json_get uri)" "/v2/${ALCHEMY_API_KEY}/v3/abc?y=2"
check_eq "alchemy method" "$(json_get method)" "POST"

echo "=== method pass-through ==="
for method in GET POST PUT PATCH DELETE OPTIONS; do
    http "${method}" '/zerion/v1/wallets' -H 'x-onekey-client-id: smoke-method'
    check_eq "${method} status" "${RESP_CODE}" "200"
    check_eq "${method} forwarded" "$(json_get method)" "${method}"
done

echo "=== routing and request id ==="
http GET '/unknown/path'
check_eq "unknown prefix is 404" "${RESP_CODE}" "404"
rid_header="$(curl -sS -D - -o /dev/null "${BASE_URL}/zerion/v1/wallets" -H 'x-onekey-client-id: smoke-rid' | tr -d '\r' | awk 'tolower($1)=="x-onekey-request-id:" {print $2}')"
if [ -n "${rid_header}" ]; then ok "x-onekey-request-id response header"; else bad "x-onekey-request-id response header"; fi

# Rate limit runs before the breaker: the breaker is provider-scoped, so once
# it opens every /zerion path returns 503 and would mask the 429 checks below.
# It consumes most of the per-IP budget (120/min), so keep it before the
# breaker test and after all functional checks.
echo "=== distributed rate limit (60/min per client id) ==="
first_429=""
rate_client="smoke-rate-limit-$$-$(date +%s)"
for i in $(seq 1 65); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' "${BASE_URL}/zerion/v1/wallets" -H "x-onekey-client-id: ${rate_client}")"
    if [ "${code}" = "429" ] && [ -z "${first_429}" ]; then
        first_429="${i}"
    fi
done
if [ -n "${first_429}" ]; then
    ok "rate limit rejects after ${first_429} requests"
else
    bad "rate limit did not reject any request"
fi

echo "=== circuit breaker (provider-scoped, 5 failures then open) ==="
# Failures are deliberately spread over different wallet-style URIs: the old
# api-breaker keyed by host+uri and would never accumulate them; onekey-breaker
# keys by provider and must open after 5 failures across any paths.
breaker_client="smoke-breaker-$$-$(date +%s)"
for i in $(seq 1 5); do
    http GET "/zerion/fail/wallet-${i}-$$-$(date +%s%N)" \
        -H "x-onekey-client-id: ${breaker_client}"
    check_eq "failure ${i} reaches upstream" "${RESP_CODE}" "500"
done
# A different URI must now be rejected by the provider-wide breaker without
# reaching the mock.
http GET '/zerion/v1/wallets' -H "x-onekey-client-id: ${breaker_client}"
check_eq "circuit opens across the provider" "${RESP_CODE}" "503"
check_contains "degraded response body" "${RESP_BODY}" "provider_unavailable"
check_contains "degraded response header" "$(curl -sS -D - -o /dev/null "${BASE_URL}/zerion/v1/chains" -H "x-onekey-client-id: ${breaker_client}")" "x-onekey-degraded: true"

echo "=== observability ==="
# Prometheus 导出器默认每 15s 把计数器同步到缓存，等一个完整周期。
sleep 16
metrics="$(curl -sS "${METRICS_URL}")"
check_contains "Prometheus exposes request status" "${metrics}" 'apisix_http_status{'
check_contains "Prometheus exposes latency histogram" "${metrics}" 'apisix_http_latency_bucket{'
check_contains "Prometheus exposes active connections" "${metrics}" 'apisix_nginx_http_current_connections{state="active"}'
check_contains "Prometheus exposes upstream health" "${metrics}" 'apisix_upstream_status{'

echo
echo "passed: ${pass}, failed: ${fail}"
[ "${fail}" -eq 0 ]
