# OneKey API Gateway 设计文档

## 1. 目标与选型

任务要求用 OpenResty + Lua 实现一个第三方 API 代理网关，覆盖路由、凭据注入、请求头处理、请求追踪、监控、日志、熔断、限流、超时/重试和优雅降级，并交付配置、代码、容器化、设计文档和测试/压测报告。

这里没有从零手写 `access_by_lua`，而是采用 **APISIX 3.21 + 一个自研 Lua 插件** 的混合方案：

- APISIX 本身运行在 OpenResty 上，路由、限流、熔断、健康检查、Prometheus、日志等插件都是 Lua 实现，交付物仍然是 OpenResty 配置和 Lua 业务代码。
- 这些能力如果全部手写，需要自己实现路由匹配、共享字典、分布式计数、健康检查、指标桶、日志缓冲等，代码量和出错概率远高于收益；APISIX 的插件已经在大量生产环境验证过。
- 真正无法用声明式配置表达的，只有“按 provider 计算凭据并改写路径”这一小段业务逻辑，把它收敛到一个独立插件 `onekey-auth` 中。这样既有可评审的 Lua 业务代码，又不需要重复造轮子。

### 1.1 需求到实现的映射

| 需求 | 实现 | 位置 |
| --- | --- | --- |
| `/zerion/*`、`/coingecko/*`、`/alchemy/*` 前缀路由 | APISIX `route.uri` + `methods`，读写拆成不同 route | `apisix/init/routes/*.json` |
| Zerion Basic Auth，Key 作为用户名 | 自研插件计算 `Basic base64(key + ":")` | `apisix/plugins/onekey-auth.lua` |
| CoinGecko Header API Key | 自研插件注入 `x-cg-demo-api-key` | 同上 |
| Alchemy Key 拼进上游路径 | 自研插件把 `/alchemy/x` 重写为 `/v2/<key>/x` | 同上 |
| 凭据来自环境变量 | `nginx_config.envs` + `os.getenv`，配置文件中不出现 Key | `apisix/config.yaml`、插件 |
| 过滤 hop-by-hop header 和 CoinGecko 不接受的转发头 | `proxy-rewrite.headers.remove` 删除 `host`、`connection`、`proxy-connection`、`keep-alive`；CoinGecko 额外删除 `X-Forwarded-Host` | `apisix/init/services/*.json` |
| 保留其他请求头 | APISIX 默认透传；只做上述黑名单删除 | 默认行为 |
| 注入 `x-onekey-request-id` | `request-id` 插件，header 名改为 `x-onekey-request-id`，客户端传入则沿用 | service 配置 |
| 支持所有 HTTP 方法 | 读路由 `GET/HEAD`，写路由 `POST/PUT/PATCH/DELETE/OPTIONS`；Alchemy 不限定方法 | routes |
| 请求量、成功率 | `prometheus` 插件 + Grafana | services、`grafana/` |
| P50/P95/P99 | `apisix_http_latency_bucket` 直方图 + `histogram_quantile` | Prometheus/Grafana |
| 活跃连接 | `apisix_nginx_http_current_connections{state="active"}` | Grafana |
| 错误频率 | 按 `apisix_http_status{code}` 聚合 5xx/429/503 | Grafana |
| Provider 健康状态 | upstream `checks.active/passive` + `apisix_upstream_status` | upstreams、Grafana |
| 单请求全生命周期追踪 | 结构化 JSON 日志：request_id、provider、route、upstream、耗时、字节数 | `file-logger` |
| 错误定位 | HTTP 状态、`upstream_status`、`upstream_addr`、耗时、request_id 联合定位 | 同上 |
| 按 Provider/状态码/错误类型分析 | JSON 字段可直接被 Loki/ES/ClickHouse 聚合；provider 来自 `$onekey_provider` | 同上 |
| Provider 主动质量探活 | 独立 exporter 定期探测三家 provider，输出成功率/延迟/HTTP 状态/JSON 合法性 | `provider-quality/exporter.py` |
| 以太坊块高监控 | Alchemy `eth_getBlockByNumber` 解析块高与时间戳，输出块高/块年龄/停滞信号 | 同上 |
| API Key 脱敏 | 日志不记录认证 header；`data-mask` 对 authorization/query 做纵深防御 | `file-logger` + `data-mask` |
| 大 Body 防膨胀 | 不记录请求/响应 Body；插件默认也有 `max_*_body_bytes` 截断能力 | `file-logger` |
| 熔断 | `onekey-breaker`，按 provider 聚合 5 次失败/慢请求后打开，指数退避，返回 503 + `Retry-After` + `x-onekey-degraded` | services |
| 多维度限流 | 每个 service 两条 `limit-count` 规则：`$remote_addr $http_x_onekey_client_id` + `$remote_addr`；另有 `limit-conn` 连接数限制 | services |
| 分布式限流 | `limit-count.policy=redis`，计数在 Redis 中共享 | services、redis |
| 超时 | upstream `timeout.connect/send/read` | upstreams |
| 幂等重试 | 只有读路由 `retries=1`；写路由和 Alchemy `retries=0` | upstreams |
| 优雅降级 | 熔断直接返回结构化 503，不把故障放大到后端；限流 Redis 不可用时 `allow_degradation=true` 放行 | services |
| 配置热更新 | etcd 作为配置中心 + Admin API；`apisix-init` 只是首次加载 | compose、init |
| 请求缓存 | `proxy-cache` 只对 CoinGecko 读接口开启，缓存 GET 200/301 | services |
| 请求/响应 Body 转换 | APISIX 自带 `body-transformer` 可用；当前未启用，理由见 6.3 | — |
| Grafana Dashboard | 12 个面板，覆盖吞吐、成功率、延迟分位、错误、连接、健康 | `grafana/dashboards/onekey-gateway.json` |

