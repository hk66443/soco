# CONSOLE · `so-console` 命令参考（v2.4）

单文件、无第三方依赖（`python3` ≥ 3.8），amd64 / arm64 同一份。
两种用法等价：**交互控制台**（不带参数）与**直接命令**（适合脚本化）。安装后会自动建立 `/usr/local/bin/so-console` 全局命令。

```bash
so-console                    # 进控制台
so-console status             # 一条命令
```

---

## 0. 设计约定（先看这三行）

| 谁填 | 填什么 |
|---|---|
| **客户** | 节点 ID、协议、面板地址（`webapi_url`）、**面板通信密钥 `webapi_key`**（必须与面板一致；新装必填，重装回车沿用） |
| **VLESS REALITY** | 私钥 / 公钥 / Short ID 在 **XBoard 面板节点页**配置，由 `soco` 启动自动拉取（`soga.conf` 无需填写）；可用 `so-console reality gen/show` 辅助生成或查看 |
| **客户（TLS 协议时）** | 证书方式：`panel` / `self` / `file` / `http` / `dns`，见 [CONFIG.md](CONFIG.md) §3 |
| **控制台自动** | `so**_key`（授权密钥，随机即可；本工程不校验）、目录、证书落盘、hosts、nft 规则、systemd 单元、端口探测、握手验证 |
| **固定与默认** | `type=xboard` / `api=webapi` / `check_interval=60` / `submit_interval=60` / **默认 `log_level=info`（本地人数默认可读；极省磁盘可 `--log-level error`）** |

> 配置文件是 `/etc/so**/so**.conf`（机场/主控信息都在这），真实路径用 `so-console paths` 看；
> 多机场是 `/etc/so**/<实例名>.conf`。字段逐条说明见 [CONFIG.md](CONFIG.md) §2。

---

## 1. 部署

### 1.1 向导（推荐）

```bash
so-console install
```

```
╭─ 安装向导  面板上的四项（任意步骤可输 b 返回上一步 / q 取消）
  ▸ 节点 ID（0/q 取消）
  > 104
  协议列表：
    1 · Shadowsocks 2022（无证书）
    2 · VLESS（默认 REALITY 由面板下发，免本地证书 / 也支持 TLS）
    3 · VMess（TLS，需要证书）
    4 · Trojan（TLS，需要证书）
    5 · AnyTLS（TLS，需要证书）
    6 · Hysteria（TLS/QUIC，需要证书）
  ▸ 选择协议编号 [默认: 1] （b 返回上一步，0/q 取消）
  > 2
  ▸ 面板地址（支持直接填域名，自动补全 https://） （b 返回上一步，q 取消）
  > https://panel.example.com
  说明：webapi_key = 面板节点详情里的「通信密钥」，必须与面板完全一致（不能随便填）
  ▸ 面板通信密钥 webapi_key（必填；确实要本机随机请输入 auto） （b 返回上一步，q 取消）
  > <面板给的通信密钥>

╭─ VLESS 安全传输模式
  1 · REALITY（推荐：私钥 / 公钥 / Short ID 在面板节点页配置，soco 自动拉取，本机无需证书）
  2 · TLS 证书（非 REALITY 场景：面板下发 / 本机自签 / 已有证书 / ACME）
  3 · 无 TLS / 明文（前端已有反代或内网转发）
  ▸ 选择 VLESS 传输模式 [默认: 1] （b 返回上一步，0/q 取消）
  > 1

╭─ 部署参数确认
  节点 ID               · 104
  协议                  · vless
  面板地址              · https://panel.example.com
  ...
  ▸ 确认以上配置并开始部署？ [Y/n] （y 确认 / n 取消 / b 返回修改）
  > y

── 部署 main
  架构                  · amd64
  节点 ID               · 104
  协议                  · vless
  ...
  [1/7] 环境预检           ········ PASS
  [2/7] 目录与二进制        ········ PASS  soco 81.9M
  [3/7] 写入配置（主控信息 + 证书）  PASS  原版模板结构 41 键, log_level=info
  [4/7] 授权 sink + hosts + nft  PASS  hosts +4
  [5/7] systemd 单元       ········ PASS  7 个单元 / daemon-reload / sink 38443 / nft dnat
  [6/7] 启动与状态          ········ PASS  pid=12345 restarts=0 port=49999
  [7/7] 真实握手验证        ········ PASS  TOTAL ok=3/3
```

