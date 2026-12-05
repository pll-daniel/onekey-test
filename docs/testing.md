# 测试与压测指南

本文说明当前仓库的测试方式：**功能/稳定性冒烟**（`tests/smoke.sh`）和**吞吐压测**（`tests/load.sh`），以及限流、熔断、降级等稳定性能力如何验证。

两层测试都跑在 mock upstream（`tests/mock/`）上，不依赖真实供应商：mock 会回显收到的路径和 header，`/fail` 固定返回 500，因此结果可重复、不消耗 provider 配额。

> 本文的脚本和命令默认针对**本地 compose**（`http://127.0.0.1:9080`），会改写 upstream 指向 mock，不要对线上测试环境执行 `apply.sh`、`smoke.sh` 或 `load.sh`。线上测试环境（`https://apisix-sg.starbugs.net`）只适合手工发单个只读请求验证，见第 7 节。

## 1. 前置条件

```bash
# 1) 启动网关（如果还没启动）
docker compose up -d --build

# 2) 确认 .env 存在（mock 不校验 Key，test-* 也可以）
cp .env.example .env   # 若还没有 .env

# 3) 把 upstream 指向 mock
tests/mock/apply.sh
```

`tests/mock/apply.sh` 会把 mock 容器加入**主 compose 项目**的网络，并通过 Admin API 把所有 upstream 的 `nodes` 改成 `mock:8080`。项目名默认取 `onekey-test`，如果主栈是用别的名字启动的：

```bash
COMPOSE_PROJECT_NAME=<主栈项目名> tests/mock/apply.sh
```

测试结束后恢复真实 upstream：

```bash
tests/mock/restore.sh
```

> 注意：真实 Zerion / CoinGecko 在当前本机网络下会返回 504，而 `onekey-breaker` 把 504 和慢请求都算作失败。直接用真实 upstream 做稳定性测试会误触发熔断，所以冒烟、压测、限流和熔断测试都应先切到 mock。

## 2. 功能与稳定性冒烟：`tests/smoke.sh`

覆盖 43 项检查：

- 凭据注入与路径改写：Zerion Basic Auth、CoinGecko header、Alchemy URL 路径、公共前缀剥离、query 保留；
- 请求头处理：`Connection` / `Proxy-Connection` / `Keep-Alive` 不转发，CoinGecko 的 `X-Forwarded-Host` 不转发，未知 header 透传，`x-onekey-request-id` 透传与回填；
- 方法透传：GET/POST/PUT/PATCH/DELETE/OPTIONS；
- 路由与 request id：未知前缀 404、响应头存在；
- 熔断：同一 provider 下 5 个不同 URI 各失败一次后，第 6 个请求返回 503；
- 分布式限流：同一 client id 第 61 次请求开始 429；
- 可观测性：Prometheus 暴露状态码、延迟直方图、活跃连接、upstream 健康。

运行：

```bash
tests/smoke.sh
```

最近一次结果：**43 passed, 0 failed**（`reports/smoke-test.txt`）。

> 冒烟脚本故意把限流测试放在最后，因为它会消耗 per-IP 的 120/min 配额。短时间内重复运行可能提前看到 429，等 60 秒窗口过去再跑。

### 2.1 冒烟里的熔断测试

`onekey-breaker` 按 **provider** 记账，所以测试故意让 5 个**不同钱包 URI** 各失败一次，证明失败会跨 URI 聚合：

```text
/zerion/fail/wallet-<i>-<pid>-<时间戳>   # i = 1..5
```

前 5 次 mock 返回 500；第 6 次改打一个完全不同的正常路径 `/zerion/v1/wallets`，应直接 503，说明 provider 级熔断已打开。

手动复现：

```bash
GW=http://127.0.0.1:9080
TAG="manual-$(date +%s)"
for i in $(seq 1 5); do
  curl -s -o /dev/null -w "$i -> %{http_code}\n" "$GW/zerion/fail/wallet-$i-$TAG"
done
curl -s -D /tmp/breaker.h -o /tmp/breaker.json \
  -w "6 -> %{http_code}\n" "$GW/zerion/v1/wallets"
cat /tmp/breaker.json
grep -iE 'retry-after|x-onekey-degraded' /tmp/breaker.h
```

预期：前 5 行 `500`，第 6 行 `503`，body 为 `provider_unavailable`，响应头带 `Retry-After` 和 `x-onekey-degraded: true`。

### 2.2 冒烟里的限流测试

