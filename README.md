# OneKey API Gateway

面向第三方 API 的代理网关：统一入口、集中管理凭据、限流、熔断、健康检查、可观测性和结构化日志。

实现基于 **Apache APISIX 3.21**（底层就是 OpenResty + Lua）。路由、限流、健康检查、指标、日志等能力使用 APISIX 经过生产验证的插件；provider 特有的凭据注入/路径改写由自研 Lua 插件 `onekey-auth` 完成，按 provider 聚合的熔断由自研插件 `onekey-breaker` 完成（内置 `api-breaker` 按 URI 计数，无法覆盖“同一 provider 不同钱包地址”的场景）。完整设计取舍见 [docs/design.md](docs/design.md)。

## 特性

- **三个 provider 统一入口**：`/zerion/*`、`/coingecko/*`、`/alchemy/*`
- **凭据不落配置**：API Key 只从容器环境变量读取，运行时不写入路由 JSON、日志（实现见 [docs/auth.md](docs/auth.md)）
- **全方法支持**：读接口与写接口拆路由，写请求不自动重试，避免重复提交
- **稳定性**：超时、幂等重试、熔断、多维度限流、连接数限制、主被动健康检查
- **可观测性**：Prometheus 指标 + 两套 Grafana Dashboard（12 面板网关 + 11 面板 provider 质量）+ 单行 JSON 访问日志（追踪方式见 [docs/logging.md](docs/logging.md)）
- **热更新**：etcd + Admin API，运行期改路由/插件无需 reload
- **可测试**：自带 mock upstream，不需要真实 API Key 就能跑完整功能测试

## 架构

```
client ── 9080 ──▶ APISIX (OpenResty/Lua)
                     │
                     ├─ request-id      x-onekey-request-id
                     ├─ onekey-auth     Key 注入 + 路径改写
                     ├─ proxy-rewrite   hop-by-hop header 过滤
                     ├─ limit-conn      并发连接限制
                     ├─ limit-count     Redis 分布式限流
                     ├─ onekey-breaker   provider 级熔断
                     ├─ proxy-cache     读缓存（CoinGecko）
                     ├─ prometheus      指标
                     └─ file-logger     JSON 日志
                     │
        ┌────────────┼─────────────┐
        ▼            ▼             ▼
      etcd         Redis      Prometheus ──▶ Grafana
   （配置中心）  （限流计数）
        │
        ▼
  api.zerion.io / api.coingecko.com / eth-mainnet.g.alchemy.com

另有一个独立于网关的主动探活服务 provider-quality（:9402），直接调用三家 provider，
把可用性、延迟、HTTP 状态、响应合法性和 Ethereum 块高输出为 Prometheus 指标。
该服务默认在 `docker-compose.yml` 中注释关闭，需要时手动取消注释。
```

## 快速开始

前置条件：Docker + Docker Compose。

```bash
cp .env.example .env
# 编辑 .env，填入三家的 API Key

docker compose up -d --build
docker compose logs -f apisix-init     # 等待输出 "gateway configuration loaded"
```

启动后：

| 地址 | 用途 |
| --- | --- |
| `https://apisix-sg.starbugs.net` | **线上测试环境网关入口**（HTTPS；HTTP 自动 301，根路径 404 属正常） |
| `https://grafana-sg.starbugs.net` | **线上测试环境 Grafana**（Dashboard / Explore） |
| `http://127.0.0.1:9080` | 本地 compose 网关入口 |
| `http://127.0.0.1:9180` | APISIX Admin API（demo 用，生产必须限制） |
| `http://127.0.0.1:9091/apisix/prometheus/metrics` | Prometheus 指标 |
| `http://127.0.0.1:9402/metrics` | provider-quality 探活指标（启用该服务后可用） |
| `http://127.0.0.1:9090` | Prometheus UI |
| `http://127.0.0.1:3000` | Grafana，已自动加载 “OneKey API Gateway” Dashboard |

