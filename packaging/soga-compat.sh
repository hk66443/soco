#!/bin/bash
# soga 兼容入口：nfu / soga 生态脚本调用 `soga restart|stop|start|status|log|config` 时，
# 实际转发到统一的 `soco` 控制台（同一份 /etc/soga 配置）。
if [ -x /usr/local/bin/soco ]; then
    exec /usr/local/bin/soco "$@"
fi
exec /usr/bin/soco "$@"