脚本用每次唯一的 `x-onekey-client-id` 连发 65 次 `GET /zerion/v1/wallets`，预期 60 次通过、第 61 次开始 429；报告会记录首次 429 的位置。

手动复现：

```bash
GW=http://127.0.0.1:9080
CID="manual-$(date +%s)"
for i in $(seq 1 65); do
  curl -s -o /dev/null -w '%{http_code}\n' \
    -H "x-onekey-client-id: $CID" "$GW/zerion/v1/wallets"
done | sort | uniq -c
# 预期：60 个 200、5 个 429

curl -s -D - -o /dev/null -H "x-onekey-client-id: $CID" \
  "$GW/zerion/v1/wallets" | grep -i 'x-ratelimit'
```

429 的 body 是：

```json
{"error":{"code":"rate_limited","provider":"zerion"}}
```

响应头包含 `X-RateLimit-Limit`、`X-RateLimit-Remaining`、`X-RateLimit-Reset`（service 里 `show_limit_quota_header: true`）。

## 3. 限流配置与验证

### 3.1 当前阈值

| service | `limit-count` 规则（60s 固定窗口） | `limit-conn` |
| --- | --- | --- |
| zerion-read / zerion-write | 60/min（`$remote_addr + client_id`）；120/min（`$remote_addr`） | 30/IP（burst 10）；节点 100（burst 20） |
| alchemy | 60/min（client_id+IP）；120/min（IP） | 30/IP（burst 10）；节点 100（burst 20） |
| coingecko-read | 80/min（`$server_addr`）；30/min（IP） | 20/IP（burst 10）；节点 100（burst 20） |
| coingecko-write | 15/min（`$server_addr`）；10/min（IP） | 20/IP（burst 10）；节点 100（burst 20） |

要点：

- 计数在 Redis（`policy=redis`），多节点共享，重启 APISIX 不清零；
- `allow_degradation: true`：Redis 不可用时限流放行（可用性优先）；
- CoinGecko 的第一条规则用的是 `$server_addr`，约等于“每个网关节点每分钟总配额”，不是按 client id；
- `limit-conn` 超限同样返回 429，但 body 是 `too_many_connections`，可据此与 `rate_limited` 区分。

### 3.2 Redis 降级验证

```bash
docker compose stop redis
curl -s -o /dev/null -w '%{http_code}\n' \
  -H 'x-onekey-client-id: redis-down' \
  http://127.0.0.1:9080/zerion/v1/wallets
docker compose start redis
```

Redis 停止期间请求应继续放行（不是 429/503），APISIX 错误日志里可以看到限流插件连接 Redis 失败的告警。

### 3.3 连接数限流（可选）

`limit-conn` 的验证需要把 `limit-count` 先调高，否则 429 会被限流先触发。可以临时复用 `tests/load.sh` 的提额逻辑，然后：

```bash
ab -k -n 1000 -c 50 -H 'x-onekey-client-id: conn-test' \
  http://127.0.0.1:9080/zerion/v1/wallets
```

当并发连接超过 `conn + burst`（Zerion 为 30+10）时，应出现 429，body 为 `too_many_connections`。mock 响应很快，连接存活时间短，这个测试不如压测稳定；需要更明显的并发堆积时，可以给 mock 加延迟或换一个慢上游。

### 3.4 分布式语义说明

当前只有单个 APISIX 节点，测试验证的是 **Redis 计数这条代码路径**，不是多节点等价性。多节点部署时计数天然共享，但 `onekey-breaker` 的熔断状态是**单节点 `ngx.shared` 字典**，不跨节点——需要全局熔断时要另做设计（见 `design.md` 7.1）。

## 4. 熔断配置与验证

### 4.1 参数

| provider | 失败阈值（60s 窗口） | 慢请求阈值 | 基础熔断 | 最长熔断 | 恢复条件 |
| --- | --- | --- | --- | --- | --- |
| zerion | 5 次 5xx/超时/慢请求 | 2s | 60s | 60s（可调大启用退避） | half-open 探针成功 1 次 |
| alchemy | 5 次 5xx/超时/慢请求 | 2s | 60s | 60s（可调大启用退避） | half-open 探针成功 1 次 |
| coingecko | 5 次 5xx/超时/慢请求 | 2s | 120s | 120s（可调大启用退避） | half-open 探针成功 1 次 |

### 4.2 验证“打开”

按 2.1 的 6 次请求即可。熔断打开期间，同一 provider 下任意 URI 的请求都直接返回 503，不再打到上游：