## 2. 总体架构

```
                         ┌──────────────────────────────────────────────┐
                         │              Docker network                  │
  client ── 9080 ───────▶│  APISIX (OpenResty/Lua)                      │
                         │                                              │
                         │  route  /zerion/*  /coingecko/*  /alchemy/*  │
                         │    │                                         │
                         │    ├─ request-id         x-onekey-request-id │
                         │    ├─ onekey-auth        key + path rewrite   │
                         │    ├─ proxy-rewrite      header 黑名单        │
                         │    ├─ limit-conn         连接数              │
                         │    ├─ limit-count (Redis) 多维度限流          │
                         │    ├─ onekey-breaker    provider 级熔断      │
                         │    ├─ proxy-cache        读缓存              │
                         │    ├─ prometheus         指标                │
                         │    └─ file-logger        JSON 日志           │
                         └───────┬───────────────┬──────────────────────┘
                                 │               │
                    ┌────────────▼───┐     ┌─────▼────────────┐
                    │ etcd           │     │ Redis            │
                    │ 路由/插件配置  │     │ 分布式限流计数    │
                    └────────────────┘     └──────────────────┘
                                 │
                    ┌────────────▼────────────┐
                    │ Prometheus ──▶ Grafana  │
                    └─────────────────────────┘

  APISIX ── HTTPS ──▶ api.zerion.io
                   ──▶ api.coingecko.com
                   ──▶ eth-mainnet.g.alchemy.com
```

请求路径上没有额外的业务服务：APISIX 直接作为反向代理把请求转发给 provider，避免多一跳和额外故障点。

## 3. 请求生命周期

以 `GET /zerion/v1/wallets?limit=1` 为例：

1. **路由匹配**：`uri=/zerion/*`，方法 `GET` 命中 route `zerion-read`，关联同名 service 和 upstream。
2. **request-id（priority 12015）**：如果客户端没有 `x-onekey-request-id`，生成 UUID；有则沿用。响应头也会带上。
3. **onekey-auth（priority 11999，rewrite 阶段）**：
   - 设置 `ctx.onekey_provider`，并注册同名变量，供日志和指标使用；
   - 从 `os.getenv("ZERION_API_KEY")` 读取 Key；缺失时返回 503 `credential_missing`，不会把空 Key 发给 provider；
   - 设置 `Authorization: Basic base64(<key>:)`；
   - 去掉 `/zerion` 前缀，把 `/v1/wallets` 写入 `ctx.var.uri`、`ctx.var.upstream_uri`，并调用 `ngx.req.set_uri`。
4. **proxy-rewrite（priority 1008）**：删除 hop-by-hop header。它会根据 `ctx.var.uri` 重算 `upstream_uri`，因为第 3 步已经同步改了 `ctx.var.uri`，重写后的路径不会被覆盖（这是实现时踩过的坑，见 7.1）。
5. **onekey-breaker / limit-conn / limit-count（access 阶段）**：先判断熔断（priority 1006），再判断连接数和 Redis 计数；熔断打开时直接 503，不再消耗限流配额。
6. **转发**：APISIX 用 upstream 的 HTTPS 配置连接 provider；`pass_host=rewrite` + `upstream_host` 保证 SNI/Host 正确。
7. **响应**：`prometheus` 记录状态码/延迟，`file-logger` 写一行 JSON；客户端收到响应和 `x-onekey-request-id`。

### 3.1 三个 provider 的差异