线上测试环境提供网关入口 `apisix-sg.starbugs.net` 和 Grafana `grafana-sg.starbugs.net`；下文调用示例统一使用线上测试环境网关地址，本地调试时替换为 `http://127.0.0.1:9080`。`9180`/`9090`/`3000` 等管理面地址仅用于本地 compose，不要直接暴露到公网。

修改 `.env` 后需要重建 APISIX 容器才能让 worker 读到新环境变量：

```bash
docker compose up -d --force-recreate apisix
```

## 路由与调用

| 公共路径 | 上游 | 凭据注入 | 路径变换 |
| --- | --- | --- | --- |
| `/zerion/*` | `https://api.zerion.io` | `Authorization: Basic base64(<key>:)` | 去掉 `/zerion` |
| `/coingecko/*` | `https://api.coingecko.com` | `x-cg-demo-api-key` | 去掉 `/coingecko`，加 `/api/v3` |
| `/alchemy/*` | `https://eth-mainnet.g.alchemy.com` | URL 中的 `/v2/<key>` | 去掉 `/alchemy`，拼 `/v2/<key>` |

### 用 curl 快速测试

先定义网关地址和调用方标识（`x-onekey-client-id` 可选，但带上便于按调用方限流和排查）：

```bash
GW=https://apisix-sg.starbugs.net     # 本地 compose 调试改为 http://127.0.0.1:9080
CID='x-onekey-client-id: demo'
```

**Zerion**：验证 Basic Auth 注入和前缀剥离

```bash
# 成功时 200 + 链列表 JSON，上游实际收到 /v1/chains/
# 注意带尾斜杠：Zerion 对 /v1/chains 返回 301 Location: /v1/chains/，
# 而 Location 是上游绝对路径，客户端跟随后会丢掉 /zerion 前缀
curl -i -H "$CID" "$GW/zerion/v1/chains/"

# 业务接口
curl -s -H "$CID" "$GW/zerion/v1/wallets" | jq .
```

**CoinGecko**：`/coingecko/*` 会被改写成上游 `/api/v3/*`

```bash
# 连通性，成功返回 {"gecko_says":"(V3) To the Moon!"}
curl -i -H "$CID" "$GW/coingecko/ping"

# 比特币价格（读路由带 proxy-cache，重复请求可能命中缓存）
curl -s -H "$CID" \
  "$GW/coingecko/simple/price?ids=bitcoin&vs_currencies=usd" \
  | jq -r '.bitcoin.usd'
```

**Alchemy**：JSON-RPC，客户端不传 Key

```bash
# 块高（十六进制）
curl -s -H "$CID" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' \
  "$GW/alchemy/" | jq -r '.result'

# 块高转十进制
curl -s -H "$CID" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber","params":[]}' \
  "$GW/alchemy/" | jq -r '.result' | xargs printf '%d\n'

# 块高 + 出块时间（exporter 用的也是这个请求）
curl -s -H "$CID" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"eth_getBlockByNumber","params":["latest",false]}' \
  "$GW/alchemy/" | jq -r '.result | "\(.number) \(.timestamp)"'
```

**结果怎么读**

| 现象 | 含义 |
| --- | --- |
| `200` + 响应头 `x-onekey-request-id` | 链路正常，可用该 ID 关联访问日志 |
| `401/403` + JSON | provider Key 无效或过期 |
| `429` + `rate_limited` | 触发限流（额度见下表） |
| `503` + `provider_unavailable`、`x-onekey-degraded: true` | `onekey-breaker` 熔断打开，看 `Retry-After` |
| `504` + openresty HTML | 网关连不上上游（出口不通/超时），不是 Key 问题 |
| `404` + `Route Not Found` | 公共路径前缀写错（路由未匹配），检查上面的前缀变换规则 |

- 所有常见 HTTP 方法都支持：GET/HEAD 走读路由，POST/PUT/PATCH/DELETE/OPTIONS 走写路由；Alchemy 不限定方法。
- 网关一定会在响应里返回 `x-onekey-request-id`；客户端自带同名 header 会被保留（可用来串联自己的调用链）。
- 客户端请求中的 `Host`、`Connection`、`Proxy-Connection`、`Keep-Alive` 不会转发给 provider；CoinGecko 还会删除 `X-Forwarded-Host`（它的边缘层会拒绝该头与 `Host` 不一致的请求），其他 header 原样保留。
- 想定位某次请求，用响应头里的 ID 查日志：`docker compose exec apisix grep '<request-id>' /var/log/apisix/access.log`。