```bash
curl -s -D - -H "x-onekey-client-id: breaker-check" "$GW/zerion$P" | head -20
```

应看到 `Retry-After` 与 `x-onekey-degraded: true`，body 中 `error.code` 为 `provider_unavailable`。

### 4.3 验证“恢复”

`/fail` 永远返回 500，所以冒烟只验证到“打开”。要验证 half-open 恢复，可以把该 service 的 `breaker_sec` / `max_breaker_sec` 临时改成 3 秒，重启 APISIX 清空共享字典后测试：

```bash
# 1. 从仓库配置恢复 service，确保 mock 正常响应 /zerion/v1/wallets
docker compose up -d --force-recreate apisix-init
tests/mock/apply.sh

# 2. 临时把 zerion-read/zerion-write 的熔断时长改成 3s（用 Admin API PUT）
#    然后重启 APISIX 清空 onekey-breaker 共享字典
docker compose restart apisix

# 3. 触发：5 个不同 URI 失败 -> 第 6 个 503
# 4. 等 4 秒 -> 第一个请求是 half-open 探针，返回 200 即关闭熔断
# 5. 再请求一次，仍为 200
```

测试完用 `docker compose up -d --force-recreate apisix-init` 重新下发仓库里的 60s/120s 配置。

注意：`onekey-breaker` 的探针成功一次就关闭，不要求连续 3 次成功；这是它与内置 `api-breaker` 的主要行为差异。

## 5. 压测：`tests/load.sh`

### 5.1 脚本流程

1. 从 Admin API 读取 `zerion-read` 的 service 定义；
2. 临时把 `limit-count` 的 count 和 `limit-conn` 的 conn/burst 调成 `10,000,000`，避免 60/min 把绝大多数请求变成 429；
3. `ab -k -n 5000 -c 50` 打 `http://127.0.0.1:9080/zerion/v1/wallets`（mock 上游、keep-alive、访问日志开启）；
4. 把原始 service 定义 PUT 回去，原始输出写入 `reports/load-test.txt`。

恢复挂在 `EXIT` trap 上，不是 `ab` 之后的普通语句：`ab` 失败、`set -e` 命中、Ctrl-C / SIGTERM 都会触发恢复。脚本在提额**之前**就把原始定义落盘到 `reports/zerion-read.service-backup.json`，恢复时先 GET 当前定义、只把 `limit-count` / `limit-conn` 两个插件换回原值再 PUT，因此压测期间对 upstream / 其他插件的修改不会被覆盖。恢复请求的 HTTP 状态会被显式检查：失败时保留备份文件并打印手工恢复命令（`SIGKILL`、Admin API 不可达等 trap 跑不了或 PUT 失败的情况靠它兜底）。

可调参数：

```bash
REQUESTS=5000 CONCURRENCY=50 OUT=reports/load-test.txt tests/load.sh
```

依赖系统里有 `ab`（ApacheBench）：macOS 可用 `brew install httpd`，Debian/Ubuntu 可用 `apt install apache2-utils`。

### 5.2 最近一次结果

| 指标 | 值 |
| --- | --- |
| 请求 / 并发 | 5000 / 50 |
| 总耗时 | 0.238s |
| 吞吐 | 21,047 req/s |
| 平均延迟 | 2.376 ms |
| P50 / P95 / P99 | 2 ms / 5 ms / 10 ms |
| 失败请求 | 0 |
| Keep-Alive | 5000 |

结果文件：`reports/load-test.txt`（2026-12-02，本机 12 核）。

### 5.3 如何解读

这个数字**只代表网关转发 + 插件链路 + access log 的开销**：

- mock 在本机回环，没有真实 provider 的 RTT、DNS、TLS、配额和限流；
- 单 APISIX 节点，无负载均衡和多节点一致性开销；
- 日志与 Prometheus 均开启，结果偏保守；
- `ab` 本身是单进程压测工具，极高并发时可能先成为瓶颈。

因此它适合做**横向对比**（改插件、开/关日志、调 keep-alive 前后的变化），不能直接当作生产容量。

## 6. 常见状态码与排查

