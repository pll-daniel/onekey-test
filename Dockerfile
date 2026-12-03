FROM apache/apisix:3.21.0-debian

USER root

# Configuration and the one custom Lua plugin.
COPY apisix/config.yaml /usr/local/apisix/conf/config.yaml
COPY apisix/plugins/onekey-auth.lua /usr/local/apisix/apisix/plugins/onekey-auth.lua

# The official image runs as the unprivileged `apisix` user. file-logger needs
# its own writable directory (access.log is a symlink to stdout).
RUN mkdir -p /var/log/apisix \
    && chown -R apisix:0 /var/log/apisix \
    && chmod 775 /var/log/apisix

USER apisix