## 限流与稳定性

| 范围 | Zerion / Alchemy | CoinGecko 读 | CoinGecko 写 |
| --- | --- | --- | --- |
| 每调用方（IP + client id） | 60/min | — | — |
| 每 IP | 120/min | 30/min | 10/min |
| 每节点（`$server_addr`） | — | 80/min | 15/min |
| 单 IP 并发连接 | 30 | 20 | 20 |

- 限流计数存 Redis，多节点共享；Redis 不可用时按 `allow_degradation=true` 放行。
- 熔断按 **provider** 统计：同一 provider 在 60s 窗口内累计 5 次失败（5xx 或上游响应超过 2s）即打开，返回 `503`、`Retry-After` 和 `x-onekey-degraded: true`；到期后放一个探针，探针成功即恢复。
- 读请求允许 1 次重试，写请求不重试；连接/发送/读取超时分别为 3s/10s/20s。
- 每个 upstream 都配置了主动 + 被动健康检查，不健康节点会被 roundrobin 摘除。

## 监控与日志

```promql
# QPS
sum(rate(apisix_http_status[1m]))

# 成功率
sum(rate(apisix_http_status{code=~"2..|3.."}[5m]))
  / sum(rate(apisix_http_status[5m]))

# P50 / P95 / P99
histogram_quantile(0.50, sum by (le) (rate(apisix_http_latency_bucket{type="request"}[5m])))
histogram_quantile(0.95, sum by (le) (rate(apisix_http_latency_bucket{type="request"}[5m])))
histogram_quantile(0.99, sum by (le) (rate(apisix_http_latency_bucket{type="request"}[5m])))

# 活跃连接 / provider 健康
apisix_nginx_http_current_connections{state="active"}
apisix_upstream_status
```

- Grafana Dashboard 包含 12 个面板：吞吐、成功率、P50/P95/P99、5xx、429、503、活跃连接、健康节点、按路由速率、状态码分布等。
- 访问日志在容器内 `/var/log/apisix/access.log`，每行一个 JSON，字段包括 `ts`、`request_id`、`provider`、`route`、`method`、`uri`、`status`、`upstream_status`、`upstream_addr`、`client_ip`、`client_id`、`request_time_s`、`upstream_time_s`、`request_length`、`bytes_sent`、`user_agent`。
- API Key 不进入日志；`data-mask` 对 `authorization`、`x-cg-*`、query `api_key` 做 `***` 脱敏。nginx error log 通过 syslog 发给 Alloy、不在本地落盘，Alloy 入库前把 Alchemy 的 `/v2/<key>` 替换成 `/v2/***`；nginx 默认 access log 已关闭，APISIX 容器的 Docker stdout/stderr 也不持久化。请求/响应 Body 默认不记录，避免大 Body 膨胀。

### 日志采集（Loki + Alloy）

`docker compose` 额外启动两个容器：

- `loki`（`grafana/loki:3.7.11`，:3100）：日志存储，数据在 `loki_data` volume，保留 7 天（`loki/loki-config.yml`）。
- `alloy`（`grafana/alloy:v1.22.0`，:12345）：采集 `apisix_logs` volume 中的 `/var/log/apisix/access.log`（JSON Lines），并在 UDP :1514 接收 APISIX 发来的 nginx error syslog，脱敏后写入 Loki（`alloy/config.alloy`）。Alloy UI 在 http://localhost:12345。

Grafana 已自动配置 `Loki` 数据源（`grafana/provisioning/datasources/loki.yml`），打开 http://localhost:3000 的 Explore 选 Loki 即可。常用 LogQL：