### 1.1b VLESS REALITY 密钥查看与生成（`reality`）

```bash
so-console reality show   # 拉取并展示面板下发给本机的 REALITY 参数（dest / 私钥状态 / 公钥 / Short ID / flow）
so-console reality gen    # 一键生成标准 X25519 私钥 + 公钥 + 十六进制 Short ID（直接复制贴入 XBoard 面板）
```

### 1.2 一行命令（自动化 / 批量）

```bash
so-console install --node-id 12 --type ss --url https://panel.example.com
so-console install --node-id 13 --type vless --url https://p2.example.com --webapi-key 已有的key
so-console install --node-id 12 --type ss --url https://panel.example.com --dry-run   # 只打印将做什么
so-console install --node-id 12 --type ss --url https://panel.example.com --no-probe  # 跳过握手验证
```

`install` 幂等：**重复执行 = 修复**（配置重写、证书补齐、hosts 缺哪条补哪条、单元重装、服务重启）。

### 1.3 日志级别与本地人数（`--log-level`）

```bash
so-console install ... --log-level info    # 默认：写运行日志，`status`/`users` 可直接读本地人数与面板对照
so-console install ... --log-level error   # 省磁盘模式：只记错误；本地人数显示不可读
```

- 切级别要重启 soco（配置启动时读一次），约 10–20 s 掉线；
- 控制台会把单元的 `LogLevelMax` 一起设好（`info` 时放开，否则 journal 侧过滤掉 INFO 行，照样读不到）；
- 重装会保留客户已选的级别（显式 `--log-level` 才会改）；
- 日志量实测约 1–3 KB/min/节点（60 s 一条 `current user num` 加连接级 INFO）。

---

## 2. 多机场（一台机多个实例）

```bash
so-console inst                                   # 列表：实例 / 节点ID / 协议 / 状态 / 重启
so-console inst new                               # 向导（实例名 → 节点ID → 协议 → 面板）
so-console inst new jp1 --node-id 21 --type vless --url https://p2.example.com
so-console inst start jp1                         # 也可 stop / restart
so-console inst log jp1
so-console inst remove jp1                        # 停服 + 删配置（会二次确认）
```

每个实例 = 独立的 `soco@<名>.service` + 独立配置 `<名>.conf`：

| 项 | 值 |
|---|---|
| 配置文件 | `<inst_dir>/<名>.conf`（`0600`） |
| 单元 | `soco@<名>.service`（`-c <inst_dir>/<名>.conf`） |
| 日志 | `journalctl -u soco@<名>` |
| 端口 | **面板下发**，别和主实例撞；`inst` 列表里能看到状态与重启次数 |

内存参考：单实例 80–95 MB；1 GB 机器最多 2 个，且不要同时压测（适配层状态会互相顶掉）。

---

## 3. 日常运维

| 命令 | 说明 |
|---|---|
| `status` | 一屏总览：服务/端口/人数/闸门计数/分流状态/实例/主程序指纹 |
| `service start\|stop\|restart\|status` | 主服务；`start/restart` 会顺手把 sink 与 nft 转发拉起 |
| `logs [unit] [行数]` | 默认主服务最后 100 行；实例看 `logs soco@jp1` |
| `users` | 本地日志里的 `current user num` vs 面板 `/UniProxy/user` 条数，并给出是否一致 |
| `paths` | 真实路径（配置/二进制/实例/console.conf/端口/架构） |

> **默认 `log_level=info`**：默认可直接通过 `status` / `users` 查看本地用户数，`logs` 可见完整运行日志；若服务器磁盘极紧张，可加 `--log-level error` 重装为只记错误模式。

---

## 4. 验证（判健康只认这个）

| 命令 | 用途 | 期望 |
|---|---|---|
| `probe 3` | 3 个用户真实握手 + 真实转发 | `TOTAL ok=3/3` |
| `probe all` | 面板有多少用户跑多少（串行） | `TOTAL ok=N/N` |
| `probe 120 1,50,89` | 指定下标抽检（第几行用户就写第几） | 全 OK |
| `gate` | 600 秒闸门自检：hosts / sink / 38443 / nft / 10 分钟 key 错误 | 闸门已被压制 |
| `doctor` | 全量自检（17 项，逐项 ✔/✘ + 修复提示） | 全部通过 |
| `verify` | 二进制指纹、`du` 体积、unit 关键行、适配层是否加载 | 适配层已加载 |

