# 线上部署注意事项

本文只针对**真实线上**拓扑：**客户端 → CDN → LB → APISIX 集群 → provider**。

```
client ──HTTPS──▶ CDN ──▶ LB ──HTTP 9080──▶ APISIX 集群（N 个节点）
                                               │
                                     etcd / Redis（共享）
```

仓库里另有两套非生产环境，注意不要和本文混淆：

- **本地 demo**：`docker-compose.yml`，客户端直连 9080，单节点，upstream 指向 `tests/mock/`；
- **线上测试环境**：`https://apisix-sg.starbugs.net`，前置 nginx 终止 TLS、单实例。`docs/design.md` §9.1 / §9.3 以及各文档里提到的“线上测试环境入口”指的都是这套环境，不是真实线上的拓扑。

真实线上以本文为准；demo / 测试环境的配置本轮不做改动。

真实线上必须重点关注的是 **客户端真实 IP**：限流、连接数限制、日志里的 `client_ip` 都以 `$remote_addr` 为依据，而经过 CDN + LB 两层代理之后，APISIX 默认拿到的 `$remote_addr` 是 LB 的地址。

## 1. 为什么 `$remote_addr` 在线上会出错

APISIX 3.21 的默认值（镜像内 `apisix/cli/config.lua:152-155`）：

```lua
real_ip_header    = "X-Real-IP"
real_ip_recursive = false
real_ip_from      = { "127.0.0.1", "unix:" }
```

也就是说**不信任任何外部来源**的 `X-Real-IP` / `X-Forwarded-For`。链路是 `CDN → LB → APISIX` 时：

- APISIX 的 TCP 对端是 LB，`$remote_addr` 对所有客户端都是 LB 地址；
- 受影响的位置：
  - `limit-count` 的 `$remote_addr` 规则（`apisix/init/services/*.json:80,96` 等）——所有客户端共用一个桶；
  - `limit-conn` 的 `$remote_addr` 规则——同上；
  - `file-logger` 的 `client_ip`（如 `zerion-read.json:122` 的 `"client_ip": "$remote_addr"`）——日志里无法区分真实客户端；
  - 任何下游按 IP 的风控/审计。
- `limit-count` 使用 `policy: redis`，多节点之间共享同一个 key，所以这个塌缩后的桶是**集群级**的：N 个节点共享一个按 LB IP 计的配额，容量不随节点扩容，很容易全站误 429。

正确做法是配置 nginx realip，让 `$remote_addr` 变成真实客户端 IP。realip 改写是全局生效的：`ctx.var` 懒读取 `ngx.var`（`apisix/core/ctx.lua`），所以限流 key和日志字段都会拿到改写后的值，**不需要修改任何 `$remote_addr` key**。

## 2. 先确认 XFF 到 APISIX 时的形状

CDN 和 LB 都可能处理 `X-Forwarded-For`，不同组合会导致完全不同的配置，先在测试环境抓一次真实值。

临时在某个 service 的 file-logger 里加字段（`apisix/init/services/zerion-read.json:110-130` 的 `log_format`），或用 Admin API PATCH 后回滚：

```json
"xff": "$http_x_forwarded_for",
"realip_remote_addr": "$realip_remote_addr"
```

从公网发一次请求，在 Loki 里看结果。只会有三种形状：

| 形状 | 值的样子 | 典型成因 |
| --- | --- | --- |
| A | `客户端IP` | CDN 覆盖写 XFF，LB 是四层（不改 header），或七层但不追加 |
| B | `客户端IP, CDN出口IP` | CDN 写客户端 IP，七层 LB 追加了它看到的 CDN 出口 IP |
| C | `伪造值, 客户端IP, CDN出口IP` | 同 B，但 CDN 是追加而不是覆盖写 |

`$realip_remote_addr`（nginx 变量）始终是 APISIX 的 TCP 对端，可以用来确认 LB 的实际来源地址。

## 3. realip 配置原则

无论哪种形状，这几条不变：

1. `real_ip_from` **只填 LB 到 APISIX 这一跳的来源地址**（所有 LB 节点或 LB 所在网段），
   **绝不能写 `0.0.0.0/0`**，否则任何能直连 APISIX 的人伪造 header 就能换 IP 绕过限流。
