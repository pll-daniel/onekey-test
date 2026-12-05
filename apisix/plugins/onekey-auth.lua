--
-- onekey-auth：注入 provider 凭据，并改写发往上游的路径。
--
-- 为什么需要自研插件，而不是直接用 APISIX 的 proxy-rewrite？
--   1. Zerion 要求 `Authorization: Basic base64(<API_KEY>:)`，proxy-rewrite
--      只能设置静态 header，无法在运行时做 base64 编码；
--   2. APISIX 的 secret 引用（$ENV://...）要求整个字段值都是引用，不能把
--      Key 拼进 Alchemy 的 URL 路径（`/v2/<key>/...`）；
--   3. CoinGecko 需要按环境切换 demo/pro 的 header 名，并且 Key 只能来自
--      容器环境变量，不能写进 etcd 里的路由/服务 JSON。
--
-- 本插件在 rewrite 阶段完成三件事：
--   1. 从环境变量读取 provider Key（见 env_names），Key 不落配置、不进日志；
--   2. 剥掉公共前缀（/zerion、/coingecko、/alchemy），得到上游真实路径；
--   3. 按 provider 注入认证信息（Basic header / API-Key header / URL 路径）。
--
-- 执行顺序（APISIX 在同一阶段按 priority 从高到低调用插件）：
--   - request-id（priority 12015）先执行，所以这里能读到它生成的
--     x-onekey-request-id；
--   - 本插件（11999）随后改写 ctx.var.uri / ctx.var.upstream_uri；
--   - proxy-rewrite（1008）最后执行，它会根据 ctx.var.uri 重新计算
--     upstream_uri，因此本插件必须同时更新这两个变量（见
--     rewrite_upstream_uri 的注释）。
--
local core = require("apisix.core")
local ngx  = ngx


local plugin_name = "onekey-auth"


-- 插件配置 schema。配置来自 etcd 中的 service JSON：
--   provider:         必填；决定读哪个环境变量、剥哪个公共前缀、如何认证。
--   target_prefix:    仅 CoinGecko 使用。剥掉 /coingecko 后拼在路径前面，
--                     默认 /api/v3；Zerion / Alchemy 忽略该字段。
--   coingecko_header: CoinGecko 的认证 header 名，默认 demo 环境的
--                     x-cg-demo-api-key；Pro 环境改成 x-cg-pro-api-key。
local schema = {
    type = "object",
    properties = {
        provider = {
            type = "string",
            enum = {"zerion", "coingecko", "alchemy"},
        },
        -- Prefix prepended to the request path after the public prefix is
        -- stripped. Ignored for Provider zerion.
        target_prefix = {
            type = "string",
        },
        coingecko_header = {
            type = "string",
            default = "x-cg-demo-api-key",
        },
    },
    required = {"provider"},
}


local _M = {
    version = 0.1,
    -- 必须高于 proxy-rewrite（1008）、低于 request-id（12015）：
    -- 先拿到 request id，再改写 URI，最后让 proxy-rewrite 基于改写后的
    -- ctx.var.uri 生成上游 URI。
    priority = 11999,
    name = plugin_name,
    schema = schema,
}


-- provider -> 环境变量名。compose 把这三个变量注入 APISIX 容器；
-- 请求时用 os.getenv 读取，插件加载阶段不依赖 Key 是否已经设置。
local env_names = {
    zerion = "ZERION_API_KEY",
    coingecko = "COINGECKO_API_KEY",
    alchemy = "ALCHEMY_API_KEY",
}