| Provider | 公共前缀 | 上游 Host | 凭据位置 | 路径变换 |
| --- | --- | --- | --- | --- |
| Zerion | `/zerion` | `api.zerion.io` | `Authorization: Basic base64(key:)` | 去掉前缀，其余原样 |
| CoinGecko | `/coingecko` | `api.coingecko.com` | `x-cg-demo-api-key` header | 去掉前缀，加 `/api/v3` |
| Alchemy | `/alchemy` | `eth-mainnet.g.alchemy.com` | URL path `/v2/<key>/...` | 去掉前缀，拼 `/v2/<key>` |

CoinGecko Pro 版本只需把 service 中的 `coingecko_header` 改成 `x-cg-pro-api-key`，upstream host 改为 `pro-api.coingecko.com`；插件逻辑不变。

### 3.2 为什么需要自研 Lua 插件

APISIX 的 `proxy-rewrite` 能设置静态 header，但有两件事做不到：

1. `Authorization` 需要 `Basic base64(key + ":")`，这是运行时计算，不是静态字符串。
2. APISIX 的 secret 引用（`$secret://` / `$env://`）要求**整个字段值**以引用开头，不能写成 `"Basic $env://ZERION_KEY"`；Alchemy 的 Key 又要拼在路径中间，同样无法用 `proxy-rewrite.regex_uri` 直接引用环境变量。

因此 `onekey-auth` 做三件 provider 特有的事：读环境变量、计算/注入凭据、改写 `ctx.var.uri` 和 `ctx.var.upstream_uri`。其余全部交给现成插件。具体实现、Key 管理与失败语义见 [auth.md](auth.md)。

## 4. 路由与 upstream 设计

### 4.1 读写拆分

同一个 provider 拆成两个 route/service/upstream：

- `*-read`：`GET`、`HEAD`，允许 `retries=1`；
- `*-write`：`POST`、`PUT`、`PATCH`、`DELETE`、`OPTIONS`，`retries=0`；
- Alchemy 不区分方法，统一 `retries=0`（JSON-RPC 的写语义由调用方保证）。

原因：APISIX 的 upstream retry 只看次数，不判断方法是否幂等；如果对 POST 重试，可能造成重复提交。拆分路由是声明式配置下最直接的幂等保护。读请求重试一次可以掩盖偶发连接失败，写请求则宁可快速失败。

### 4.2 超时

| 阶段 | 值 | 说明 |
| --- | --- | --- |
| connect | 3s | 建连失败快速暴露 |
| send | 10s | 请求体发送上限 |
| read | 20s | provider 响应上限 |

### 4.3 健康检查

每个 upstream 都配置 active + passive：

- active：30s 一次，连续 2 次成功恢复；10s 一次，连续 3 次 HTTP 失败 / 2 次 TCP 失败 / 2 次超时判定不健康；
- healthy 状态码包含 200/201/204/301/302/400/401/403/404/429：provider 对未带业务参数的探活返回 4xx 是正常的，不能因此判死；5xx 才代表服务异常；
- passive：从真实流量中学习，5xx / 连接失败 / 超时累计到阈值后摘除节点；
- `apisix_upstream_status` 暴露每个节点的 1/0 健康状态，Grafana 直接展示。

## 5. 监控方案

### 5.1 指标

APISIX `prometheus` 插件在 `:9091/apisix/prometheus/metrics` 暴露：

| 指标 | 用途 |
| --- | --- |
| `apisix_http_status{code,route,matched_uri,matched_host,service,...}` | 请求量、成功率、状态码分布、错误率 |
| `apisix_http_latency_bucket{type="request"/"upstream"/"apisix",le}` | P50/P95/P99（毫秒桶） |
| `apisix_nginx_http_current_connections{state="active"}` | 活跃连接 |
| `apisix_upstream_status{name,ip,port}` | provider 节点健康（来自健康检查） |

常用 PromQL：

```promql
# QPS
sum(rate(apisix_http_status[1m]))

# 成功率
sum(rate(apisix_http_status{code=~"2..|3.."}[5m]))
  / sum(rate(apisix_http_status[5m]))

# P95 / P99
histogram_quantile(0.95, sum by (le) (rate(apisix_http_latency_bucket{type="request"}[5m])))
histogram_quantile(0.99, sum by (le) (rate(apisix_http_latency_bucket{type="request"}[5m])))

# 5xx、限流、熔断
sum(rate(apisix_http_status{code=~"5.."}[1m]))
sum(rate(apisix_http_status{code="429"}[1m]))
sum(rate(apisix_http_status{code="503"}[1m]))

# 活跃连接、健康节点
apisix_nginx_http_current_connections{state="active"}
sum(apisix_upstream_status)
```

### 5.2 Dashboard

