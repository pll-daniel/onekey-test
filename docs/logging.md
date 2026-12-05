# 日志与请求追踪实现

本文说明“能够追踪单个请求的完整生命周期”这一需求的落地方式：APISIX 的结构化访问日志 + `request-id` 关联 ID + Grafana Alloy + Loki。

- APISIX 日志配置：`apisix/init/services/*.json`（`request-id`、`file-logger`）
- 采集与解析：`alloy/config.alloy`
- 存储与保留：`loki/loki-config.yml`
- 线上测试环境网关入口：`https://apisix-sg.starbugs.net`（HTTP 自动 301 到 HTTPS）
- 查询入口：线上测试环境 Grafana（https://grafana-sg.starbugs.net）；本地 compose 为 http://localhost:3000，或 Loki API http://localhost:3100

> 这不是 OpenTelemetry 那种跨服务 span 链路。上游是第三方 provider，无法埋点，因此一次请求在网关上只产生**一行 JSON 日志**，用 `request_id` 把客户端、网关、上游三跳关联起来。

## 1. 需求映射

题目日志要求（`OPENRESTY_PROXY_TASK.md`）：

| 要求 | 实现 |
| --- | --- |
| 输出结构化日志 | `file-logger` 每请求一行 JSON |
| 追踪单个请求的完整生命周期 | `request_id` + 入口/路由/上游/耗时/响应字段 |
| 快速定位错误和异常 | `status`、`upstream_status`、`provider`、`route`、`request_id`；错误码语义见 README |
| 按 Provider、状态码、错误类型分析 | Loki label：`provider`、`status`；P99 等指标另走 Prometheus |
| 敏感信息脱敏 | 不记录 API Key、不记录请求/响应 body；Alchemy Key 只在上游 URI；nginx error_log 不落本地盘，Alloy 入库前再把 `/v2/<key>` 换成 `***` |
| 避免大 Body 导致日志膨胀 | 只记录 `request_length` / `bytes_sent`，不落 body |

## 2. 数据流

```text
客户端请求
  │
  ▼
APISIX
  ├── request-id   生成/沿用 x-onekey-request-id
  ├── onekey-auth  注入 provider 凭据（详见 auth.md）
  ├── file-logger  请求结束写 /var/log/apisix/access.log（JSON Lines）
  └── nginx error_log  → syslog UDP → alloy:1514（本地不落盘）
  │
  ▼
/var/log/apisix/access.log（Docker named volume apisix_logs）
  │  Alloy 只读挂载
  ▼
Grafana Alloy
  ├── loki.source.file       tail access.log
  ├── loki.process           解析 JSON、设置时间戳、打 label、放 structured metadata
  ├── loki.source.syslog     UDP :1514，按 RFC3164 解析 nginx error log
  ├── loki.process           error log 先脱敏，再只加来源 label
  └── loki.write             推送 http://loki:3100/loki/api/v1/push
  │
  ▼
Loki（tsdb + filesystem，保留 168h）
  │
  ▼
Grafana Explore / Loki API
```

`apisix/config.yaml` 的 `nginx_config.error_log` 不再写本地文件，而是 `syslog:server=alloy:1514,tag=apisix`，`error_log_level: error` 过滤掉健康检查的 warn 噪音。原因：nginx 的 `error_log` 不支持写文件前做正则脱敏，落盘会留下明文 Alchemy Key；改为 syslog 后本地没有 error.log，只有 Alloy 内存里的 UDP 消息，Alloy 脱敏后才写入 Loki。`nginx_config.http.enable_access_log: false` 关闭 nginx 默认 access log，因为它的 upstream URL 同样含 Key；结构化 `file-logger` 日志不受影响。APISIX 容器的 Docker logging driver 设为 `none`，避免 nginx stderr 兜底输出把 Key 写进 Docker json-file；旧 `apisix_logs` volume 里的 `error.log` 会在容器启动命令里删除。

## 3. `request-id`：关联 ID 的生成与传递

每个 service 都启用 `request-id`（如 `apisix/init/services/zerion-read.json:6-10`）：

```json
"request-id": {
  "header_name": "x-onekey-request-id",
  "include_in_response": true,
  "algorithm": "uuid"
}
```

