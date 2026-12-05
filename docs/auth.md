# Provider 认证注入实现

本文说明网关如何替客户端注入三家第三方 provider 的凭据，以及为什么采用自研 Lua 插件而不是 APISIX 内置的 header/URI 改写。

- 插件：`apisix/plugins/onekey-auth.lua`
- 配置：`apisix/init/services/*.json`、`docker-compose.yml`
- 路由：`apisix/init/routes/*.json`
- 上游：`apisix/init/upstreams/*.json`

> 注意：这里的“认证”指**网关 → provider 的凭据注入**（题目 1.1 的要求）。网关本身**没有**做客户端身份认证，`x-onekey-client-id` 只是限流维度和日志字段，不是安全凭据。

## 1. 需求映射

题目要求：

| 路径前缀 | 目标服务 | 认证方式 |
| --- | --- | --- |
| `/zerion/*` | `https://api.zerion.io/*` | Basic Auth（API Key 作为用户名） |
| `/coingecko/*` | `https://api.coingecko.com/*` | Header 传递 API Key |
| `/alchemy/*` | `https://eth-mainnet.g.alchemy.com/*` | API Key 拼接在 URL 路径 |

实现结果：

| Provider | 客户端请求 | 网关发往上游的请求 | 认证信息 |
| --- | --- | --- | --- |
| Zerion | `GET /zerion/v1/chains` | `GET https://api.zerion.io/v1/chains` | `Authorization: Basic base64(<key>:)` |
| CoinGecko | `GET /coingecko/simple/price?ids=bitcoin&vs_currencies=usd` | `GET https://api.coingecko.com/api/v3/simple/price?...` | `x-cg-demo-api-key: <key>` |
| Alchemy | `POST /alchemy/` | `POST https://eth-mainnet.g.alchemy.com/v2/<key>/` | Key 在 URL 路径中 |

三家 Key 都只来自容器环境变量，不写进 etcd、路由 JSON 或日志。

## 2. 请求链路与插件顺序

以 Zerion 读请求为例：

```text
客户端
  │  GET /zerion/v1/chains
  ▼
APISIX route: zerion-read（uri=/zerion/*，methods=[GET]）
  ▼
service: zerion-read
  ├── request-id      （priority 12015）生成/沿用 x-onekey-request-id
  ├── onekey-auth     （priority 11999）剥前缀、注入 provider 凭据、改写上游 URI
  ├── proxy-rewrite   （priority 1008）删除 hop-by-hop header
  ├── limit-count / limit-conn
  ├── onekey-breaker （priority 1006）按 provider 统计 5xx/慢请求，打开时直接 503
  └── file-logger     请求结束后写 access.log
  ▼
upstream: zerion-read（api.zerion.io:443，pass_host=rewrite）
```

同一 rewrite 阶段内，APISIX 按 `priority` 从高到低执行：

1. `request-id`（12015）先写 `x-onekey-request-id`；
2. `onekey-auth`（11999）读取该 header，改写 `ctx.var.uri` / `ctx.var.upstream_uri`；
3. `proxy-rewrite`（1008）最后执行，会基于 `ctx.var.uri` 重新计算 `upstream_uri`。

因此 `onekey-auth` 必须**同时**改两个变量并调用 `ngx.req.set_uri`，否则路径可能被后执行的 `proxy-rewrite` 覆盖。

## 3. 插件配置模型

插件通过 service 的 `plugins.onekey-auth` 配置（例如 `apisix/init/services/zerion-read.json`）：

```json
"onekey-auth": {
  "provider": "zerion"
}
```

schema 定义在 `onekey-auth.lua:38-56`：

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `provider` | 是 | 枚举 `zerion` / `coingecko` / `alchemy`；决定读哪个环境变量、剥哪个前缀、如何认证 |
| `target_prefix` | 否 | 仅 CoinGecko 使用，剥掉 `/coingecko` 后拼在路径前，默认 `/api/v3` |
| `coingecko_header` | 否 | CoinGecko 认证 header 名，默认 `x-cg-demo-api-key`；Pro 环境可改为 `x-cg-pro-api-key` |

插件本身需要在 `apisix/config.yaml:23-33` 的 `plugins` 白名单中启用；插件文件由 `Dockerfile` COPY 到 `/usr/local/apisix/apisix/plugins/onekey-auth.lua`。

## 4. 执行流程（代码走读）

### 4.1 标记 provider 与 request id

```lua
ctx.onekey_provider = provider
core.ctx.register_var("onekey_provider", function()
    return ctx.onekey_provider
end, {no_cacheable = true})

core.request.set_header(ctx, "x-onekey-provider", provider)
core.request.set_header(ctx, "x-onekey-request-id", request_id)
```

- `x-onekey-provider` 透传给上游，便于对方日志对齐；
- `x-onekey-request-id` 同样透传，并出现在访问日志的 `provider` / `request_id` 字段；
- `register_var` 的 `no_cacheable = true` 保证每个请求重新求值，不跨请求缓存。