Grafana 通过 provisioning 自动加载 `grafana/dashboards/onekey-gateway.json`，包含 12 个面板：

1. 总请求速率
2. 成功率（2xx/3xx）
3. P95 延迟
4. 5xx 错误速率
5. 活跃连接
6. 429 限流速率
7. 503 熔断速率
8. 健康节点总数
9. 按 route 的请求速率
10. 状态码分布
11. P50/P95/P99 曲线
12. 按节点/端口的健康状态

建议生产告警：5xx 比例 > 1% 持续 5 分钟；P95 > 2s；`apisix_upstream_status == 0` 持续 1 分钟；429 突增；Redis 不可用。

另外 `provider-quality.json` 是第二套 Dashboard（11 个面板，含 BTC 价格），对应 5.3 的主动探活指标。

### 5.3 供应商质量探活

`apisix_*` 是被动指标：只有流量经过网关才有数据，也无法区分“provider 挂了”和“没人调用”。`provider-quality` 用独立探针主动请求三家 provider（Zerion / Alchemy 每 30 秒，CoinGecko 每 5 分钟），补齐“没有流量时的质量判断”：

| provider | 探测 | 质量信号 |
| --- | --- | --- |
| Zerion | `GET /v1/chains` + Basic Auth | 成功率、延迟、HTTP 状态 |
| CoinGecko | `GET /api/v3/simple/price?ids=bitcoin&vs_currencies=usd` + demo key | 成功率、延迟、HTTP 状态、BTC/USD 价格 |
| Alchemy | `POST /v2/<key>`，`eth_getBlockByNumber` | 成功率、延迟、JSON-RPC error、块高与块年龄 |

指标设计：

- `provider_probe_success` / `provider_probe_http_status` / `provider_probe_json_valid`：最近一次探测的结论，按 `provider`、`probe` 打标签。
- `provider_probe_duration_seconds`（gauge）与 `provider_probe_latency_seconds_bucket`（histogram）：既要“最近一次多慢”，也要 P50/P95 趋势。
- `provider_probe_errors_total{reason}`：失败原因分类（`missing_api_key`、`timeout`、`auth_error`、`rate_limited`、`http_4xx`、`http_5xx`、`invalid_json`、`json_rpc_error` 等）。分类放在 exporter 内部，避免在 Prometheus 侧用状态码猜。
- `provider_api_key_configured`：Key 是否配置，和“网络失败”区分开；缺 Key 时探测不会发出请求，避免把配置错误误判成 provider 故障。
- `bitcoin_price_usd{provider,currency}`：CoinGecko BTC/USD 探测结果；成功探测过才有值，失败时保留最后一次价格，用 `provider_probe_last_success_timestamp_seconds` 判断新鲜度。
- Ethereum：`ethereum_block_height`、`ethereum_block_timestamp_seconds`、`ethereum_block_age_seconds`、`ethereum_block_height_last_change_timestamp_seconds`。块高停滞判断用 `time() - ..._last_change_timestamp_seconds > 60`；探测失败时保留最后一次成功值，用块年龄/最后变化时间识别“陈旧数据”，而不是把块高清零。

为什么不用现成 exporter：blackbox_exporter 只支持 HTTP GET 探活，无法 POST JSON-RPC，也不能解析 `result.number` 的 hex；json_exporter 能转 JSON，但 hex→int 和失败原因分类仍需额外脚本。标准库 exporter 单进程覆盖两类协议，按 provider 统一打标签，部署成本最低。

取舍：主动探活会消耗 provider 配额。CoinGecko 免费 Demo 层只有 10,000 次/月，30 秒一次约 86,400 次/月会超额，因此单独用 `COINGECKO_PROBE_INTERVAL_SECONDS=300`（约 8,640 次/月）；Zerion/Alchemy 额度足够，仍按 30 秒。生产要按各自配额调整间隔或只在关键时段探测；探测出口是 exporter 容器所在网络，与网关出口不一定是同一条链路，因此不能替代 `apisix_http_*` 和访问日志，二者互补。

## 6. 日志方案

### 6.1 结构化日志

`file-logger` 写 `/var/log/apisix/access.log`（容器内，compose 挂 named volume `apisix_logs`），每行一个 JSON：

```json
{
  "ts": "2026-12-02T22:54:17+08:00",
  "request_id": "7b1b0f0e-...",
  "provider": "zerion",
  "route": "zerion-read",
  "method": "GET",
  "uri": "/zerion/v1/wallets?limit=1",
  "status": 200,
  "upstream_status": "200",
  "upstream_addr": "172.18.0.5:8080",
  "client_ip": "192.168.65.1",
  "client_id": "demo",
  "request_time_s": "0.003",
  "upstream_time_s": "0.002",
  "request_length": 123,
  "bytes_sent": 456,
  "user_agent": "curl/8.10.1"
}
```