```logql
# 5xx 请求
{job="apisix"} | json | status >= 500

# 按 request_id 追一次请求
{job="apisix"} | json | request_id="<request-id>"

# 按 provider 看状态码分布
sum by (status) (count_over_time({job="apisix", provider="zerion"}[5m]))

# 按路由统计速率
sum by (route) (rate({job="apisix"}[1m]))

# nginx error log（上游超时、Lua 报错等）
{job="apisix", log_type="error"} |= "request_id"
```

label 只放低基数字段（`provider`、`route`、`method`、`status`、`client_id`）；`request_id` 放 structured metadata，`uri`、`client_ip` 等高基数字段留在日志行里、查询时用 `| json` 解析，避免 index 膨胀。若拉不到上面 pin 的镜像 tag，换成当前可用的 Loki 3.x / Alloy 1.x 即可，配置格式兼容；国内网络拉不动 Docker Hub 时，可先 `docker pull docker.m.daocloud.io/grafana/loki:3.7.11` / `…/grafana/alloy:v1.22.0`，再 `docker tag` 成标准镜像名。

### 用 request_id 追一次请求

网关在每个 service 上启用了 `request-id` 插件（header 名 `x-onekey-request-id`）：客户端带了就沿用原值，没带就生成 UUIDv4；网关把该 header 注入上游请求，并在响应头回带同值。访问日志每一行都记录 `request_id`，所以一次请求在网关里的完整生命周期可以用一条查询还原。

1. 拿到 request_id：调用方自己传 `x-onekey-request-id`（适合把网关日志和自己服务日志串起来），或从响应头读取。
   ```bash
   curl -i -H 'x-onekey-request-id: trace-demo-123' \
        -H 'x-onekey-client-id: demo' \
        'https://apisix-sg.starbugs.net/zerion/v1/chains/'
   ```
2. 在 Grafana Explore（数据源 Loki）或 LogQL API 查询：
   ```logql
   {job="apisix"} | json | request_id="trace-demo-123"
   ```
   一行日志里同时有 `provider`、`route`、`status`、`upstream_status`、`upstream_addr`、`request_time_s`、`upstream_time_s`、`bytes_sent`，按 `ts` 即可还原这次请求的时间线。
3. 用字段定位问题：
   - `status=503` 且 `upstream_status` 为空：熔断打开或凭据缺失，看响应体里的 `error`（`provider_unavailable` / `credential_missing`）；
   - `status=502/504`：网关到 provider 的连接/协议错误或超时，`upstream_addr` 是目标节点；
   - `status` 和 `upstream_status` 都是 5xx：provider 侧返回错误，把 request_id 报给 provider 排查；
   - `request_time_s - upstream_time_s` 是网关自身开销（插件、排队、重试）。
4. 按调用方或错误聚合：
   ```logql
   {job="apisix"} | json | client_id="demo" | status >= 500
   sum by (provider, status) (count_over_time({job="apisix"} | json [5m]))
   ```
5. 注意：`request_id` 是 structured metadata，不是 Loki label，**不能**写 `{request_id="..."}`，必须先 `| json`；同理不要把它加成 label，否则 index 基数会随请求数增长。

**为什么没有引入 OpenTelemetry tracing**：三家 provider 都不受我们控制、无法埋点，网关侧即使启用 OTel 也只能产生一个入口 span，拼不出跨 provider 的完整调用链；而 `request_id` + 结构化日志已经能回答“这次请求去了哪、花了多久、谁返回了什么”。引入 tracing 还要额外部署 collector、定义采样策略，与“只代理一跳”的拓扑不匹配，因此这里只保证 header 贯穿与日志可检索，不启用 `opentelemetry` 插件。

### 供应商质量监控（provider-quality）

`provider-quality` 是一个主动探活服务（`provider-quality/exporter.py`，仅用 Python 标准库），按固定间隔直接调用三家 provider，把“是否可用、延迟、HTTP 状态、响应是否合法、比特币价格、以太坊块高”转成 Prometheus 指标。它和网关指标的定位不同：`apisix_*` 只反映经过网关的流量，没流量时看不出 provider 是否退化；`provider_probe_*` 在没有业务请求时也能持续判断 provider 质量。