2. 限流 key 继续用 `$remote_addr`，**不要**改成 `$http_x_forwarded_for`：
   - 它是客户端可控的多值字符串；
   - 客户端每次换一个伪造前缀就是一个新桶，per-IP 限流永远不会触发；
   - header 缺失时会退化成所有请求共享一个空桶。
3. 配置打进镜像（`Dockerfile:6` 的 `COPY apisix/config.yaml`），修改后需要重建并滚动重启 APISIX；仅重启不重建不会生效。
4. 集群内**每个 APISIX 节点**都要有相同配置，且 `real_ip_from` 要覆盖全部 LB 节点，漏一个节点，从该节点进来的请求仍按 LB IP 计数。

### 3.1 形状 A

```yaml
nginx_config:
  http:
    real_ip_header: X-Forwarded-For
    real_ip_recursive: false
    real_ip_from:
      - 10.20.0.0/24        # LB 节点来源网段，按实际填写
```

`real_ip_recursive: false` 取 XFF 的**最后一个**地址。四层 LB 不追加，最后一个就是 CDN 写入的客户端 IP；即使客户端在左边预置了伪造值也不影响。

这是测试机 nginx 当 LB 时的形态（nginx 是七层，但只做一层追加/覆盖）。测试机 nginx 建议这样配置：

```nginx
location / {
    proxy_pass http://127.0.0.1:9080;
    proxy_set_header X-Forwarded-For $remote_addr;   # 覆盖写，最直接
    # 或 proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;  # 追加，结果同样安全
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header Host $host;
}
```

`$proxy_add_x_forwarded_for` 会把客户端自带的 XFF 保留在左侧、把真实对端追加到最右，`recursive: false` 取最后一个，仍然拿到真实客户端。

### 3.2 形状 B / C（七层 LB 追加了 CDN 出口 IP）

`recursive: false` 会拿到 CDN 出口 IP，而不是客户端 IP。有两种处理方式。

**方案一：用 CDN 提供的单值真实 IP header（推荐，运维成本最低）**

```yaml
nginx_config:
  http:
    real_ip_header: X-Real-IP      # 或 True-Client-IP / CF-Connecting-IP，按 CDN 实际行为
    real_ip_recursive: false
    real_ip_from:
      - 10.20.0.0/24
```

前提条件，缺一不可：

- CDN **覆盖写并剥离**客户端自带的同名 header；
- LB 不删除、不改写这个 header；
- **LB 只允许 CDN 出口网段访问**（防火墙/安全组），否则客户端绕过 CDN 直连 LB、伪造该 header 即可绕过限流。

**方案二：XFF + 递归查找**

```yaml
nginx_config:
  http:
    real_ip_header: X-Forwarded-For
    real_ip_recursive: true
    real_ip_from:
      - 10.20.0.0/24        # LB 节点
      - <CDN 出口网段>       # 必须完整、且有人维护
```

`recursive: true` 从右往左跳过可信地址：CDN 出口（可信）→ 客户端 IP（第一个不可信地址），客户端在最左边塞的伪造值不会被采用。代价是必须维护 CDN 出口网段清单，CDN 换 IP 段后会解析错，且这些网段本身很大。

**形状无法确认时不要猜 `recursive: true`**：优先用方案一，或者先在测试环境验证 XFF 形状再上线。

## 4. 限流语义与配额

### 4.1 当前 key 设计

| service | 规则 | key | 说明 |
| --- | --- | --- | --- |
| zerion-read / zerion-write / alchemy | 60/min | `$remote_addr $http_x_onekey_client_id` | 租户级软约束 |
| 同上 | 120/min | `$remote_addr` | 防刷硬上限 |
| 同上 | 30 连接 / burst 10 | `$remote_addr` | 单 IP 连接数 |
| coingecko-read | 80/min | `$server_addr` | 共享上游 Key 的节点级额度 |
| coingecko-read | 30/min | `$remote_addr` | 防刷 |
| coingecko-write | 15/min | `$server_addr` | 同上 |
| coingecko-write | 10/min | `$remote_addr` | 同上 |
| 全部 | 100 连接 / burst 20 | `$server_addr` | 节点级 |

配置位置：`apisix/init/services/zerion-read.json:75-96`、`alchemy.json:75-96`、`coingecko-read.json:77-98`、`coingecko-write.json:77-98`。

### 4.2 部署时要注意的语义