### 6.2 追踪与定位

- **单请求全生命周期**：`request_id` 从入口到响应始终存在，客户端可自带，APISIX 也会在响应头返回；拿 request_id 可在日志里检索整条链路。
- **错误定位**：`status` 是客户端看到的状态；`upstream_status` / `upstream_addr` / `upstream_time_s` 用来区分“provider 返回 5xx”与“网关连不上/超时”；`request_time_s` 与 `upstream_time_s` 的差值反映网关自身开销。
- **聚合分析**：JSON 字段可直接导入 Loki / Elasticsearch / ClickHouse，按 `provider`、`status`、`upstream_status` 分组。
- **错误类型**：当前按 HTTP 状态码区分（502 连接/协议错误、504 超时、503 熔断/凭据缺失、429 限流）。没有把错误类型做成独立字段，因为 APISIX 的 upstream 变量不会把“连接失败/超时/DNS”写进 `upstream_status`；如需更细粒度，可在 `onekey-auth` 或自定义 log 阶段补充 `ctx.var.upstream_connect_failure` 等变量。这是有意识的取舍，避免为了一个字段引入额外插件。

具体追踪流程（实现与查询细节见 [logging.md](logging.md)）：

1. **拿到 id**：调用方传 `x-onekey-request-id`（便于和自己的日志串联），或从响应头读回；`request-id` 插件保证“有则沿用、无则生成”，并写 `$apisix_request_id`。
2. **查网关日志**：Grafana Explore 或 LogQL API 执行 `{job="apisix"} | json | request_id="<id>"`。`request_id` 是 structured metadata，不是 label，不能写 `{request_id="..."}`；可以直接用 `{job="apisix"} | request_id="<id>"`（structured metadata 过滤），也可以 `| json` 后过滤，行过滤 `{job="apisix"} |= "<id>"` 始终可用。一行日志即可给出 `ts`、`provider`、`route`、`status`、`upstream_status`、`upstream_addr`、`request_time_s`、`upstream_time_s`、`bytes_sent`。
3. **判断责任方**：`upstream_status` 为空且 `status=503` 看响应体 `error`（`provider_unavailable` 熔断 / `credential_missing` 缺 Key）；`502/504` 看 `upstream_addr` 是否连不上或超时；`status` 与 `upstream_status` 同为 5xx 则是 provider 侧错误；`request_time_s - upstream_time_s` 是网关自身开销。
4. **横向聚合**：按 `client_id`、`provider`、`status` 做 `count_over_time`，把“单请求追踪”扩展到“谁在制造错误、错误集中在哪个 provider/时间段”。
5. **边界**：`x-onekey-request-id` 默认透传到 provider（proxy-rewrite 只删 connection 类 header），但 provider 不保证回传；因此它只能把“网关这一跳”与调用方串起来，跨 provider 的完整链路不承诺可追，除非 provider 侧也记录该 header。

### 6.3 脱敏与体积

- 日志格式不包含 `Authorization`、`x-cg-*` 等认证 header；`data-mask` 仍然配置为纵深防御：对 `authorization`、`x-cg-demo-api-key`、`x-cg-pro-api-key` 和 query 参数 `api_key` 做 `replace ***`。nginx error log 会带完整上游 URL，因此它通过 syslog 直接发给 Alloy、本地不落盘；Alloy 的 `stage.replace` 在入库前把 Alchemy 的 `/v2/<key>` 换成 `/v2/***`。nginx 默认 access log 关闭，APISIX 容器的 Docker stdout/stderr 不持久化，避免明文 Key 出现在其它本地日志里。
- 不记录请求/响应 Body（`include_req_body=false`、`include_resp_body=false`），避免大 Body 膨胀；APISIX 的 `file-logger` 本身也支持 `max_req_body_bytes` / `max_resp_body_bytes`，需要排查 5xx 时可只对错误请求开启并设置上限。
- Alchemy 的 Key 在**上游路径**中，日志记录的是客户端原始 `$request_uri`（不含 Key），不会泄露；`upstream_addr` 只有地址，不含路径。

### 6.4 日志外送

demo 用本地文件 + Loki/Alloy：`file-logger` 写 `apisix_logs` volume，Grafana Alloy 采集后写入 Loki，Grafana 里可直接查询（见 README「日志采集」）。生产建议：

- 用 Vector / Fluent Bit / Filebeat 采集 named volume，送到 Loki/ES/ClickHouse；
- 或直接换 `http-logger` / `kafka-logger` / `clickhouse-logger`，避免容器本地磁盘增长；
- 配置 rotation/retention；`file-logger` 是追加写，不会自动切割。