-- 客户端使用的公共前缀，必须与 apisix/init/routes/*.json 里的 uri 保持一致。
local prefix_map = {
    zerion = "/zerion",
    coingecko = "/coingecko",
    alchemy = "/alchemy",
}


-- APISIX 在加载插件时调用，校验 service JSON 里的插件配置是否符合 schema。
function _M.check_schema(conf)
    return core.schema.check(schema, conf)
end


-- Provider 是请求级状态。这里必须把 ctx 作为 getter 参数传入，不能闭包捕获
-- 某个请求的 ctx：register_var 的 getter 是全局的，闭包捕获会让后一个请求
-- 覆盖前一个请求的 provider，日志在并发下就会归错 provider。
local function get_onekey_provider(ctx)
    return ctx.onekey_provider
end


core.ctx.register_var("onekey_provider", get_onekey_provider,
                      {no_cacheable = true})


-- 去掉 URI 开头的公共前缀，返回剩余路径（保留后面的 /v1/... 部分）。
-- 例如：/zerion/v1/chains -> /v1/chains。
--
-- 细节：
--   - 用 ngx.re.sub 而不是字符串拼接：prefix 是代码里的常量，不存在注入；
--   - 正则只锚定开头 `^`，不会误删路径中间出现的同名片段；
--   - flags "jo"：j = 启用 PCRE JIT，o = 只编译一次并缓存；
--   - 匹配失败（路由配置错误等）时返回 nil + err，调用方只记录日志并放行，
--     让请求继续走到上游，避免把插件内部错误变成 500。
local function strip_prefix(uri, prefix)
    local rest, _, err = ngx.re.sub(uri, "^" .. prefix, "", "jo")
    if err then
        return nil, err
    end
    return rest
end


-- 把改写后的路径同时写入 APISIX 内部变量和 nginx 请求 URI。
--
-- 为什么要写两处：
--   - APISIX 构造上游请求行时最终读取 ctx.var.upstream_uri；
--   - proxy-rewrite（priority 1008）在本插件之后运行，它会从 ctx.var.uri
--     重新计算 upstream_uri，并调用 ngx.req.set_uri；
--   - 如果只改其中一个，路径可能被后执行的 proxy-rewrite 覆盖，或者在
--     proxy-rewrite 未启用时丢掉改写结果。
--
-- ngx.req.set_uri(target, false) 的第二个参数必须为 false：只更新当前请求的
-- URI 供上游使用，不做内部跳转（true 会触发 location 重新匹配）。
local function rewrite_upstream_uri(ctx, target)
    -- 空路径统一成 "/"，避免上游收到空请求行。
    if target == "" then
        target = "/"
    end
    ctx.var.uri = target
    ctx.var.upstream_uri = target
    ngx.req.set_uri(target, false)
end


-- rewrite 阶段入口。返回 nil 表示继续后续阶段；返回 core.response.exit(...)
-- 表示立即结束请求并返回指定响应。
function _M.rewrite(conf, ctx)
    local provider = conf.provider
    -- request-id 插件（12015）通常已经写入该 header；"-" 只是兜底，
    -- 保证错误日志里永远有可检索的关联 ID。
    local request_id = core.request.header(ctx, "x-onekey-request-id") or "-"

    -- 先标记 provider，再执行可能失败的操作：即使后面因为缺 Key 返回 503，
    -- file-logger 的 log_format 仍能通过 $onekey_provider 记录是哪个 provider。
    -- getter 已在模块加载时注册，读取的是当前请求自己的 ctx。
    ctx.onekey_provider = provider

    -- 把 provider 和 request id 透传给上游，方便上游日志与网关日志对齐。
    -- request_id 只是“客户端可自带、网关可回填”的关联 ID，不是安全凭据。
    core.request.set_header(ctx, "x-onekey-provider", provider)
    core.request.set_header(ctx, "x-onekey-request-id", request_id)

    -- Key 只在请求时从环境变量读取：容器启动后 Key 不变，但这样插件加载时
    -- 不需要依赖 env 已经就绪，也避免把 Key 写进 etcd 或路由配置。
    local env_name = env_names[provider]
    local key = env_name and os.getenv(env_name)
    if not key or key == "" then
        -- 缺 Key 时直接返回结构化 503，而不是把空 Key 发给 provider：
        --   - 503 表示“网关侧凭据未配置”，与 provider 故障区分；
        --   - body 带 provider，便于客户端和日志定位；
        --   - 只记录环境变量名，绝不把变量值写进日志。
        core.log.error("onekey-auth: missing env ", env_name,
                       " for provider ", provider,
                       " request_id=", request_id)
        ngx.header["Content-Type"] = "application/json"
        return core.response.exit(503, {
            error = {
                code = "credential_missing",
                message = "provider credential is not configured",
                provider = provider,
            },
        })
    end

    if provider == "zerion" then
        -- Zerion 使用 HTTP Basic：用户名是 API Key，密码留空。
        -- 用 ngx.encode_base64 在运行时编码，配置里不需要保存编码后的值。
        core.request.set_header(ctx, "authorization",
                                "Basic " .. ngx.encode_base64(key .. ":"))

        -- Zerion 的路径在剥掉 /zerion 后就是上游路径（例如 /v1/chains），
        -- 不需要再拼前缀。查询串保存在 ctx.var.args，不在 uri 里，
        -- 因此 set_uri 只改路径不会丢 query。
        local rest, err = strip_prefix(ctx.var.uri, prefix_map[provider])
        if not rest then
            core.log.error("onekey-auth: failed to strip prefix, request_id=",
                           request_id, ", err=", err)
            return
        end
        rewrite_upstream_uri(ctx, rest)
        return
    end

    local rest, err = strip_prefix(ctx.var.uri, prefix_map[provider])
    if not rest then
        core.log.error("onekey-auth: failed to strip prefix, request_id=",
                       request_id, ", err=", err)
        return
    end

    if provider == "coingecko" then
        -- 按配置注入 demo 或 pro 的 header。Key 优先使用网关环境变量，
        -- 客户端即使自带同名 header 也会被这里覆盖。
        core.request.set_header(ctx, conf.coingecko_header, key)

        -- 客户端可能同时带另一个环境的 header（例如 x-cg-pro-api-key），
        -- 显式清掉，避免上游收到两套凭据，或误用客户端自带的 Key。
        local other = conf.coingecko_header == "x-cg-demo-api-key"
                      and "x-cg-pro-api-key" or "x-cg-demo-api-key"
        core.request.set_header(ctx, other, nil)

        -- 剥掉 /coingecko 后拼 /api/v3（可由 target_prefix 覆盖）：
        -- 例如 /coingecko/simple/price -> /api/v3/simple/price。
        local target = (conf.target_prefix or "/api/v3") .. rest
        rewrite_upstream_uri(ctx, target)
        return
    end

    -- Alchemy 把 Key 放在 URL 路径里：https://.../v2/<API_KEY>/<rest>。
    -- 客户端只访问 /alchemy/...，Key 由网关拼接；访问日志记录的是客户端
    -- 原始 URI，因此 Key 不会出现在日志的 uri 字段里。
    local target = "/v2/" .. key .. rest
    rewrite_upstream_uri(ctx, target)
end


return _M
