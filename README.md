# soco（v3.1）

`amd64` / `arm64` 节点一键部署与多机场运维工具（支持 `ss` / `vless` / `vmess` / `trojan` / `anytls` / `hysteria`）。

安装后统一使用全局快捷命令 **`soco`**（不带参数进入交互控制台，带参数直接执行任意命令，例如 `soco help`、`soco status`、`soco inst`、`soco restart`；同时保留 `so-console` 与 `soga` 向下兼容别名）。

## 环境要求

- Debian 11/12/13 或 Ubuntu 22.04+（systemd、root）
- `x86_64`（≥1 GB 内存）或 `aarch64`（≥2 GB 内存），磁盘剩余 ≥350 MB
- 缺 `nftables` / `openssl` / `iproute2` / `libjson-c5` / `sing-box-probe` 时自动补齐；纯 IPv6 服务器自动检测并配置 NAT64/DNS64

## 一键安装 / 更新

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh)
```

也支持管道交互执行：

```bash
curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh | bash
```

> 纯 IPv6 机器若首次连 `raw.githubusercontent.com` 还不通，可先加一条 DNS64 再执行：
> ```bash
> echo 'nameserver 2001:67c:2b0::4' >> /etc/resolv.conf
> bash <(curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh)
> ```
> 脚本会自动检测纯 IPv6 环境、固化可用 NAT64/DNS64（或自动切镜像）、补齐 `nft` 等系统依赖、下载对应架构二进制与 `sing-box-probe`、同步运行脚本并建全局命令 `soco`，最后进入交互控制台（选 `1 install` 按向导部署，任意步骤支持 `b` 返回上一步 / `q` 取消）。

非交互直接安装：

```bash
curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh | bash -s -- \
  install --node-id 12 --type ss --url https://panel.example.com --webapi-key <面板密钥>
```

- **VLESS + REALITY**：私钥 / 公钥 / Short ID 在 XBoard 面板节点页配置并由节点自动拉取，`soga.conf` 无需填写（可用 `soco reality show` 核验，`soco reality gen` 生成密钥对贴入面板）
- **TLS 协议**（`vmess` / `trojan` / `anytls` / `hysteria`）需加证书参数：`--cert-mode panel|self|file|http|dns`
  - 自签：`--cert-mode self --cert-domain node.example.com`
  - 已有证书（支持直接填目录自动识别）：`--cert-mode file --cert-domain node.example.com --cert-dir /etc/ssl/certs/`
- **环境变量**：`SO_SKIP_PULL=1`（不更新代码）、`SO_SKIP_BIN=1`（不下载二进制）、`SO_SKIP_PROBE_BIN=1`（不下载 `sing-box-probe`）、`SO_FORCE_BIN=1`（强制覆盖二进制）、`SO_FORCE_PROBE_BIN=1`（强制重装 `sing-box-probe`）、`SO_SINGBOX_VER=v1.14.9`、`SO_GH_PROXY=https://...`（指定 GitHub 镜像）、`SO_SKIP_DEPS=1`、`SO_SKIP_IPV6_FIX=1`、`SO_DEST=/root/so`、`SO_BIN_DIR=/usr/local/soco`

## 常用快捷命令（统一 `soco` 入口）

安装后自动创建全局主命令 **`soco`**（`/usr/local/bin/soco` 与 `/usr/bin/soco`；保留 `so-console` 与 `/usr/bin/soga` 兼容别名）。

| 命令 | 说明 |
|---|---|
| `soco` | 打开交互控制台（支持编号或直接输入命令） |
| `soco help` / `soco -v` | 查看全部快捷命令帮助（支持任意子命令 `--help`）/ 查看版本号（`v3.1`） |
| `soco install [参数]` | 部署 / 修复主节点（幂等，自动预填已有配置与证书，默认 `log_level=info`） |
| `soco status [实例名]` | 中文状态总览（省略实例名 = 默认主节点 `soco`；带实例名 = 指定多机场详情；含 nft 规则实检） |
| `soco start\|stop\|restart [实例名]` | 启停或重启（主服务 / `main` 或指定多机场实例；也支持 `enable\|disable`） |
| `soco inst` / `soco list` | 多机场管理：一览 / 单实例状态 / 新增 / 修改 / 改名 / 启停 / 测握手 / 删除 |
| `soco logs [单元\|实例名] [行数] [-f]` | 查看或实时追踪日志（别名 `soco log`，默认主服务最后 100 行，支持实例名与 `-f`） |
| `soco users [实例名]` | 本地 vs 面板用户数对照（主节点或指定多机场实例） |
| `soco probe [3\|N\|all]` | 真实握手验证（支持全协议与 VLESS+REALITY+gRPC/WS，实时逐行输出进度） |
| `soco reality [show\|gen] [实例名]` | 查看面板下发的 VLESS REALITY 参数 / 一键生成 X25519 私钥·公钥·Short ID |
| `soco routes [setup\|uuid\|status\|show\|validate\|disable]` | 流媒体分流一键配置/切换地区/改 UUID（amd64/arm64 通用） |
| `soco gate` / `soco doctor` / `soco verify` | 600 秒闸门自检 / 17 项全量自检 / 指纹与适配层校验 |
| `soco conf [check\|show\|keys\|get] [实例名]` / `soco paths` | 配置一致性审计（别名 `soco config`，支持实例名）/ 查看真实路径 |
| `soco backup [--keep N]` / `soco rollback [文件]` | 备份与回滚 |
| `soco uninstall [--purge] [--yes]` | 卸载（默认保留 `/etc/soga` 配置，加 `--purge` 一并清理） |

## 注意事项

- `webapi_key` 必须与面板一致；授权字段 `soga_key` 由控制台自动生成。
- 判断节点是否正常以 `soco probe` 真实握手为准，不要只看端口监听。
- 本地授权 sink 监听 `127.0.0.1:38443`（nft 转发 `127.0.0.1:443`），不占用公网 443。
- 多机场每实例约占 80–95 MB 内存，端口由各自面板下发，不能冲突；用 `soco inst` 统一增删改查。

## v3.1 更新要点

- **紧凑交互布局与清晰层级**：全控制台主菜单、所有子菜单与向导选项统一改为紧凑 `[编号] 描述` 排版（消除编号与文字间的长空白），收紧键值对齐宽度，修正 ANSI/中文宽度计算；多机场选实例按 `b`/`0` 返回上一级子菜单，证书向导支持内部逐级按 `b` 返回并完整预填已有证书参数，卸载成功后自动退出控制台。
- **核心逻辑与可靠性修复**：修复已有配置向导输入 `auto` 隐藏新密钥、`soco inst edit` 命令行证书覆盖与切协议校验、多机场部署覆盖全局 `LogLevelMax`、VLESS+REALITY+gRPC/WS 握手与探活、`watchdog` 回环拦截公网回退、`status` nft 规则实检、多机场端口冲突与就绪等待、`uninstall` 保留原版 `soga.service`、`soco restart main` / `soco logs -f` / `soco <cmd> --help` / `soco config <实例名>` 及 `install.sh` 管道带参交互支持。

## 详细文档

[DEPLOY.md](DEPLOY.md) · [CONFIG.md](CONFIG.md) · [CONSOLE.md](CONSOLE.md) · [packaging/MULTI_INSTANCE.md](packaging/MULTI_INSTANCE.md) · [SECURITY.md](SECURITY.md)