## 7. 稳定性方案

### 7.1 熔断

内置 `api-breaker` 按 **host + uri** 统计失败（key 是 `healthy-<host><uri>`）。Zerion 的钱包地址在路径里，每个地址都是独立 URI：provider 整体变慢时，失败会被拆成很多份 1～2 次的小计数，永远到不了阈值；慢但最终返回 200 的请求也完全不计入。因此改为自研插件 `apisix/plugins/onekey-breaker.lua`，按 **provider** 聚合状态。

- 计数键只有 provider（`zerion` / `coingecko` / `alchemy`），同 provider 的读、写路由共享一个熔断器；不同 provider 互不影响。
- 失败判定：HTTP `>=500`（含 500/502/503/504），或状态码在 `unhealthy_statuses` 中，或 `upstream_response_time > slow_latency`（默认 2s，慢 200 也算失败）。
- 只有真正打到上游的请求才计数：`onekey-breaker` 用 `ctx.var.upstream_addr` 过滤本地响应，APISIX 自己产生的 429、缺少 Key 的 503、熔断自身的 503、cache 命中都不计入。
- 触发：`window_sec`（60s）内累计 `failures`（5）次失败即打开；窗口外的旧失败自动过期。
- 打开期间直接返回 `503`，不再打到上游，body：

```json
{"error":{"code":"provider_unavailable","message":"circuit open after repeated upstream failures","provider":"zerion"}}
```

响应头带 `Retry-After`（当前熔断剩余秒数）和 `x-onekey-degraded: true`，调用方可以据此退避或切备用源。
- 恢复：`breaker_sec` 到期后进入 half-open，只放 **一个** 探针请求；探针成功即关闭熔断，失败则重新打开并把熔断时长翻倍。
- 熔断时长从 `breaker_sec` 开始按连续打开次数翻倍，上限 `max_breaker_sec`。仓库默认配置里两者相等（Zerion/Alchemy 60s、CoinGecko 120s），所以表现为固定时长；把 `max_breaker_sec` 调大即可启用指数退避。
- 状态存在 APISIX 单节点的共享字典 `onekey-breaker`（`nginx_config.http.custom_lua_shared_dict`），**不跨节点共享**。多节点部署时每个节点独立熔断；如需全局熔断，需要把状态放到 Redis 或依赖外部 service mesh。

### 7.2 限流

每个 service 两条 `limit-count` 规则（Redis 计数、固定窗口 60s）：

| 范围 | Key | Zerion / Alchemy | CoinGecko 读 | CoinGecko 写 |
| --- | --- | --- | --- | --- |
| 调用方 | `$remote_addr $http_x_onekey_client_id` | 60/min | — | — |
| IP | `$remote_addr` | 120/min | 30/min | 10/min |
| 节点 | `$server_addr` | — | 80/min | 15/min |

另外 `limit-conn` 限制并发连接：全局 `$server_addr` 100、单 IP 30（CoinGecko 为 20），`burst` 允许短时突发，超出返回 429。

- `policy=redis`：多节点共享计数，满足分布式限流；Redis 不可用时 `allow_degradation=true` 放行（可用性优先，生产可按 SLA 改成 `false` 快速失败）。
- 响应带 `X-1-RateLimit-*`、`X-2-RateLimit-*` 等配额 header，方便客户端自适应。
- 限流维度是“每 service”，不同 provider 之间不共享配额。

### 7.3 重试与幂等

见 4.1：只有读路由 `retries=1`，写路由和 Alchemy `retries=0`。`retry_timeout=10` 防止重试把请求拖过上游超时。对于必须重试的写请求，建议调用方带业务幂等键，由 provider 侧去重。

### 7.4 健康检查与摘除

见 4.3。节点不健康时，roundrobin 会跳过该节点；只有一个节点时请求会快速失败，由 `onekey-breaker`/upstream health check 转成 503，而不是让客户端一直等超时。

### 7.5 优雅降级

- provider 故障：熔断返回结构化 503 + `Retry-After`，保护后端不被重试风暴打垮；
- 凭据缺失：`onekey-auth` 返回 503 `credential_missing`，并在 error log 打印 provider/request_id，避免把空 Key 发出去；
- Redis 故障：限流降级放行；
- 未实现“stale cache 降级”（把上次成功的 GET 响应在熔断期间返回）。这是可选加分项，当前 `proxy-cache` 只缓存正常响应；如要做，可以新增一个 `onekey-degrade` 插件在 `body_filter` 阶段缓存成功 GET，在 `access` 阶段检测熔断后返回缓存并加 `x-onekey-degraded: true`。

## 8. 配置与热更新

