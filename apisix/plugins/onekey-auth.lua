--
-- onekey-auth: inject the provider credential and rewrite the upstream path.
--
-- APISIX's `proxy-rewrite` can set static headers, but it cannot compute
-- `Basic base64(key + ":")`, and a secret reference ($ENV://) has to be the
-- whole field value, so it cannot be embedded in the Alchemy path either.
-- This plugin keeps the credentials in environment variables (read at
-- request time) and performs the three provider-specific mutations.
--
local core = require("apisix.core")
local ngx  = ngx


local plugin_name = "onekey-auth"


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
    priority = 11999,
    name = plugin_name,
    schema = schema,
}


local env_names = {
    zerion = "ZERION_API_KEY",
    coingecko = "COINGECKO_API_KEY",
    alchemy = "ALCHEMY_API_KEY",
}


local prefix_map = {
    zerion = "/zerion",
    coingecko = "/coingecko",
    alchemy = "/alchemy",
}


function _M.check_schema(conf)
    return core.schema.check(schema, conf)
end


local function strip_prefix(uri, prefix)
    local rest, _, err = ngx.re.sub(uri, "^" .. prefix, "", "jo")
    if err then
        return nil, err
    end
    return rest
end


local function rewrite_upstream_uri(ctx, target)
    -- APISIX builds the upstream request line from ctx.var.upstream_uri, and
    -- proxy-rewrite (which every service here enables) recomputes it from
    -- ctx.var.uri in a later rewrite phase. Update both so the rewritten path
    -- survives regardless of plugin ordering.
    if target == "" then
        target = "/"
    end
    ctx.var.uri = target
    ctx.var.upstream_uri = target
    ngx.req.set_uri(target, false)
end


function _M.rewrite(conf, ctx)
    local provider = conf.provider
    local request_id = core.request.header(ctx, "x-onekey-request-id") or "-"

    -- Mark the request before doing anything that can fail, so the structured
    -- log always carries the provider even for credential errors.
    ctx.onekey_provider = provider
    core.ctx.register_var("onekey_provider", function()
        return ctx.onekey_provider
    end, {no_cacheable = true})

    core.request.set_header(ctx, "x-onekey-provider", provider)
    core.request.set_header(ctx, "x-onekey-request-id", request_id)

    local env_name = env_names[provider]
    local key = env_name and os.getenv(env_name)
    if not key or key == "" then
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
        -- Zerion expects HTTP Basic auth with the API key as the username.
        core.request.set_header(ctx, "authorization",
                                "Basic " .. ngx.encode_base64(key .. ":"))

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
        core.request.set_header(ctx, conf.coingecko_header, key)

        -- Incoming request may carry its own x-cg-* header; do not forward it
        -- under the other environment's header name.
        local other = conf.coingecko_header == "x-cg-demo-api-key"
                      and "x-cg-pro-api-key" or "x-cg-demo-api-key"
        core.request.set_header(ctx, other, nil)

        local target = (conf.target_prefix or "/api/v3") .. rest
        rewrite_upstream_uri(ctx, target)
        return
    end

    -- Alchemy puts the key in the path: https://.../v2/<API_KEY>/<rest>
    local target = "/v2/" .. key .. rest
    rewrite_upstream_uri(ctx, target)
end


return _M
