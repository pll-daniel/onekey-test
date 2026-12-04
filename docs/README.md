# 文档索引

仓库根目录保留 [README.md](../README.md)（项目入口、快速开始、接口与常用命令）；设计与专题文档统一放在本目录。

线上入口：网关 `https://apisix-sg.starbugs.net`（HTTP 自动 301 到 HTTPS），Grafana `https://grafana-sg.starbugs.net`。

| 文档 | 内容 |
| --- | --- |
| [design.md](design.md) | 总体设计：路由、认证、限流、熔断、监控、日志、稳定性与生产化取舍 |
| [auth.md](auth.md) | 三家 provider 的认证注入实现（Basic / Header / URL 路径）、Key 管理、失败语义与验证 |
| [logging.md](logging.md) | 结构化访问日志、`request_id` 生命周期追踪、Alloy → Loki → Grafana 查询 |
| [testing.md](testing.md) | 冒烟测试、压测、限流与熔断的手动复现步骤与结果解读 |

相关代码：

- 认证插件：`../apisix/plugins/onekey-auth.lua`
- 熔断插件：`../apisix/plugins/onekey-breaker.lua`
- 日志配置：`../apisix/init/services/*.json`（`request-id`、`file-logger`）
- 采集配置：`../alloy/config.alloy`
- Loki 配置：`../loki/loki-config.yml`