行为：

1. 客户端带了 `x-onekey-request-id` → 原样沿用；
2. 没带 → 生成 UUIDv4；
3. 写入 `$apisix_request_id`；
4. 注入上游请求头，方便上游日志与网关对齐；
5. 通过响应头 `x-onekey-request-id` 回带，客户端可直接拿到本次请求 ID。

`onekey-auth` 还会再设置一次同名 header（`onekey-auth.lua:153`），保证它存在；`onekey-auth` 的报错日志也带 `request_id=`，缺 Key 时也能定位。

> `request_id` 只是关联 ID，不是安全凭据：客户端可以自带任意值，可能重复或伪造。需要防伪时应由网关生成并忽略客户端输入。

## 4. 访问日志格式

`file-logger` 配置在 5 个 service JSON 中（如 `zerion-read.json:131-149`）：

```json
"file-logger": {
  "path": "/var/log/apisix/access.log",
  "include_req_body": false,
  "include_resp_body": false,
  "log_format": {
    "ts": "$time_iso8601",
    "request_id": "$apisix_request_id",
    "provider": "$onekey_provider",
    "route": "$route_id",
    "method": "$request_method",
    "uri": "$request_uri",
    "status": "$status",
    "upstream_status": "$upstream_status",
    "upstream_addr": "$upstream_addr",
    "client_ip": "$remote_addr",
    "client_id": "$http_x_onekey_client_id",
    "request_time_s": "$request_time",
    "upstream_time_s": "$upstream_response_time",
    "request_length": "$request_length",
    "bytes_sent": "$body_bytes_sent",
    "user_agent": "$http_user_agent"
  }
}
```

`include_req_body` / `include_resp_body` 为 false：只记录大小，不落 body，避免大响应把日志撑爆。

字段对应请求生命周期的位置：

| 字段 | 含义 | 生命周期阶段 |
| --- | --- | --- |
| `ts` | 请求完成时间（带时区 RFC3339） | 结束 |
| `request_id` | 关联 ID | 全程 |
| `client_ip` / `client_id` | 调用方 IP / 业务方 ID | 入口 |
| `method` / `uri` | 客户端请求方法与原始 URI（含 query） | 入口 |
| `route` | 命中的 APISIX route id | 路由 |
| `provider` | `onekey-auth` 标记的 provider（`$onekey_provider`） | 认证注入 |
| `upstream_addr` | 实际连接的上游地址（IP:port） | 上游调用 |
| `upstream_status` / `upstream_time_s` | 上游状态码与耗时 | 上游响应 |
| `status` / `request_time_s` | 网关返回客户端的状态码与总耗时 | 响应 |
| `request_time_s - upstream_time_s` | 网关自身开销（插件、排队、重试等） | 网关处理 |
| `request_length` / `bytes_sent` | 请求/响应字节数 | 流量 |
| `user_agent` | 客户端 UA | 入口 |

### 示例日志行

一次通过网关的 Alchemy 请求（ID 由客户端显式传入）：

```bash
curl -s -H 'x-onekey-client-id: demo' \
     -H 'x-onekey-request-id: lifecycle-demo-1796282459' \
     -H 'Content-Type: application/json' \
     -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
     https://apisix-sg.starbugs.net/alchemy/   # 本地 compose 改为 http://127.0.0.1:9080/alchemy/
```

响应头：

```text
x-onekey-request-id: lifecycle-demo-1796282459
```

`access.log` 对应行（节选）：

```json
{
  "ts": "2026-12-03T07:21:00+00:00",
  "request_id": "lifecycle-demo-1796282459",
  "provider": "alchemy",
  "route": "alchemy",
  "method": "POST",
  "uri": "/alchemy/",
  "status": 200,
  "upstream_status": "200",
  "upstream_addr": "15.204.108.218:443",
  "client_ip": "192.168.65.1",
  "client_id": "demo",
  "request_time_s": 1.075,
  "upstream_time_s": 1.057",
  "bytes_sent": "45"
}
```

从这一行可以还原：

