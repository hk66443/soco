# soco

amd64 / arm64 节点一键部署与运维工具（支持 `ss` / `vless` / `vmess` / `trojan` / `anytls` / `hysteria`，内置交互控制台与多实例管理）。

## 环境要求

- Debian 11/12/13 或 Ubuntu 22.04+（systemd、root、`curl`、`python3`）
- `x86_64`（≥1 GB 内存）或 `aarch64`（≥2 GB 内存），磁盘剩余 ≥350 MB

## 一键安装 / 更新

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh)
```

脚本会自动拉取最新代码、从 Release 下载对应架构二进制并校验 SHA256、同步运行脚本，随后进入交互控制台（选 `1 install` 填节点 ID、协议、面板地址、`webapi_key`）。

非交互直接安装：

```bash
curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh | bash -s -- \
  install --node-id 12 --type ss --url https://panel.example.com --webapi-key <面板密钥>
```

- TLS 协议（`vmess` / `trojan` / `anytls` / `hysteria`）需加证书参数：`--cert-mode panel|self|file|http|dns`（如 `--cert-mode self --cert-domain node.example.com`）
- 环境变量：`SO_SKIP_PULL=1`（不更新代码）、`SO_SKIP_BIN=1`（不下载二进制）、`SO_FORCE_BIN=1`（强制覆盖二进制）

## 常用命令

入口：`/root/so/console/so-console`（可 `ln -sf /root/so/console/so-console /usr/local/bin/so-console`；另提供 `/usr/bin/soco` 与 `/usr/bin/soga` 兼容脚本）。

| 命令 | 说明 |
|---|---|
| `so-console` | 打开交互菜单 |
| `so-console install [参数]` | 部署 / 修复（幂等，支持 `--log-level info`、`--dry-run`、`--no-probe`） |
| `so-console inst [new\|start\|stop\|restart\|log\|remove]` | 多机场多实例管理 |
| `so-console status` / `service start\|stop\|restart` | 状态总览 / 主服务启停 |
| `so-console logs [unit] [行数]` | 查看日志（默认 `log_level=error`） |
| `so-console probe [3\|N\|all]` | 真实握手验证 |
| `so-console gate` / `doctor` / `verify` | 600s 闸门自检 / 全量自检 / 指纹与适配层校验 |
| `so-console users` / `routes` / `conf check` / `paths` | 用户数 / 分流只读 / 配置校验 / 真实路径 |
| `so-console backup` / `rollback [file]` | 备份与回滚 |
| `so-console uninstall [--purge] [--yes]` | 卸载（默认保留配置，加 `--purge` 一并清理） |

## 注意事项

- `webapi_key` 必须与面板一致；授权字段由控制台自动生成。
- 判断节点是否正常以 `so-console probe` 真实握手为准，不要只看端口监听。
- 本地授权 sink 监听 `127.0.0.1:38443`（nft 转发 `127.0.0.1:443`），不占用公网 443。
- 多实例每实例约占 80–95 MB 内存，端口不能冲突。

## 详细文档

[DEPLOY.md](DEPLOY.md) · [CONFIG.md](CONFIG.md) · [CONSOLE.md](CONSOLE.md) · [SECURITY.md](SECURITY.md)