- `x-onekey-client-id` 是**客户端自报、不鉴权**的 header（`onekey-auth.lua` 不读也不校验）。不带 header 的请求落到 `IP + 空串` 桶，不会绕过 60/min；轮换 header 可以绕开 60/min，但总量仍被同 IP 的 120/min 卡住。需要可信的租户配额时，应由网关签发并校验身份，再从可信身份派生 key。
- `$server_addr` 在单节点下等于该 service 的节点总配额；**多节点时是每个节点各一份**，集群总额 = 节点数 × 配置值。coingecko 的额度是按共享上游 Key 的总量管理的，扩容前要按 `总配额 / 节点数` 下调配置，或者改成全局共享的 key。
- `limit-count` 是 `policy: redis`，同一 key 在集群内共享计数；`limit-conn` 是节点本地共享字典，**每个节点的连接上限独立**，per-IP 的实际并发上限约为 节点数 × 配置值。
- 启用 realip 后，限流桶从“LB IP”变为“真实客户端 IP”，旧计数会在窗口结束后自然过期，不需要清 Redis。
- `onekey-breaker` 的熔断状态是**单节点**的（`design.md:372,414`），线上多节点不构成全局熔断。

## 5. 网络暴露与安全

- 9080（网关）不要对公网暴露，只允许 LB 网段访问；9180（Admin API）只允许运维网段，并替换 `onekey-admin-key-change-me`（`apisix/config.yaml:71-77`）；9091（Prometheus）同样只对内网监控开放。
- LB 只允许 CDN 出口网段访问（方案一尤其必须）；APISIX 只允许 LB 访问。两层都收口后，“伪造 XFF/真实 IP header”才真正无效。
- TLS 在 CDN 终止（客户端 → CDN 为 HTTPS）；CDN → LB → APISIX 走内网，APISIX 只监听 9080 且不对公网暴露。APISIX 到 provider 已是 HTTPS（upstream `scheme: https`）。
- LB 要对每个 APISIX 节点做健康检查；集群内节点的镜像版本、`config.yaml`（尤其 realip）、插件清单、限流额度必须完全一致，否则同一客户端落到不同节点会得到不同结果。
- 如果 LB 支持 PROXY protocol 且是四层的，可以用它替代 realip 来识别 LB 来源；但 PROXY protocol 携带的是 **LB 看到的对端（CDN 出口）**，不是终端客户端，客户端 IP 仍要从 CDN 写入的 header 里取。
- 日志：启用 realip 后 `client_ip` 会变成真实客户端 IP，依赖该字段的 Loki 查询、看板、告警需要同步确认；如需保留“请求来自哪个 LB”，用 `$realip_remote_addr` 另存字段。

## 6. 上线检查清单

- [ ] 已从公网抓到真实 XFF 形状（A / B / C），并据此选定 realip 方案。
- [ ] `real_ip_from` 只包含 LB 来源地址，覆盖全部 LB 节点，且没有 `0.0.0.0/0`。
- [ ] 限流 key 仍是 `$remote_addr`，没有改成 `$http_x_forwarded_for`。
- [ ] 9080 / 9180 / 9091 未对公网开放；LB 仅允许 CDN 访问（方案一必须）。
- [ ] 已按线上部署方式重建镜像并滚动重启**所有** APISIX 节点（demo 环境对应 `docker compose up -d --build apisix`）。
- [ ] 经 CDN 连续发带不同伪造 XFF 的请求，`X-RateLimit-*` 按真实 IP 递减、不重置。
- [ ] `redis-cli --scan --pattern '*zerion-read*'` 里的 key 带真实客户端 IP。
- [ ] Loki 中 `client_ip` 为真实客户端 IP；相关查询/看板已核对。
- [ ] coingecko 的 `$server_addr` 配额已按节点数折算；Redis/etcd 已按集群规模配置 HA。
- [ ] Admin Key 已更换，Admin API 与 Prometheus 已限制来源。

验证命令示例：

```bash
# 经 CDN 发请求，伪造 XFF
curl -s -H 'X-Forwarded-For: 8.8.8.8' https://<真实线上入口>/<route> -D- | grep -i x-ratelimit

# 查看限流 key 中的客户端 IP
docker compose exec redis redis-cli --scan --pattern '*zerion-read*'
```
