--
-- onekey-breaker：按 provider 聚合的熔断器。
--
-- 为什么要替换 APISIX 自带的 api-breaker：
--   api-breaker 的计数 key 是 `host + uri`。Zerion 的钱包地址在路径里，
--   每个地址都是一个独立的 URI，provider 整体故障时失败会被拆成很多
--   “每个 URI 失败 1 次”，永远达不到 failures 阈值；同时 api-breaker
--   只统计 5xx，provider 变慢但最终返回 200 时完全不会触发。
--
-- 本插件把“同一个 provider 的所有路由”放在同一个计数器里：
--   - key 只包含 provider，不包含 path；不同钱包/接口共享熔断状态；
--   - 失败包括 5xx、配置的 unhealthy_statuses，以及超过 slow_latency 的
--     慢响应（即使状态码是 200）；
--   - 使用固定窗口内的累计失败数，而不是单 URI 的连续失败数；
--   - 打开后指数退避，到期后只放一个 half-open 探针，探针成功才恢复。
--
-- 状态放在 APISIX 单节点的共享字典里（config.yaml 的
-- nginx_config.http.custom_lua_shared_dict.onekey-breaker），多个 worker 共享；
-- 多节点部署时各节点独立熔断，与 APISIX 其它本地状态插件一致。
--
local core = require("apisix.core")
local ngx = ngx


local plugin_name = "onekey-breaker"

-- 共享字典名必须与 config.yaml 中的 custom_lua_shared_dict 一致。
local SHARED_DICT = "onekey-breaker"

-- half-open 探针的占位 TTL。上游 read timeout 是 20s，这里留出余量；
-- 如果探针请求异常退出，最多 30s 后允许下一个探针，避免永久卡住。
local PROBE_TTL = 30

-- 打开后的 open_until key 额外保留 60s，用于区分“已经到期、等待探针”
-- 和“从未打开过”。超过这个时间没有请求，状态自然回落到关闭。
local OPEN_KEY_EXTRA_TTL = 60


local schema = {
    type = "object",
    properties = {
        -- 熔断维度。同一 provider 的 read/write、不同钱包路径都共享状态。
        provider = {
            type = "string",
            minLength = 1,
        },
        -- 统计窗口内累计多少次失败后打开。
        failures = {
            type = "integer",
            minimum = 1,
            default = 5,
        },
        -- 失败计数窗口，单位秒。窗口到期后计数归零重新开始。
        window_sec = {
            type = "number",
            minimum = 1,
            default = 60,
        },
        -- 首次熔断打开时长，后续按 2 的幂指数退避。
        breaker_sec = {
            type = "number",
            minimum = 1,
            default = 60,
        },
        -- 指数退避的上限。
        max_breaker_sec = {
            type = "number",
            minimum = 1,
            default = 60,
        },
        -- 超过该秒数的上游响应也算失败；设为 0 表示关闭慢响应检测。
        slow_latency = {
            type = "number",
            minimum = 0,
            default = 2,
        },
        -- 除 5xx 外，额外算作失败的 HTTP 状态码。
        unhealthy_statuses = {
            type = "array",
            minItems = 1,
            items = { type = "integer" },
            default = { 500, 502, 503, 504 },
        },
        break_response_code = {
            type = "integer",
            minimum = 400,
            maximum = 599,
            default = 503,
        },
    },
    required = {"provider"},
}


local _M = {
    version = 0.1,
    priority = 1006,
    name = plugin_name,
    schema = schema,
}


function _M.check_schema(conf)
    return core.schema.check(schema, conf)
end


local function dict()
    local d = ngx.shared[SHARED_DICT]
    if not d then
        -- 配置漏了 custom_lua_shared_dict 时不要让请求 500：直接放行，
        -- 熔断退化为关闭状态，错误写进 error log 供排查。
        core.log.error("onekey-breaker: shared dict '", SHARED_DICT,
                       "' is not configured, breaker disabled")
    end
    return d
end


local function key(provider, suffix)
    return "provider:" .. provider .. ":" .. suffix
end


-- 取上游响应时间。$upstream_response_time 在有重试时是逗号分隔的列表，
-- 最后一次才是最终响应；这里取最后一个数字，而不是最大值。连接失败或
-- 缓存命中时可能是 nil / "-"。
local function last_number(value)
    if not value then
        return nil
    end
    local last
    for v in string.gmatch(value, "[%d%.]+") do
        last = v
    end
    return tonumber(last)
end


local function upstream_latency(ctx)
    return last_number(ctx.var.upstream_response_time
                       or ngx.var.upstream_response_time)
end


local function is_failure(conf, status, latency)
    if not status then
        return false
    end
    if status >= 500 then
        return true
    end

    -- 默认 status_map 会为每个请求新建一张表；这里直接遍历 4 个状态码。
    local unhealthy = conf.unhealthy_statuses
    if unhealthy then
        for i = 1, #unhealthy do
            if status == unhealthy[i] then
                return true
            end
        end
    end

    local slow = conf.slow_latency
    if slow and slow > 0 and latency and latency > slow then
        return true
    end
    return false
end