- 谁发起：`192.168.65.1`，client id `demo`；
- 请求了什么：`POST /alchemy/`；
- 命中哪条路由：`alchemy`；
- 注入了哪家凭据：`alchemy`；
- 打到哪：`15.204.108.218:443`；
- 上游结果：200，耗时 1.057s；
- 网关总耗时 1.075s，网关自身开销约 18ms；
- 响应大小 45 bytes。

## 5. Alloy 解析与打标

`alloy/config.alloy` 的 `loki.process "apisix"` 分三步：

### 5.1 解析 JSON

```hcl
stage.json {
  expressions = {
    ts         = "ts"
    request_id = "request_id"
    provider   = "provider"
    route      = "route"
    method     = "method"
    status     = "status"
    client_id  = "client_id"
  }
}
```

### 5.2 用日志时间而非采集时间

```hcl
stage.timestamp {
  source = "ts"
  format = "RFC3339"
}
```

避免补采/延迟导致时间错位；日志里的 `$time_iso8601` 带时区，Loki 会统一成 UTC 纳秒。

### 5.3 label 与 structured metadata

```hcl
stage.labels {
  values = {
    provider  = ""
    route     = ""
    method    = ""
    status    = ""
    client_id = ""
  }
}

stage.structured_metadata {
  values = {
    request_id = ""
  }
}
```

- **label** 进入 Loki 索引，适合低基数、最常用的过滤维度：`provider`、`route`、`method`、`status`、`client_id`；
- **structured metadata** 可过滤但不进索引，适合 `request_id` 这种高基数字段，避免 label 基数爆炸；
- `uri`、`client_ip`、`user_agent` 等高基数字段不做 label，查询时用 `| json` 解析即可。

### 5.4 APISIX error log（纯文本）

`apisix/config.yaml` 把 nginx 自身的 error log 发到 `syslog:server=alloy:1514`；Alloy 用 `loki.source.syslog "apisix_error"` 监听 UDP 1514，并显式指定 `syslog_format = "rfc3164"`（nginx 输出 BSD syslog，不是 RFC5424）。`loki.process "apisix_error"` 先用 `stage.replace` 把上游 URL 里的 Alchemy key（`/v2/<key>`）替换成 `/v2/***`，再只加 `job=apisix`、`log_type=error` 两个静态 label，不解析文本，避免 Lua 堆栈等非标准行被丢。查询：

```logql
{job="apisix", log_type="error"} |= "request_id"
```

nginx error 行的 `request_id` 与 access log 的 `request_id` 相同，可以用 `x-onekey-request-id` 把两边的超时/插件报错和请求记录串起来。

## 6. Loki 存储与保留

`loki/loki-config.yml` 关键配置：

| 配置 | 值 | 说明 |
| --- | --- | --- |
| `auth_enabled` | `false` | 本地 demo 无多租户 |
| `schema_config` | tsdb v13，2024-04-01 起 | 当前 Loki 3.x 推荐 schema |
| `allow_structured_metadata` | `true` | Alloy 用 structured metadata 放 `request_id` |
| `retention_period` | `168h` | 保留 7 天 |
| `compactor.retention_enabled` | `true` | 由 compactor 删除过期数据 |
| `delete_request_store` | `filesystem` | 文件存储必须显式指定 |

数据落在 `loki_data` volume（`/loki/chunks`）。生产环境应改为对象存储 + 分布式部署，并单独规划 index/retention。

## 7. 查看方式

### 7.1 原始日志（最快）

```bash
# 按 request id 过滤
docker compose exec apisix grep 'lifecycle-demo-1796282459' /var/log/apisix/access.log

# 实时跟踪
docker compose exec apisix tail -f /var/log/apisix/access.log
```

### 7.2 Grafana Explore

1. 打开线上测试环境 https://grafana-sg.starbugs.net（本地 compose 用 http://localhost:3000）→ **Explore**；
2. 数据源选 **Loki**；
3. 查询：

```logql
{job="apisix"} | json | request_id="lifecycle-demo-1796282459"
```

展开日志行即可看到全部字段；`request_id` 显示在 structured metadata 区域。

> `request_id` 不是 label，**不能**写 `{request_id="..."}`。如果 structured metadata 过滤不生效，用行过滤 `{job="apisix"} |= "lifecycle-demo-1796282459"` 一定可以。

### 7.3 Loki API