默认不在 `docker-compose.yml` 中启动，避免常驻探活持续消耗 provider 配额。需要时取消 `provider-quality` 整段注释并执行：

```bash
docker compose up -d --build provider-quality
```

Prometheus 里的 `provider-quality` job 会一直存在；服务未启用时该 target 显示为 down，Grafana 的 Provider Quality Dashboard 也没有数据，这是预期状态。

| provider | 探测请求 | 认证 |
| --- | --- | --- |
| Zerion | `GET https://api.zerion.io/v1/chains` | `Authorization: Basic base64(<key>:)` |
| CoinGecko | `GET /api/v3/simple/price?ids=bitcoin&vs_currencies=usd`（默认每 5 分钟） | `x-cg-demo-api-key` |
| Alchemy | `POST /v2/<key>`，`eth_getBlockByNumber ["latest", false]` | Key 在 URL 路径里 |

指标（Prometheus job = `provider-quality`）：

| 指标 | 说明 |
| --- | --- |
| `provider_probe_success{provider,probe}` | 最近一次探测是否成功（1/0） |
| `provider_probe_duration_seconds{provider,probe}` | 最近一次探测耗时（秒） |
| `provider_probe_latency_seconds_bucket{le}` | 探测耗时直方图，用于 P50/P95 |
| `provider_probe_http_status{provider,probe}` | 最近一次 HTTP 状态码（0 = 没拿到响应） |
| `provider_probe_json_valid{provider,probe}` | 响应体是否可解析（1/0） |
| `provider_probe_requests_total{provider,probe}` | 累计探测次数 |
| `provider_probe_errors_total{provider,probe,reason}` | 按原因分类的失败次数：`missing_api_key`、`timeout`、`auth_error`、`rate_limited`、`http_4xx`、`http_5xx`、`invalid_json`、`json_rpc_error`、`missing_field`、`dns_error`、`tls_error`、`connect_error` 等 |
| `provider_probe_last_success_timestamp_seconds` | 最近一次成功探测时间，用于判断探活是否停摆 |
| `bitcoin_price_usd{provider,currency}` | CoinGecko 探测返回的 BTC/USD 最新价格；未成功探测过时不出现 |
| `ethereum_block_height{network}` | Alchemy 返回的最新块高 |
| `ethereum_block_timestamp_seconds{network}` | 最新块的出块时间 |
| `ethereum_block_age_seconds{network}` | 最新块距离现在的秒数 |
| `ethereum_block_height_last_change_timestamp_seconds{network}` | 块高最近一次增长的时间 |

块高相关指标是判断“链或数据源是否停滞”的关键：块高不涨、块年龄持续变大，说明 Alchemy 返回的是旧块，或探测失败后指标沿用了最后一次成功值。未配置 `ALCHEMY_API_KEY`（或从未探测成功）时，`ethereum_block_*` 序列不会出现在 Prometheus 里，对应面板为空；配置 Key 并成功探测一次后自动出现。

常用 PromQL：

```promql
# 15 分钟成功率
avg_over_time(provider_probe_success{job="provider-quality"}[15m])

# P95 探测延迟
histogram_quantile(0.95, sum by (le, provider)
  (rate(provider_probe_latency_seconds_bucket{job="provider-quality"}[15m])))

# 失败原因
sum by (provider, reason) (increase(provider_probe_errors_total{job="provider-quality"}[15m]))

# BTC/USD 最新价格（CoinGecko）
bitcoin_price_usd{job="provider-quality",currency="usd"}

# 块高超过 60 秒没有增长
time() - ethereum_block_height_last_change_timestamp_seconds{job="provider-quality"} > 60

# 探活是否还在跑（超过 60 秒没有成功）
time() - provider_probe_last_success_timestamp_seconds{job="provider-quality"} > 60
```

CoinGecko 探测刻意放慢到 **5 分钟一次**：免费 Demo Key 只有 10,000 次/月，30 秒一次约 86,400 次/月会直接超额；5 分钟约 8,640 次/月。Zerion 与 Alchemy 仍按 `PROBE_INTERVAL_SECONDS`（默认 30 秒）。CoinGecko 的免费层还要求标注归属、不含商业许可。