local function open_breaker(d, provider, conf, request_id)
    local now = ngx.now()
    local count_key = key(provider, "open_count")
    local open_count = d:incr(count_key, 1, 0)
    if not open_count then
        open_count = 1
    end
    -- 防止 2^n 溢出；指数退避没必要精确到很大的次数。
    local exponent = math.min(open_count - 1, 10)
    local base = conf.breaker_sec or 60
    local maximum = conf.max_breaker_sec or base
    local duration = base * (2 ^ exponent)
    if duration > maximum then
        duration = maximum
    end

    d:set(key(provider, "open_until"), now + duration,
          duration + OPEN_KEY_EXTRA_TTL)
    d:expire(count_key, maximum + OPEN_KEY_EXTRA_TTL)
    d:delete(key(provider, "fail_count"))
    d:delete(key(provider, "window_start"))
    d:delete(key(provider, "probe"))

    -- error 级别：config.yaml 的 error_log_level=error，warn 不会落盘；
    -- 熔断打开是需要在 Loki/告警里看到的关键事件。
    core.log.error("onekey-breaker: open provider=", provider,
                   " duration=", duration, " open_count=", open_count,
                   " request_id=", request_id)
end


local function close_breaker(d, provider, request_id)
    d:delete(key(provider, "open_until"))
    d:delete(key(provider, "open_count"))
    d:delete(key(provider, "fail_count"))
    d:delete(key(provider, "window_start"))
    d:delete(key(provider, "probe"))
    core.log.warn("onekey-breaker: close provider=", provider,
                  " request_id=", request_id)
end


local function record_failure(d, provider, conf, request_id)
    local now = ngx.now()
    local window = conf.window_sec or 60
    local start_key = key(provider, "window_start")
    local count_key = key(provider, "fail_count")
    local start = d:get(start_key)
    local count

    if not start or now - start >= window then
        -- 新窗口。这里用 set 而不是 add，允许窗口边界附近的并发请求
        -- 覆盖成“从当前时刻开始”；最坏情况只是少算一两个失败，不会卡住。
        d:set(start_key, now, window + 1)
        d:set(count_key, 1, window + 1)
        count = 1
    else
        count = d:incr(count_key, 1, 0)
        if not count then
            count = 1
            d:set(count_key, count, window + 1)
        else
            d:expire(count_key, window + 1)
        end
    end

    if count >= (conf.failures or 5) then
        open_breaker(d, provider, conf, request_id)
    end
end


local function reject(ctx, conf, retry_after)
    ctx.onekey_breaker_rejected = true
    local provider = conf.provider
    local body = core.json.encode({
        error = {
            code = "provider_unavailable",
            message = "circuit open after repeated upstream failures",
            provider = provider,
        },
    })
    ngx.header["Content-Type"] = "application/json"
    ngx.header["Retry-After"] = tostring(retry_after)
    ngx.header["x-onekey-degraded"] = "true"
    return core.response.exit(conf.break_response_code or 503, body)
end


-- access：熔断打开时直接返回结构化 503，不再占用连接/限流配额。
function _M.access(conf, ctx)
    local d = dict()
    if not d then
        return
    end

    local provider = conf.provider
    local now = ngx.now()
    local open_until = d:get(key(provider, "open_until"))
    if not open_until then
        return
    end

    if now < open_until then
        local retry_after = math.max(1, math.ceil(open_until - now))
        return reject(ctx, conf, retry_after)
    end

    -- 已经到期但 open_until 还保留着：进入 half-open。只允许一个请求
    -- 打上游，其它并发请求继续 503，避免探针风暴。
    if d:add(key(provider, "probe"), true, PROBE_TTL) then
        ctx.onekey_breaker_probe = true
        return
    end
    return reject(ctx, conf, 1)
end


-- log：根据最终响应判断健康。注意用 upstream_addr 过滤掉网关本地产生的
-- 响应（限流 429、缺 Key 503、熔断自身 503、缓存命中），否则这些本地
-- 错误会被误算成 provider 失败。
function _M.log(conf, ctx)
    if ctx.onekey_breaker_rejected then
        return
    end

    local d = dict()
    if not d then
        return
    end

    local provider = conf.provider
    local addr = ctx.var.upstream_addr

    -- 探针即使被本地限流/鉴权拦下（没有 upstream_addr），也要释放 probe
    -- 占位，否则整个 PROBE_TTL 内都没有请求能再试；但这种情况不能关闭熔断。
    if ctx.onekey_breaker_probe then
        d:delete(key(provider, "probe"))
        if not addr or addr == "" or addr == "-" then
            return
        end

        local request_id = core.request.header(ctx, "x-onekey-request-id") or "-"
        local status = tonumber(ctx.var.status) or ngx.status
        local latency = upstream_latency(ctx)
        if is_failure(conf, status, latency) then
            open_breaker(d, provider, conf, request_id)
        else
            close_breaker(d, provider, request_id)
        end
        return
    end

    -- 用 upstream_addr 过滤掉网关本地产生的响应（限流 429、缺 Key 503、
    -- 熔断自身 503、缓存命中），否则这些本地错误会被误算成 provider 失败。
    if not addr or addr == "" or addr == "-" then
        return
    end

    -- 请求通过 access 之后、log 之前熔断可能已经被其它请求打开；
    -- 这时不再累计，避免把打开期间的正常请求算成失败。
    local open_until = d:get(key(provider, "open_until"))
    if open_until and ngx.now() < open_until then
        return
    end

    local request_id = core.request.header(ctx, "x-onekey-request-id") or "-"
    local status = tonumber(ctx.var.status) or ngx.status
    local latency = upstream_latency(ctx)
    if is_failure(conf, status, latency) then
        record_failure(d, provider, conf, request_id)
    end
end


return _M
