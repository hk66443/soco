# soco

amd64 / arm64 节点一键部署与运维工具（支持 `ss` / `vless` / `vmess` / `trojan` / `anytls` / `hysteria`，内置交互控制台与多实例管理）。

## 环境要求

- Debian 11/12/13 或 Ubuntu 22.04+（systemd、root）
- `x86_64`（≥1 GB 内存）或 `aarch64`（≥2 GB 内存），磁盘剩余 ≥350 MB
- 缺 `nftables` / `openssl` / `iproute2` / `libjson-c5` / `sing-box-probe` 时自动补齐；纯 IPv6 服务器自动检测并配置 NAT64/DNS64

## 一键安装 / 更新

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh)
```

> 纯 IPv6 机器若首次连 `raw.githubusercontent.com` 还不通，可先加一条 DNS64 再执行：
> ```bash
> echo 'nameserver 2001:67c:2b0::4' >> /etc/resolv.conf
> bash <(curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh)
> ```
> 脚本随后会自动检测纯 IPv6 环境、固化可用 NAT64/DNS64（或自动切镜像）、补齐 `nft` 等系统依赖、下载对应架构二进制与 `sing-box-probe`、同步运行脚本并建全局命令 `so-console`，最后进入交互控制台（选 `1 install` 填节点 ID、协议、面板地址、`webapi_key`）。

非交互直接安装：

```bash
curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh | bash -s -- \
  install --node-id 12 --type ss --url https://panel.example.com --webapi-key <面板密钥>
```

- TLS 协议（`vmess` / `trojan` / `anytls` / `hysteria`）需加证书参数：`--cert-mode panel|self|file|http|dns`
  - 自签：`--cert-mode self --cert-domain node.example.com`
  - 已有证书（支持直接填目录自动识别）：`--cert-mode file --cert-domain node.example.com --cert-dir /etc/ssl/certs/`
- 环境变量：`SO_SKIP_PULL=1`（不更新代码）、`SO_SKIP_BIN=1`（不下载二进制）、`SO_SKIP_PROBE_BIN=1`（不下载 `sing-box-probe`）、`SO_FORCE_BIN=1`（强制覆盖二进制）、`SO_FORCE_PROBE_BIN=1`（强制重装 `sing-box-probe`）、`SO_SINGBOX_VER=v1.14.9`、`SO_GH_PROXY=https://...`（指定 GitHub 镜像）、`SO_SKIP_DEPS=1`、`SO_SKIP_IPV6_FIX=1`、`SO_DEST=/root/so`、`SO_BIN_DIR=/usr/local/soco`

## 常用命令

入口：安装后自动创建全局命令 `so-console`（指向 `/root/so/console/so-console`；另提供 `/usr/bin/soco` 与 `/usr/bin/soga` 兼容脚本）。

| 命令 | 说明 |
|---|---|
| `so-console` | 打开交互菜单 |
| `so-console install [参数]` | 部署 / 修复（幂等，默认 `log_level=info` 可读本地人数；支持 `--log-level error`、`--dry-run`、`--no-probe`） |
| `so-console inst [new\|start\|stop\|restart\|log\|remove]` | 多机场多实例管理 |
| `so-console status` / `service [start\|stop\|restart]` | 状态总览 / 主服务启停 |
| `so-console logs [unit] [行数]` | 查看日志（默认主服务最后 100 行） |
| `so-console probe [3\|N\|all]` | 真实握手验证 |
| `so-console gate` / `doctor` / `verify` | 600s 闸门自检 / 全量自检 / 指纹与适配层校验 |
| `so-console routes [setup\|uuid\|status\|show\|validate\|disable]` | 流媒体分流一键配置/切换地区/改 UUID（amd64/arm64 通用） |
| `so-console users` / `conf check` / `reality` / `paths` | 用户数 / 配置校验 / VLESS REALITY 参数查看与生成 / 真实路径 |
| `so-console backup` / `rollback [file]` | 备份与回滚 |
| `so-console uninstall [--purge] [--yes]` | 卸载（默认保留配置，加 `--purge` 一并清理） |

## 注意事项

- `webapi_key` 必须与面板一致；授权字段由控制台自动生成。
- 判断节点是否正常以 `so-console probe` 真实握手为准，不要只看端口监听。
- 本地授权 sink 监听 `127.0.0.1:38443`（nft 转发 `127.0.0.1:443`），不占用公网 443。
- 多实例每实例约占 80–95 MB 内存，端口不能冲突。

## 详细文档

[DEPLOY.md](DEPLOY.md) · [CONFIG.md](CONFIG.md) · [CONSOLE.md](CONSOLE.md) · [SECURITY.md](SECURITY.md)