Grafana 会自动加载第二个 Dashboard “Provider Quality”（11 个面板：成功率、Key 配置、延迟 P50/P95、HTTP 状态、失败原因、响应合法性、块高、块年龄、BTC 价格、探活新鲜度、成功率趋势），地址 http://localhost:3000/d/provider-quality。

配置项（写在 `.env` 或 compose 环境变量）：

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `PROBE_INTERVAL_SECONDS` | 30 | Zerion / Alchemy 探测间隔 |
| `COINGECKO_PROBE_INTERVAL_SECONDS` | 300 | CoinGecko 探测间隔（避开免费额度） |
| `PROBE_TIMEOUT_SECONDS` | 8 | 单次探测超时 |
| `ZERION_API_KEY` / `COINGECKO_API_KEY` / `ALCHEMY_API_KEY` | 空 | 与网关共用；为空时对应 provider 记 `missing_api_key`，`provider_api_key_configured` 为 0 |
| `ALCHEMY_NETWORK` | mainnet | 块高指标的 `network` label |

启用后调试：`curl -s http://localhost:9402/metrics`，或 `docker compose logs provider-quality`。

为什么没有直接用现成 exporter：blackbox_exporter 只能做 GET 探活（可用性、延迟、状态码），而 Alchemy 需要 POST JSON-RPC 并解析 `result.number` / `result.timestamp` 的 hex；json_exporter 能把 JSON 转成指标，但 hex 转整数和“最近一次成功/失败原因”仍要额外脚本。一个标准库小 exporter 同时覆盖 HTTP 与 JSON-RPC、统一打 provider 标签、直接产出块高，比拼多个 exporter 更省事。如果只需要 HTTP 可用性，blackbox_exporter 仍然是更轻的选择。

注意：主动探活会消耗 provider 配额（默认每 30 秒 3 个请求），生产按配额调整间隔；探测发生在 exporter 容器所在的网络出口，不能完全代表网关到 provider 的链路，后者仍看 `apisix_http_*` 与访问日志。

## 测试

测试不需要真实 API Key：mock upstream 会回显收到的路径和 header。`.env` 里只要有非空值即可，用 `test-*` 也可以。

压测、限流、熔断的手动复现步骤、参数表和结果解读见 [docs/testing.md](docs/testing.md)。

```bash
# 1. 启动网关（如果还没启动）
docker compose up -d --build

# 2. 把 upstream 指向 mock
tests/mock/apply.sh

# 3. 功能/稳定性冒烟
tests/smoke.sh

# 4. 压测（会临时调高 zerion-read 限流，结束后自动恢复）
tests/load.sh

# 5. 恢复真实 provider 配置
tests/mock/restore.sh
```

当前实测结果（本机 12 核，mock upstream，日志与 Prometheus 均开启）：

- `tests/smoke.sh`：**43 passed, 0 failed**
- `tests/load.sh`（5000 请求、并发 50、keep-alive）：**21,047 req/s，0 failed，P95 5 ms，P99 10 ms**

压测只衡量网关转发与插件链路开销；真实 provider 的 RTT、配额和限流不包含在内。

## 目录

```
apisix/
  config.yaml                  APISIX 主配置（插件开关、etcd、Admin API、Prometheus）
  plugins/onekey-auth.lua      自研 Lua 插件：凭据注入 + 路径改写
  plugins/onekey-breaker.lua   自研 Lua 插件：provider 级熔断（聚合 5xx/慢请求）
  init/
    init.sh                   用 Admin API 顺序加载配置
    upstreams/                5 个 upstream：provider × 读写拆分
    services/                 5 个 service：插件策略
    routes/                   5 个 route：前缀路由
grafana/
  dashboards/                 Dashboard JSON
  provisioning/               数据源与 Dashboard 自动加载
prometheus/prometheus.yml     scrape 配置
loki/loki-config.yml          Loki 存储/保留策略
alloy/config.alloy            Alloy 采集与解析管道
provider-quality/
  exporter.py                 主动探活三家 provider，输出质量指标
  Dockerfile
tests/
  smoke.sh                    功能与稳定性冒烟
  load.sh                     ApacheBench 压测
  mock/                       回显 upstream 与切换脚本
reports/
  smoke-test.txt              最近一次功能测试原始输出
  load-test.txt               最近一次压测原始输出
docs/
  README.md                   文档索引
  design.md                   总体设计
  auth.md                     认证注入实现
  logging.md                  日志与请求追踪
  testing.md                  测试与压测指南（限流/熔断手动复现）
Dockerfile / docker-compose.yml / .env.example
```