`probe` 的口径：从面板取参数 → 每个用户**单独**起一个客户端 → 走 `cdn-cgi/trace` 断言真实出网。
**串行**，任何时刻最多 1 个客户端，不压生产。

探测客户端 `sing-box-probe` 会由 `install.sh` 与 `so-console install` / `probe` 自动下载安装（见 [DEPLOY.md](DEPLOY.md) §2.1），支持 `ss` / `vless` / `vmess` / `trojan` / `anytls` / `hysteria`（v1/v2）。

> 只看端口/`nc -z` 会骗人：闸门打开时端口照样 LISTEN、认证也过，但**不转发**。

---

## 5. 流媒体分流（一键配置与切换，amd64 / arm64 通用）

控制台已内置流媒体路由配置（无需再装 `nfu` / `jq` / `wget` / `screen`），自动拉取实时地区列表、写入 `/etc/soga/routes.toml`（`0600`）、缺 `geoip.dat`/`geosite.dat` 时自动补齐，并走正规 `systemctl restart soco`（保留 `LD_PRELOAD` 与 600s 闸门）：

```bash
so-console routes setup                                 # 交互选择地区 + 输入 UUID + 重启生效
so-console routes setup --area TW --uuid <UUID> --yes   # 非交互一键配置/切换地区（HK/TW/JP/KR/SG/UK/US/TM）
so-console routes uuid                                  # 单独修改流媒体 UUID（并可选刷新路由）
so-console routes status                                # 查看已保存地区、Geo 数据库与 soco 加载状态
so-console routes show                                  # 查看所有出站规则明细
so-console routes validate                              # TOML 语法合法性检查
so-console routes disable [--yes]                       # 停用流媒体分流（备份移除 routes.toml + 重启）
```

- 首次运行会自动兼容读取已有的 `/etc/nfu/config.json`（已设过的 UUID 直接沿用，回车即可）；
- 写入时自动带 `# soco-route-managed` 标记，不会被 `soco-routes-guard` 静默覆盖回其它地区。

---

## 5b. 配置一致性（`conf`）

配置文件的**结构 = 原版发行包那份模板**（41 键 / 63 行），`install` 是合并式写入。用 `conf` 审计：

```bash
so-console conf check   # 对比原版模板：缺哪些键 / 哪些可选值被改过 / 固定项是否符合预期
so-console conf show    # 打印当前配置全文（key 类值脱敏为前 6 位）
so-console conf keys    # 只列键名 + 两边键数
```

输出示例（缺键时）：

```
╭─ 配置一致性（对比原版发行包模板）
  配置文件              · /etc/so**/so**.conf
  模板键数 / 当前键数   · 41 / 10
  ✘ 缺少 31 个原版键：db_host, db_port, … forbidden_bit_torrent
  ! 重跑 so-console install 会按原版模板补齐（客户已有值保留）
  ! 固定项被改动（建议改回）：log_level=debug→info
```

- 缺键 → 退出码 **1**（适合写进巡检脚本）；`install` 会补齐且保留客户已有取值。
- 可选键被改过（如 `dy_limit_enable=true`）只是提示，`install` **不会**覆盖回默认。
- 模板之外的自定义键会列成「多出 N 个模板外键」，同样原样保留。

---

## 6. 数据与恢复

```bash
so-console backup                  # /usr/local/soco + 配置目录 → /root/so-backup-<时间>.tar.gz
so-console rollback                # 列表选择；先停服，恢复后自动起
so-console rollback /root/so-backup-20260101-120000.tar.gz
```

### 6.1 卸载（`uninstall`）

```bash
so-console uninstall                 # 停服务 + 删单元/目录/日志/临时目录 + 清 hosts/nft，**保留** /etc/so** 配置
so-console uninstall --purge         # 连配置（/etc/so**、/etc/soco）一起删
so-console uninstall --yes --purge   # 非交互（脚本里必须显式给 --yes）
```

- 先停并禁用所有本项目单元（含 `soco@<实例>`），再按 `/proc/<pid>/exe` 杀残留进程
  —— 不用 `pkill -f`：模式串会出现在自己的命令行里，把自己也杀掉；