- 配置中心是 etcd；`apisix-init` 容器只在首次启动时通过 Admin API 顺序 PUT upstream → service → route，避免引用不存在的 service/upstream。
- 运行期修改路由或插件：直接 PUT Admin API，etcd watch 后 APISIX 热更新，无需 reload。
- `docker compose up -d --force-recreate apisix-init` 可重新应用仓库中的声明式配置。
- standalone 模式（不依赖 etcd）也能跑，但配置变更需要 reload；demo 选择 etcd 以展示热更新能力。

## 9. 部署与生产化

### 9.1 拓扑

`docker-compose.yml` 包含：

| 服务 | 作用 |
| --- | --- |
| `etcd` | APISIX 配置中心 |
| `redis` | 分布式限流计数 |
| `apisix` | 网关，容器暴露 9080/9180/9091；线上测试环境入口 `https://apisix-sg.starbugs.net`（前置 nginx 终止 TLS，HTTP 301 到 HTTPS）；真实线上是 CDN → LB → APISIX 集群，见 [deployment.md](deployment.md) |
| `apisix-init` | 一次性配置加载 |
| `prometheus` | 指标采集 |
| `grafana` | Dashboard |
| `loki` | 日志存储与查询 |
| `alloy` | 采集 `/var/log/apisix/access.log`，并接收 nginx error syslog（UDP :1514），脱敏后写入 Loki |
| `provider-quality` | 主动探活三家 provider，输出质量指标（默认注释关闭，手动启用） |

### 9.2 镜像

`Dockerfile` 基于 `apache/apisix:3.21.0-debian`，只做这几件事：覆盖 `config.yaml`、放入 `onekey-auth.lua` 和 `onekey-breaker.lua`、创建 `/var/log/apisix` 并预置空 `access.log`、授权给 `apisix` 用户。预置 `access.log` 是为了让 Docker 在初始化 named volume 时把它复制进去，Alloy 用静态 tail；nginx error log 已改为 syslog 发给 Alloy，不再创建本地 `error.log`。没有重新编译 OpenResty，构建快、可复现。

### 9.3 生产清单

- **Admin API**：compose 为了 demo 暴露 `9180` 且 `allow_admin: 0.0.0.0/0`；生产必须只允许运维网段/内网，并换掉 `onekey-admin-key-change-me`。
- **TLS**：线上测试环境在前置 nginx（`apisix-sg.starbugs.net`）终止 TLS，HTTP 自动 301 到 HTTPS；容器内 APISIX 仍只监听 9080，不对公网直接暴露。真实线上是 CDN → LB → APISIX 集群，TLS 在 CDN 终止，LB 到 APISIX 走内网 9080，注意事项见 [deployment.md](deployment.md)。provider 侧当前已用 HTTPS（`scheme: https`）。
- **密钥**：环境变量适合 demo；生产用 KMS/Vault/secret manager，至少在部署系统里做注入，不要把 `.env` 提交。Key 轮换需要重建/重启容器（`os.getenv` 在 worker 启动时读取）。如果要求不重启轮换，可改为从 APISIX secret provider 或外部配置中心读取。
- **多节点**：APISIX 无状态，可水平扩容；共享 etcd/Redis/Prometheus。注意 `onekey-breaker` 的熔断状态是单节点的，需要全局熔断时另做设计。
- **日志**：`file-logger` 写本地文件，生产必须配采集和 rotation，或改用 remote logger。
- **资源**：给 APISIX 配 CPU/内存 limit；`worker_processes` 默认 auto，按核数调整；Redis 配持久化/HA。
- **监控**：Prometheus 加 retention 和远程存储；Grafana 关匿名 Admin，接入统一认证。
- **缓存**：`proxy-cache` 使用磁盘缓存，注意磁盘容量和 `/tmp` 清理；CoinGecko 价格类接口要按业务可接受的新鲜度设置 `cache_ttl`。

## 10. 测试与压测

### 10.1 功能测试

`tests/smoke.sh` 共 43 项，覆盖：

- 三个 provider 的凭据注入、前缀剥离、query 保留；
- 客户端 `x-onekey-request-id` 透传、响应头返回；
- 自定义 header 透传，`Connection` / `Proxy-Connection` / `Keep-Alive` 不转发；
- GET/POST/PUT/PATCH/DELETE/OPTIONS 全方法透传；
- 未知前缀 404；
- 分布式限流：同一 client id 第 61 个请求 429；
- 熔断：同一 provider 下 5 个不同 URI 的 500 后，第 6 个请求 503，body 为 `provider_unavailable`；
- Prometheus 暴露 status/latency/connections/upstream health 指标。

测试使用 `tests/mock/` 的 nginx 回显 upstream，不依赖真实 Key。运行方式见 README。