| 现象 | 含义 | 排查 |
| --- | --- | --- |
| `429` + `rate_limited` | 触发 `limit-count` | 看 `X-RateLimit-*`，等待窗口重置或调大 service 配额 |
| `429` + `too_many_connections` | 触发 `limit-conn` | 降低并发，或检查是否有慢上游导致连接堆积 |
| `503` + `provider_unavailable` + `x-onekey-degraded: true` | `onekey-breaker` 熔断打开 | 看 `Retry-After`，确认上游健康后再等待 half-open 探针 |
| `503` + `credential_missing` | provider Key 未配置 | 检查 `.env` 和容器环境变量 |
| `504` | 上游超时/不可达 | 检查网络出口、`upstream_addr`、超时配置；504 会计入熔断失败 |
| `404` + `Route Not Found` | 公共前缀不匹配 | 检查 route 的 `uri` 前缀 |

压测/冒烟期间可以配合日志定位：

```bash
docker compose exec apisix grep '<request-id>' /var/log/apisix/access.log
```

## 7. 线上测试环境只读验证

前面所有脚本和手动复现步骤都跑在本地 mock 上。线上测试环境（`https://apisix-sg.starbugs.net`）只暴露网关，验证时只发**单个只读请求**：不要对线上测试环境执行 `apply.sh` / `smoke.sh` / `load.sh`，不要打 `/fail/*`（mock 专属路径），也不要在线上测试环境跑 `ab` 或批量循环。

```bash
GW=https://apisix-sg.starbugs.net
CID='x-onekey-client-id: verify'
```

### 7.1 连通性与凭据注入

每家 provider 发一个只读请求，确认网关能拿到上游 200、且客户端不传 Key：

```bash
# Zerion：验证 Basic Auth 注入与 /zerion 前缀剥离（注意尾斜杠）
curl -s -o /dev/null -w '%{http_code}\n' -H "$CID" "$GW/zerion/v1/chains/"

# CoinGecko：验证 header 注入与 /api/v3 前缀改写，返回 {"gecko_says":"(V3) To the Moon!"}
curl -s -H "$CID" "$GW/coingecko/ping"

# Alchemy：验证 URL 路径拼接 Key，返回十六进制块高
curl -s -H "$CID" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' \
  "$GW/alchemy/" | jq -r '.result'
```

预期：`/zerion/v1/chains/` 返回 `200`；`/coingecko/ping` 返回 `gecko_says`；`/alchemy/` 返回 `0x…` 块高。任一返回 `503` + `credential_missing` 说明线上测试环境 `.env` 缺对应 Key。

### 7.2 响应头、请求 ID 与限流头

```bash
curl -s -D - -o /dev/null -H "$CID" "$GW/zerion/v1/chains/" \
  | grep -iE 'x-onekey-request-id|x-ratelimit'
```

预期看到 `x-onekey-request-id: <uuid>`（可用来在线上测试环境日志里定位该请求），以及 `X-RateLimit-Limit` / `X-RateLimit-Remaining` / `X-RateLimit-Reset`。不带 `x-onekey-client-id` 时，限流只按 `$remote_addr` 计（120/min）。

未知前缀应返回 `404`（APISIX 的 `Route Not Found`），可确认公共前缀匹配：

```bash
curl -s -o /dev/null -w '%{http_code}\n' "$GW/not-a-provider/x"
```

### 7.3 注意事项

- 每个请求都会真实打到 provider，消耗配额（CoinGecko free tier 每月 10k）；验证时保持单次、少量。
- 同一出口 IP 的 `120/min` 配额是共享的，短时间反复验证可能看到 `429 + rate_limited`，等 60 秒窗口过去再试。
- 线上测试环境没有可切换的 mock 上游，**无法**复现第 2.1 / 4.3 节的熔断打开与恢复（需要 `/fail` 和可控 200），也无法复现 3.2 的 Redis 降级（需要 `docker compose stop redis`）；这些只能在本地做。
- 不要用线上测试环境地址做 `ab -n 5000` 之类的压测，也不要手工触发 5xx 去验熔断——线上测试环境真实上游失败会计入 `onekey-breaker`，影响正常流量。

## 8. 相关文件

```text
tests/smoke.sh                 功能与稳定性冒烟（43 项）
tests/load.sh                  ApacheBench 压测（临时提额，EXIT trap 自动恢复）
tests/mock/apply.sh            启动 mock 并切换 upstream
tests/mock/restore.sh          恢复真实 upstream
tests/mock/docker-compose.mock.yml  mock 容器（nginx:1.27-alpine）
tests/mock/nginx.conf          mock 回显与 /fail 500
reports/smoke-test.txt         最近一次冒烟原始输出
reports/load-test.txt          最近一次压测原始输出
```
