# OneKey API Gateway

面向第三方 API 的代理网关：统一入口、集中管理凭据、限流、熔断、健康检查、可观测性和结构化日志。

实现基于 **Apache APISIX 3.21**（底层就是 OpenResty + Lua）。路由、限流、熔断、健康检查、指标、日志等能力使用 APISIX 经过生产验证的插件；只有 provider 特有的凭据注入/路径改写由一个约 60 行的自研 Lua 插件 `onekey-auth` 完成。完整设计取舍见 [DESIGN.md](DESIGN.md)。

## 特性

- **三个 provider 统一入口**：`/zerion/*`、`/coingecko/*`、`/alchemy/*`
- **凭据不落配置**：API Key 只从容器环境变量读取，运行时不写入路由 JSON、日志
- **全方法支持**：读接口与写接口拆路由，写请求不自动重试，避免重复提交
- **稳定性**：超时、幂等重试、熔断、多维度限流、连接数限制、主被动健康检查
- **可观测性**：Prometheus 指标 + 12 面板 Grafana Dashboard + 单行 JSON 访问日志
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
                     ├─ api-breaker     熔断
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
| `http://127.0.0.1:9080` | 网关入口 |
| `http://127.0.0.1:9180` | APISIX Admin API（demo 用，生产必须限制） |
| `http://127.0.0.1:9091/apisix/prometheus/metrics` | Prometheus 指标 |
| `http://127.0.0.1:9090` | Prometheus UI |
| `http://127.0.0.1:3000` | Grafana，已自动加载 “OneKey API Gateway” Dashboard |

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

```bash
# Zerion
curl -H 'x-onekey-client-id: demo' \
     http://127.0.0.1:9080/zerion/v1/wallets

# CoinGecko
curl -H 'x-onekey-client-id: demo' \
     http://127.0.0.1:9080/coingecko/ping

# Alchemy（JSON-RPC）
curl -X POST -H 'Content-Type: application/json' \
     -H 'x-onekey-client-id: demo' \
     -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
     http://127.0.0.1:9080/alchemy/
```

- 所有常见 HTTP 方法都支持：GET/HEAD 走读路由，POST/PUT/PATCH/DELETE/OPTIONS 走写路由；Alchemy 不限定方法。
- `x-onekey-client-id` 可选，用于把限流维度细分到调用方；不传则只按 IP 限流。
- 网关一定会在响应里返回 `x-onekey-request-id`；客户端自带同名 header 会被保留。
- 客户端请求中的 `Host`、`Connection`、`Proxy-Connection`、`Keep-Alive` 不会转发给 provider，其他 header 原样保留。

## 限流与稳定性

| 范围 | Zerion / Alchemy | CoinGecko 读 | CoinGecko 写 |
| --- | --- | --- | --- |
| 每调用方（IP + client id） | 60/min | — | — |
| 每 IP | 120/min | 30/min | 10/min |
| 每节点（`$server_addr`） | — | 80/min | 15/min |
| 单 IP 并发连接 | 30 | 20 | 20 |

- 限流计数存 Redis，多节点共享；Redis 不可用时按 `allow_degradation=true` 放行。
- 同一 `host + uri` 连续 5 次 5xx 后熔断，返回 `503`、`Retry-After` 和 `x-onekey-degraded: true`；连续 3 次成功后恢复。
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
- API Key 不进入日志；`data-mask` 对 `authorization`、`x-cg-*`、query `api_key` 做 `***` 脱敏。请求/响应 Body 默认不记录，避免大 Body 膨胀。

## 测试

测试不需要真实 API Key：mock upstream 会回显收到的路径和 header。`.env` 里只要有非空值即可，用 `test-*` 也可以。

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

- `tests/smoke.sh`：**42 passed, 0 failed**
- `tests/load.sh`（5000 请求、并发 50、keep-alive）：**21,047 req/s，0 failed，P95 5 ms，P99 10 ms**

压测只衡量网关转发与插件链路开销；真实 provider 的 RTT、配额和限流不包含在内。

## 目录

```
apisix/
  config.yaml                  APISIX 主配置（插件开关、etcd、Admin API、Prometheus）
  plugins/onekey-auth.lua      自研 Lua 插件：凭据注入 + 路径改写
  init/
    init.sh                   用 Admin API 顺序加载配置
    upstreams/                5 个 upstream：provider × 读写拆分
    services/                 5 个 service：插件策略
    routes/                   5 个 route：前缀路由
grafana/
  dashboards/                 Dashboard JSON
  provisioning/               数据源与 Dashboard 自动加载
prometheus/prometheus.yml     scrape 配置
tests/
  smoke.sh                    功能与稳定性冒烟
  load.sh                     ApacheBench 压测
  mock/                       回显 upstream 与切换脚本
reports/
  smoke-test.txt              最近一次功能测试原始输出
  load-test.txt               最近一次压测原始输出
Dockerfile / docker-compose.yml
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
- 多节点部署时注意 `api-breaker` 状态是单节点的，全局熔断需另做设计；
- 日志外送（Vector/Fluent Bit/Loki/ES）并配置 rotation；
- 限流 Redis、etcd、Prometheus 做持久化/高可用；
- Grafana 关闭匿名 Admin，接入统一认证。

更完整的架构、监控、日志、稳定性与生产化说明见 [DESIGN.md](DESIGN.md)。