### 4.2 读取 Key

```lua
local env_name = env_names[provider]
local key = env_name and os.getenv(env_name)
if not key or key == "" then
    core.log.error("onekey-auth: missing env ", env_name,
                   " for provider ", provider,
                   " request_id=", request_id)
    return core.response.exit(503, {
        error = {
            code = "credential_missing",
            message = "provider credential is not configured",
            provider = provider,
        },
    })
end
```

映射关系（`onekey-auth.lua:72-76`）：

| provider | 环境变量 |
| --- | --- |
| zerion | `ZERION_API_KEY` |
| coingecko | `COINGECKO_API_KEY` |
| alchemy | `ALCHEMY_API_KEY` |

Key 在**请求时**用 `os.getenv` 读取，不在插件加载阶段缓存。但环境变量在容器创建时固定，所以修改 `.env` 后需要重建容器才会生效：

```bash
docker compose up -d --force-recreate apisix
```

### 4.3 剥掉公共前缀

```lua
local rest, _, err = ngx.re.sub(uri, "^" .. prefix, "", "jo")
```

- 只匹配开头，不会误删路径中间的同名片段；
- `j` 启用 PCRE JIT，`o` 只编译一次并缓存；
- 失败时记录日志并放行，避免插件内部错误变成 500。

前缀映射（`onekey-auth.lua:80-84`）：

| provider | 客户端前缀 |
| --- | --- |
| zerion | `/zerion` |
| coingecko | `/coingecko` |
| alchemy | `/alchemy` |

### 4.4 改写上游 URI

```lua
local function rewrite_upstream_uri(ctx, target)
    if target == "" then target = "/" end
    ctx.var.uri = target
    ctx.var.upstream_uri = target
    ngx.req.set_uri(target, false)
end
```

`ngx.req.set_uri(target, false)` 的第二个参数必须为 `false`：只更新当前请求 URI 供上游使用，不做内部跳转（`true` 会触发 location 重新匹配）。

## 5. 三家 provider 的具体实现

### 5.1 Zerion：Basic Auth

`onekey-auth.lua:177-193`：

```lua
core.request.set_header(ctx, "authorization",
                        "Basic " .. ngx.encode_base64(key .. ":"))

local rest, err = strip_prefix(ctx.var.uri, "/zerion")
rewrite_upstream_uri(ctx, rest)
```

- 用户名是 API Key，密码为空，因此编码内容是 `key + ":"`；
- base64 在运行时完成，配置里不保存编码后的值；
- 剥掉 `/zerion` 后剩余路径直接作为上游路径（`/v1/chains` 等），不再拼前缀；
- query string 保存在 `ctx.var.args`，`set_uri` 只改路径不会丢 query。

### 5.2 CoinGecko：Header 传递

`onekey-auth.lua:203-218`：

```lua
core.request.set_header(ctx, conf.coingecko_header, key)

local other = conf.coingecko_header == "x-cg-demo-api-key"
              and "x-cg-pro-api-key" or "x-cg-demo-api-key"
core.request.set_header(ctx, other, nil)

local target = (conf.target_prefix or "/api/v3") .. rest
rewrite_upstream_uri(ctx, target)
```

- 默认注入 `x-cg-demo-api-key`；Pro 环境把 service 配置的 `coingecko_header` 改为 `x-cg-pro-api-key`；
- 客户端即使自带同名 header 也会被覆盖；
- 显式清掉另一个环境的 header，避免上游收到两套凭据；
- `/coingecko/simple/price` → `/api/v3/simple/price`（`target_prefix` 可覆盖）。

### 5.3 Alchemy：Key 拼进 URL 路径

`onekey-auth.lua:221-225`：

```lua
local target = "/v2/" .. key .. rest
rewrite_upstream_uri(ctx, target)
```

- `/alchemy/` → `/v2/<key>/`；后续 JSON-RPC 方法仍走 POST body；
- 客户端只访问 `/alchemy/...`，Key 只出现在**上游 URI**；
- `file-logger` 记录的是客户端原始 `uri`，所以访问日志里没有 `/v2/<key>`。

## 6. Header 处理

| 行为 | 实现位置 |
| --- | --- |
| 删除 `host`、`connection`、`proxy-connection`、`keep-alive` | 各 service 的 `proxy-rewrite.remove`（如 `zerion-read.json:44-49`） |
| CoinGecko 额外删除 `X-Forwarded-Host` | CoinGecko 两个 service 的 `proxy-rewrite.remove`；CoinGecko 的 Cloudflare 会拒绝 `Host` 与 `X-Forwarded-Host` 不一致的请求 |
| 保留并转发客户端其他 header | APISIX 默认透传；`onekey-auth` 不批量删除 |
| 注入 `x-onekey-provider` | `onekey-auth.lua:152` |
| 注入/回填 `x-onekey-request-id` | `request-id` 插件 + `onekey-auth.lua:153` |
| 覆盖客户端 `Authorization` | Zerion 分支设置新的 Basic header |
| 覆盖 CoinGecko 同名/另一环境 Key header | CoinGecko 分支设置正确 header 并清空另一个 |