### 10.2 压测

`tests/load.sh` 会临时把 `zerion-read` 的限流阈值调高（否则 60/min 会把绝大多数请求变成 429），用 `ab -k` 打 5000 请求、并发 50，结束后把 `limit-count` / `limit-conn` 恢复原值。恢复挂在 `EXIT` trap 上，压测中途失败或被中断也会回滚。

本机结果（12 核 macOS + Docker Desktop，APISIX 单容器，mock upstream 同机）：

```
Complete requests:      5000
Failed requests:        0
Requests per second:    21047.23
Time per request:       2.376 ms (mean)
  95%                    5 ms
  99%                    10 ms
```

该数字只代表网关转发 + 插件链路开销；真实 provider 的 RTT、配额和限流会主导生产延迟。

## 11. 已知限制与后续工作

1. **熔断状态不跨节点**：`onekey-breaker` 用本地共享字典；多节点需要 Redis/外部熔断。
2. **stale-cache 降级未实现**：当前只有熔断 503；可选 `onekey-degrade` 插件。
3. **Body 转换未启用**：`body-transformer` 需要为每个接口写模板；当前需求没有明确的字段映射，强行开启会增加维护成本。需要时在 service 上按接口配置 `request.template` / `response.template`。
4. **Key 轮换需重启**：环境变量在 worker 启动时读取；生产可接 secret provider 做运行时刷新。
5. **错误类型粒度**：日志用 HTTP 状态 + upstream 状态区分，未单独区分 DNS/连接/超时；可按 6.2 的方式扩展。
6. **文件日志**：需要外部采集/切割，否则 volume 会增长。
7. **主动探活依赖出口与配额**：`provider-quality` 从 exporter 容器出网，和网关出口不一定同链路；默认 30 秒一次、三家 3 个请求，会消耗 provider 配额，生产需按套餐调整间隔。没有 Key 时只记录 `missing_api_key`，不会发出真实请求。
8. **探活失败保留旧值**：块高/延迟等 gauge 在探测失败时保留最后一次成功值，必须结合 `ethereum_block_age_seconds`、`ethereum_block_height_last_change_timestamp_seconds`、`provider_probe_last_success_timestamp_seconds` 判断数据是否陈旧，单看 `ethereum_block_height` 会误判。
9. **Grafana provisioning 目录**：仓库里原先同时存在 `grafana/provisioning/dashboards/dashboards.yml` 与 `onekey.yml` 两个 provider，指向同一目录，导致同 UID Dashboard 重复导入、新 Dashboard 无法保存；已删除重复文件 `dashboards.yml`，只保留 `onekey.yml`。

## 12. 关键实现细节（踩坑记录）

1. **`ngx.req.set_uri` 不够**：APISIX 上游请求行读取 `ctx.var.upstream_uri`，而 service 上的 `proxy-rewrite` 在 rewrite 阶段会用缓存的 `ctx.var.uri` 重算并覆盖。只调用 `ngx.req.set_uri` 时，mock 仍收到原路径 `/zerion/v1/wallets`。修复：`onekey-auth` 同时写 `ctx.var.uri` 和 `ctx.var.upstream_uri`，再调用 `ngx.req.set_uri`。
2. **插件清单位置**：自定义插件必须放在 `config.yaml` 的顶层 `plugins:`，放到 `apisix.plugins` 不生效，Admin API 会报 `unknown plugin [onekey-auth]`。
3. **upstream checks 必须有 active**：只配 `passive` 会被 schema 拒绝（`object matches none of the required: ["active"] or ["active","passive"]`）；每个 upstream 都补了 active 探活。
4. **熔断状态会跨测试残留**：`onekey-breaker` 按 provider 存共享字典，一旦打开，同 provider 的读/写路由都会 503；smoke 把限流测试放在熔断测试之前，并用不同 URI 制造失败。
5. **限流测试会打满 per-IP 配额**：65 次限流测试会消耗 per-IP 的 120/min 配额，所以 smoke 把它放在熔断测试之前；短时间内重复运行要等 60 秒窗口。
6. **CoinGecko 403 与 `X-Forwarded-Host`**：APISIX 默认把网关侧的 `X-Forwarded-Host` 转发给上游；CoinGecko 的 Cloudflare 对 `Host` 与 `X-Forwarded-Host` 不一致的请求直接返回 403（空 HTML、带 `cf-ray`、没有业务层 `x-runtime`），而直连不带这个头时正常。修复：`coingecko-read.json` / `coingecko-write.json` 的 `proxy-rewrite.headers.remove` 删除 `X-Forwarded-Host`，并由 smoke 断言它不会到达 mock upstream。
