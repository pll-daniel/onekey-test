FROM apache/apisix:3.21.0-debian

USER root

# Configuration and the custom Lua plugins.
COPY apisix/config.yaml /usr/local/apisix/conf/config.yaml
COPY apisix/plugins/onekey-auth.lua /usr/local/apisix/apisix/plugins/onekey-auth.lua
COPY apisix/plugins/onekey-breaker.lua /usr/local/apisix/apisix/plugins/onekey-breaker.lua

# The official image runs as the unprivileged `apisix` user. file-logger needs
# its own writable directory (access.log is a symlink to stdout).
# Pre-create both log files so they exist when Docker first populates the named
# volume. Alloy tails access.log with a static target and does not retry missing
# files; error.log is discovered by local.file_match, which also covers existing
# volumes where nginx creates it later.
RUN mkdir -p /var/log/apisix \
    && touch /var/log/apisix/access.log /var/log/apisix/error.log \
    && chown -R apisix:0 /var/log/apisix \
    && chmod 775 /var/log/apisix

USER apisix