客户端自带的 provider Key 不会被使用：Zerion 的 `Authorization` 被覆盖，CoinGecko 的 Key header 被覆盖，Alchemy 的路径被重写成网关拼接的 `/v2/<key>/...`。

## 7. Key 配置

`docker-compose.yml` 把宿主 `.env` 中的 Key 注入 APISIX：

```yaml
environment:
  ZERION_API_KEY: ${ZERION_API_KEY:-}
  COINGECKO_API_KEY: ${COINGECKO_API_KEY:-}
  ALCHEMY_API_KEY: ${ALCHEMY_API_KEY:-}
```

`apisix/config.yaml:35-41` 的 `nginx_config.envs` 声明这些变量，插件才能从 `os.getenv` 读到。

安全约定：

- `.env` 已被 `.gitignore` 忽略；
- `.env.example` 只放占位符；
- Key 不写进 etcd 的 service/route JSON；
- Key 不打印到日志；缺 Key 时只记录变量名（如 `ZERION_API_KEY`）；
- 访问日志的 `uri` 是客户端原始路径，不含 Alchemy 拼接后的 Key。

## 8. 失败语义

| 场景 | 状态码 | 响应/日志特征 |
| --- | --- | --- |
| 网关未配置 Key | 503 | `{"error":{"code":"credential_missing","provider":"..."}}`；access.log `status=503` |
| 客户端未匹配路由 | 404 | 无 `file-logger`（插件挂在 service 上） |
| provider Key 无效 | 401/403 | 原样透传上游状态；`upstream_status` 可见 |
| provider 限流 | 429 | 原样透传；`upstream_status=429` |
| APISIX 本地限流/连接数 | 429 | `rate_limited` / `too_many_connections` |
| 熔断打开 | 503 | `provider_unavailable` + `Retry-After` + `x-onekey-degraded: true` |
| 上游超时/不可达 | 504 | `request_time_s≈6s`，`upstream_status` 为空 |

## 9. 验证方法

### 9.1 检查 Key 是否生效

```bash
curl -s http://127.0.0.1:9402/metrics | grep provider_api_key_configured
```

期望三家均为 `1`。

### 9.2 通过网关验证 Alchemy（真实 Key）

```bash
curl -s -H 'x-onekey-client-id: demo' \
     -H 'Content-Type: application/json' \
     -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
     https://apisix-sg.starbugs.net/alchemy/   # 本地 compose 改为 http://127.0.0.1:9080/alchemy/
```

期望 200 + `result`；响应头带 `x-onekey-request-id`。

### 9.3 mock 冒烟（验证三家注入格式）

真实环境到 Zerion/CoinGecko 出网受限时，用 mock 验证 header/路径注入：

```bash
bash tests/mock/apply.sh
bash tests/smoke.sh
bash tests/mock/restore.sh
```

`tests/smoke.sh` 的 43 项检查覆盖：

- Zerion `Authorization: Basic ...`；
- CoinGecko `x-cg-demo-api-key`，且另一个环境 header 被清除；
- Alchemy `/v2/<key>/...` 路径；
- `connection` / `proxy-connection` / `keep-alive` 未转发，普通自定义 header 正常透传；
- `x-onekey-request-id` 透传到上游。

缺 Key 的 `credential_missing` 不在冒烟脚本里（避免破坏运行中的配置），可临时清空 `.env` 中对应变量并重建 APISIX 后手动验证。

### 9.4 当前环境说明

- Alchemy 已用真实 Key 通过网关返回 200（线上测试环境 `https://apisix-sg.starbugs.net/alchemy/` 实测 200）；
- 这台机器到 `api.zerion.io` / `api.coingecko.com` 出网被阻断，网关返回 504，这不是认证失败；认证注入由 mock 冒烟验证；
- `provider_api_key_configured` 三家均为 1。

## 10. 限制与后续

- **单 Key**：每个 provider 只有一套环境变量 Key，不支持按客户端/租户分配；多 Key 需要引入 consumer 映射或 key 存储。
- **无自动轮换**：改 `.env` 后需重建 APISIX 容器；不支持运行时热更新。
- **无客户端认证**：任何能访问网关入口（线上测试环境 `https://apisix-sg.starbugs.net`，本地 `9080`）的客户端都能使用网关注入的 provider 凭据，生产环境应加 key-auth/JWT 和配额。
- **依赖单节点熔断状态**：与认证无关，但失败语义里 503 熔断状态在单节点 `ngx.shared`，不跨节点。