- 删单元文件、`bin_dir`、项目目录、watchdog 日志、`/var/tmp` 下的探针临时目录；
- `/etc/hosts` 只删本项目加的 4 条授权域名；nft 只删本项目自己的 `ip nat redir` 链与遗留的 `ip soco_sink` 表
  —— **不删整张 `ip nat`**：docker / iptables-nft / 防火墙的 NAT 链也在那张表里；
- **默认保留 `/etc/so**`**（`so**.conf` / `routes.toml` / 证书），重装可沿用；
- 非 tty 又没给 `--yes` → rc=2，且**什么都不动**（线上实测：units 4→4、二进制仍在、soco PID 未变）。

---

## 7. 交互控制台

```
╭─────────────────────────────────────────────────────────────
│ so-console 2.4   amd64          2026-01-01 12:00:00
│ 节点: #104 (vless)   服务: active
╰─────────────────────────────────────────────────────────────
  ── deploy ────────────────────────────
   1 install   部署 / 修复本机节点（向导：ID / 协议 / 面板 / 安全模式）
   2 inst      多机场：部署 / 查看 / 启停 / 删除实例
  ── 运维 ──────────────────────────────
   3 status    状态总览（服务 / 端口 / 人数 / 闸门 / 分流）
   4 service   启动 / 停止 / 重启
   5 logs      日志（默认主服务最后 100 行）
   6 users     本地 vs 面板用户数
  ── 验证 ──────────────────────────────
   7 probe     真实握手（3 / N / all，实时输出）
   8 gate      600 秒闸门自检
   9 doctor    全量自检
  10 verify    指纹 / 适配层 / 单元
  ── 数据 ──────────────────────────────
  11 routes    流媒体分流（一键配置 / 切换地区 / UUID / 校验 / 停用）
  12 backup    备份（二进制 + 配置）
  13 rollback  从备份回滚
  14 paths     真实路径
  15 conf      配置一致性（对比原版 soga 模板）
  16 reality   VLESS REALITY 工具（查看面板下发参数 / 生成私钥·公钥·Short ID）
  ── 卸载 ──────────────────────────────
  17 uninstall 卸载本项目（停服务 + 删单元/目录/端口/hosts/nft，可保留配置）
    0 quit     退出控制台（支持 0 / q / exit / Ctrl+C）

  ▸ 请选择编号（1–17）或直接输入命令 （0 / q 退出，? 帮助）
  so> 
```

- 所有输入提示统一先独立换行输出再读输入，兼容普通 SSH、WebSSH 与带独立输入框的终端；
- 选编号进对应功能；带子参数的选项（`inst` / `service` / `logs` / `probe` / `routes` / `backup` / `rollback` / `conf` / `reality` / `uninstall`）直接展开编号子菜单（子菜单与向导内均支持 `b` 返回上一步、`0/q/Ctrl+C` 返回主菜单）；
- 也可以直接敲编号+参数或命令：`so> 4 restart`、`so> probe 3`、`so> reality gen`、`so> inst log jp1`、`so> logs soco 40`；
- 交互终端下每条命令执行完毕后按回车返回主菜单（输入 `q`/`0` 直接退出），避免菜单刷屏覆盖结果。

---

## 8. 配置文件 `/etc/so/console.conf`

`install` 写一次；要换路径/服务名就改这里（每行 `key=value`）：

```ini
pkg=/root/so
bin_dir=/usr/local/soco
conf=/etc/so**/so**.conf
inst_dir=/etc/so**
service=soco
port=
arch=amd64
```

| 键 | 含义 |
|---|---|
| `pkg` | 项目目录（探针 / watchdog 从这里拷） |
| `bin_dir` | 二进制与 sink 证书目录 |
| `conf` | 主节点配置 |
| `inst_dir` | 多实例配置目录 |
| `service` | 主单元名（不带 `.service`） |
| `port` / `arch` | 留空自动探测 |

`SO_CONSOLE_CONF=/path/to/other.conf` 可指向另一份配置（一台机演练两套方案）。

---

## 9. 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功 / 检查通过 |
| 1 | 检查未通过或操作未达成 |
| 2 | 参数错误 / 环境预检失败（缺命令、缺二进制、非 root）/ 非交互删除类操作缺 `--yes` |
| 130 | 用户 `Ctrl-C` 取消 |