```bash
curl -sG http://localhost:3100/loki/api/v1/query_range \
  --data-urlencode 'query={job="apisix"} | json | request_id="lifecycle-demo-1796282459"' \
  --data-urlencode 'limit=20'
```

Alloy 推送有约 1–2 秒延迟，刚发出的请求可能查不到，稍等再查。

### 7.4 常用查询

```logql
# 某个调用方的所有 5xx
{job="apisix"} | json | client_id="demo" | status >= 500

# 按 provider 统计 5xx 日志条数
sum by (provider) (
  count_over_time({job="apisix"} | json | status >= 500 [5m])
)

# 某个 provider 的慢请求
{job="apisix"} | json | provider="alchemy" | request_time_s > 2

# 所有 504（上游超时/不可达）
{job="apisix"} | json | status = 504
```

## 8. 错误定位

| 现象 | 日志线索 |
| --- | --- |
| 上游超时/不可达 → 504 | `status=504`，`upstream_status` 为空，`request_time_s≈6s` |
| Key 无效 → 401/403 | `upstream_status=401/403`，`provider` 指向对应上游 |
| provider 限流 → 429 | `upstream_status=429` |
| APISIX 本地限流 → 429 | `status=429`，无 `upstream_status`（请求未到上游） |
| 熔断打开 → 503 | `status=503`，响应头 `x-onekey-degraded: true`，`provider_unavailable` |
| 缺 Key → 503 | `status=503`，body `credential_missing`，`onekey-auth` 错误日志带 `request_id=` |
| 路由不存在 → 404 | 无 `file-logger` 行（插件挂在 service 上，未匹配 service 不记录） |

## 9. 敏感信息与限制

### 9.1 脱敏

- 不记录 API Key：Zerion/CoinGecko 的 Key 只在请求 header 中；Alchemy 的 Key 只拼进**上游 URI**，`uri` 字段记录的是客户端原始路径 `/alchemy/...`；nginx error log 的 upstream 报错会带完整上游 URL，所以 error_log 通过 syslog 直接发给 Alloy、不在本地落盘，Alloy 入库前用 `stage.replace` 把 `/v2/<key>` 换成 `/v2/***`；
- nginx 默认 access log 已关闭（`enable_access_log: false`），APISIX 容器的 Docker stdout/stderr 也不持久化（`logging.driver: none`），避免这两处再次出现明文上游 URL；
- 不记录请求/响应 body（`include_req_body` / `include_resp_body` 为 false），只记录 `request_length` / `bytes_sent`；
- `uri` 会记录客户端 query string，如果 query 里带敏感参数，需要在客户端避免或额外脱敏；
- `client_id` 来自客户端 header，可伪造，仅用于维度分析，不做鉴权。

### 9.2 限制

- **只记录命中 service 的请求**：未匹配任何 route 的 404 不会产生访问日志；
- **单行日志，不是分布式 tracing**：没有 span/child span；上游 provider 无法埋点，`request_id` 仅保证网关把同一 ID 发给上游；
- **保留 7 天**：`retention_period: 168h`，更早的数据会被 compactor 删除；
- **单节点 Alloy/Loki**：本地 demo 配置，生产需要高可用与对象存储；
- **日志磁盘**：`apisix_logs` 与 `loki_data` 都是 named volume，长期运行需关注磁盘用量。

## 10. 验证清单

```bash
# 1. 发请求并拿到 request id
curl -i -H 'x-onekey-request-id: trace-demo-123' \
     -H 'x-onekey-client-id: demo' \
     'https://apisix-sg.starbugs.net/zerion/v1/chains/'

# 2. 原始日志
docker compose exec apisix grep 'trace-demo-123' /var/log/apisix/access.log

# 3. Loki 查询
curl -sG http://localhost:3100/loki/api/v1/query_range \
  --data-urlencode 'query={job="apisix"} | json | request_id="trace-demo-123"' \
  --data-urlencode 'limit=20'

# 4. 采集管道健康
curl -s http://localhost:3100/ready
curl -s http://localhost:12345/-/ready
```

预期：响应头回带 `x-onekey-request-id`；`access.log` 有对应行；Loki 查询返回同一 `request_id`；`status`、`provider`、`upstream_status`、`request_time_s` 等字段完整。