## 配置

主要配置都在 `apisix/init/` 下的 JSON 中，`apisix/init/init.sh` 首次启动时按 `upstreams → services → routes` 顺序 PUT 到 Admin API。运行期可以直接改 Admin API，etcd watch 后 APISIX 热更新；也可以重新执行：

```bash
docker compose up -d --force-recreate apisix-init
```

环境变量：

| 变量 | 用途 |
| --- | --- |
| `ZERION_API_KEY` | Zerion API Key，插件组装 Basic Auth |
| `COINGECKO_API_KEY` | CoinGecko Demo Key，默认 header `x-cg-demo-api-key` |
| `ALCHEMY_API_KEY` | Alchemy Key，拼进 `/v2/<key>` 路径 |
| `ADMIN_KEY` | `apisix-init` 调 Admin API 用，默认与 `config.yaml` 中的 demo key 一致 |
| `PROBE_INTERVAL_SECONDS` | Zerion / Alchemy 探测间隔，默认 30 |
| `COINGECKO_PROBE_INTERVAL_SECONDS` | CoinGecko 探测间隔，默认 300 |
| `PROBE_TIMEOUT_SECONDS` | provider-quality 单次探测超时，默认 8 |

CoinGecko Pro 版本：把 `apisix/init/services/coingecko-*.json` 里的 `coingecko_header` 改成 `x-cg-pro-api-key`，并把 upstream host 改成 `pro-api.coingecko.com`。

## 故障排查

| 现象 | 原因/处理 |
| --- | --- |
| `503 credential_missing` | 对应 provider 的环境变量为空或容器未重建；检查 `.env` 后 `docker compose up -d --force-recreate apisix` |
| `503 provider_unavailable` | 熔断已打开；看 `Retry-After`，或检查 provider 健康状态和 upstream 日志 |
| `429 rate_limited` | 触发限流；检查 `X-1-RateLimit-*` 等配额 header，或调大 service 中的 `limit-count` |
| `apisix-init` 报 `unknown plugin [onekey-auth]` | 自定义插件必须列在 `config.yaml` 的顶层 `plugins:`，不能放在 `apisix.plugins` |
| Admin API PUT 报 `checks` 校验失败 | APISIX 要求 upstream `checks` 至少包含 `active`，不能只配 `passive` |
| Docker Hub 拉取超时 | 先配置可用的 registry mirror，再把镜像 tag 回官方名称后启动 |
| Grafana 没有 Dashboard | 确认 `grafana/provisioning/` 挂载存在，重启 Grafana 并检查 provisioning 日志 |

## 生产注意

这是考核用的最小可运行版本。上线前至少处理：

- 限制/关闭 Admin API，替换 demo admin key；
- 网关前终止 TLS，或给 APISIX 配置证书；
- 用 KMS/Vault/secret manager 注入 Key，轮换后重建 worker；
- 多节点部署时注意 `onekey-breaker` 状态是单节点的，全局熔断需另做设计；
- 日志外送（Vector/Fluent Bit/Loki/ES）并配置 rotation；
- 限流 Redis、etcd、Prometheus 做持久化/高可用；
- Grafana 关闭匿名 Admin，接入统一认证。

更完整的架构、监控、日志、稳定性与生产化说明见 [docs/design.md](docs/design.md)；文档总览见 [docs/readme.md](docs/readme.md)。
