# CONSOLE · `soco` 统一命令与交互控制台参考（v3.1）

单文件、无第三方依赖（`python3` ≥ 3.8），amd64 / arm64 同一份。
安装后自动建立全局主命令 **`soco`**（`/usr/local/bin/soco` 与 `/usr/bin/soco`，同时保留 `so-console` 与 `/usr/bin/soga` 向下兼容）。两种用法完全等价：**交互控制台**（直接运行 `soco`）与**快捷命令行**（`soco <子命令> [参数]`）。

```bash
soco                          # 进入交互控制台
soco help                     # 查看全部快捷命令
soco status                   # 查看默认主节点中文状态总览
soco status jp1               # 查看指定多机场实例状态
soco restart                  # 重启主服务（soco restart jp1 重启指定实例）
```

---

## 0. 设计约定（先看这四行）

| 谁填 | 填什么 |
|---|---|
| **客户** | 节点 ID、协议、面板地址（`webapi_url`）、**面板通信密钥 `webapi_key`**（必须与面板一致；新装必填，重装回车沿用） |
| **VLESS REALITY** | 私钥 / 公钥 / Short ID 在 **XBoard 面板节点页**配置，由 `soco` 启动自动拉取（`soga.conf` 无需填写）；可用 `soco reality gen/show` 辅助生成或核验 |
| **客户（TLS 协议时）** | 证书方式：`panel` / `self` / `file` / `http` / `dns`，见 [CONFIG.md](CONFIG.md) §3 |
| **控制台自动** | `so**_key`（授权密钥，随机即可；本工程不校验）、目录、证书落盘、hosts、nft 规则、systemd 单元、端口探测、握手验证 |
| **固定与默认** | `type=xboard` / `api=webapi` / `check_interval=60` / `submit_interval=60` / **默认 `log_level=info`（本地人数默认可读；极省磁盘可 `--log-level error`）** |

> 配置文件是 `/etc/so**/so**.conf`（默认主节点信息都在这），真实路径用 `soco paths` 查看；
> 多机场实例是 `/etc/so**/<实例名>.conf`。字段逐条说明见 [CONFIG.md](CONFIG.md) §2。

---

## 1. 主节点部署与修复（`soco install`）

### 1.1 交互向导（推荐）

```bash
soco install
```

```
╭─ 安装向导  面板上的四项（任意步骤可输 b 返回上一步 / q 取消）
  ▸ 节点 ID （0/q 取消）
  > 104
  协议列表：
  [1] Shadowsocks 2022（无证书）
  [2] VLESS（默认 REALITY 由面板下发，免本地证书 / 也支持 TLS）
  [3] VMess（TLS，需要证书）
  [4] Trojan（TLS，需要证书）
  [5] AnyTLS（TLS，需要证书）
  [6] Hysteria（TLS/QUIC，需要证书）
  ▸ 选择协议编号 [默认: 1] （b 返回上一步，0/q 取消）
  > 2
  ▸ 面板地址（支持直接填域名，自动补全 https://） （b 返回上一步，q 取消）
  > https://panel.example.com
  说明：webapi_key = 面板节点详情里的「通信密钥」，必须与面板完全一致（不能随便填）
  ▸ 面板通信密钥 webapi_key（必填；确实要本机随机请输入 auto） （b 返回上一步，q 取消）
  > <面板给的通信密钥>

╭─ VLESS 安全传输模式
  [1] REALITY（推荐：私钥 / 公钥 / Short ID 在面板节点页配置，soco 自动拉取，本机无需证书）
  [2] TLS 证书（非 REALITY 场景：面板下发 / 本机自签 / 已有证书 / ACME）
  [3] 无 TLS / 明文（前端已有反代或内网转发）
  ▸ 选择 VLESS 传输模式 [默认: 1] （b 返回上一步，0/q 取消）
  > 1

╭─ 部署参数确认
  节点 ID          · 104
  协议             · vless
  面板地址         · https://panel.example.com
  ...
  ▸ 确认以上配置并开始部署？ [Y/n] （y 确认 / n 取消 / b 返回修改）
  > y

  [1/7] 环境预检               ···· 通过
  [2/7] 目录与二进制           ···· 通过  soco 81.9M
  [3/7] 写入配置（主控信息 + 证书） ···· 通过  原版模板结构 41 键, log_level=info
  [4/7] 授权 sink + hosts + nft ···· 通过  hosts +4
  [5/7] systemd 单元           ···· 通过  7 个单元 / daemon-reload / sink 38443 / nft dnat
  [6/7] 启动与状态             ···· 通过  pid=12345 restarts=0 port=49999 就绪 12s
  [7/7] 真实握手验证           ···· 通过  TOTAL ok=3/3
```

### 1.1b VLESS REALITY 参数查看与密钥生成（`soco reality`）

```bash
soco reality show   # 拉取并展示面板下发给本机的 REALITY 参数（dest / 私钥状态 / 公钥 / Short ID / flow）
soco reality gen    # 一键生成标准 X25519 私钥 + 公钥 + 十六进制 Short ID（直接复制贴入 XBoard 面板）
```

### 1.2 一行命令（自动化 / 批量）

```bash
soco install --node-id 12 --type ss --url https://panel.example.com --webapi-key <面板密钥>
soco install --node-id 13 --type vless --url https://p2.example.com --webapi-key <面板密钥>
soco install --node-id 12 --type ss --url https://panel.example.com --dry-run   # 只预演不改系统
soco install --node-id 12 --type ss --url https://panel.example.com --no-probe  # 跳过握手验证
```

`install` 幂等：**重复执行 = 修复**（自动预填已有配置、保留可选自定义项、备份旧配置、补齐 hosts/单元并重启验证）。

### 1.3 日志级别与本地人数（`--log-level`）

```bash
soco install ... --log-level info    # 默认：写运行日志，`status`/`users` 可直接读本地人数与面板对照
soco install ... --log-level error   # 省磁盘模式：只记错误；本地人数显示不可读
```

---

## 2. 多机场实例管理（`2 inst` / `soco inst`，完整增删改查）

一台机器除默认主节点 `soco` 外，可按实例名挂多个独立机场/节点；每个实例拥有独立配置文件、独立 `soco@<实例名>.service` 与独立私有日志目录：

```bash
# 查：一览表（节点/协议/中文运行状态/端口/内存/重启/面板域名）与单实例详细中文状态
soco inst                         # 等价 soco list / soco inst list
soco inst status jp1              # 等价 soco status jp1（端口/人数/内存/日志计数详查）
soco inst users jp1               # 等价 soco users jp1（本地 vs 面板用户数对照）
soco inst probe jp1 3             # 对指定实例跑 3 用户真实握手测试

# 增：新增多机场实例
soco inst new                     # 交互向导（实例名 → 节点ID → 协议 → 面板 → 安全模式）
soco inst new jp1 --node-id 21 --type vless --url https://p2.example.com --webapi-key <key>

# 改：修改实例配置与重命名
soco inst edit jp1                # 预填 jp1 原有配置进入向导，修改后自动重启生效
soco inst edit jp1 --node-id 22   # 非交互直接改单项并重启
soco inst rename jp1 jp2          # 重命名实例（同步迁移 .conf / 私有日志 / 自签证书与单元）

# 控与删：启停 / 重启 / 日志 / 删除
soco inst start jp1               # 也支持顶层快捷：soco start jp1
soco inst stop jp1                # 也支持顶层快捷：soco stop jp1
soco inst restart jp1             # 也支持顶层快捷：soco restart jp1
soco inst log jp1                 # 也支持顶层快捷：soco logs jp1 80
soco inst remove jp1 [--yes]      # 停服 + 删除配置与私有目录（交互需二次确认）
```

| 项 | 值 |
|---|---|
| 配置文件 | `<inst_dir>/<实例名>.conf`（`0600`） |
| 私有隔离目录 | `<inst_dir>/instances/<实例名>/`（独立日志与 IP-用户缓存） |
| 服务单元 | `soco@<实例名>.service`（`-c <inst_dir>/%i.conf`） |
| 业务端口 | **由各自面板下发**，部署前自动做端口冲突预检 |

内存参考：单实例 80–95 MB；1 GB 机器最多 2 个，且不要同时压测。

---

## 3. 日常运维与中文状态总览

| 命令 | 说明 |
|---|---|
| `soco status [实例名]` | 中文状态总览：主节点信息 / 架构 / 服务运行态 / 时长·内存·CPU / 端口监听 / 本地用户数 / 日志计数 / 流媒体分流 / 守护进程 / 多机场摘要 |
| `soco start\|stop\|restart [实例名]` | 顶层快捷启停与重启（省略实例名 = 主服务；带实例名 = 指定多机场） |
| `soco enable\|disable [实例名]` | 开启或取消开机自启 |
| `soco service [start\|stop\|restart\|status\|enable\|disable]` | 主服务管理子菜单/命令 |
| `soco logs [单元\|实例名] [行数] [-f]` | 查看或实时追踪日志（别名 `soco log`，默认主服务最后 100 行，支持实例名如 `soco log jp1 50` 或 `-f` 追踪） |
| `soco users [实例名]` | 本地日志里的 `current user num` vs 面板 `/UniProxy/user` 条数对照 |
| `soco paths` | 查看全部真实文件路径与全局命令入口 |

---

## 4. 验证（判健康只认真实握手）

| 命令 | 用途 | 期望 |
|---|---|---|
| `soco probe 3` | 3 个用户真实握手 + 真实转发（实时逐行输出） | `TOTAL ok=3/3` |
| `soco probe all` | 面板全量用户串行真实握手 | `TOTAL ok=N/N` |
| `soco probe 120 1,50,89` | 指定下标抽检 | 全 OK |
| `soco gate` | 600 秒闸门自检：hosts / sink / 38443 / nft / 近 10 分钟授权异常 | 闸门已被压制（正常） |
| `soco doctor` | 全量 17 项自检（逐项 ✔/✘ + 中文修复指引） | 全部通过 |
| `soco verify` | 二进制指纹、体积、unit 关键行、适配层是否加载 | 适配层已加载 |

---

## 5. 流媒体分流（`soco routes`，amd64 / arm64 通用）

```bash
soco routes setup                                 # 交互选择地区 + 输入 UUID + 重启生效
soco routes setup --area TW --uuid <UUID> --yes   # 非交互一键配置/切换地区（HK/TW/JP/KR/SG/UK/US/TM）
soco routes uuid                                  # 单独修改流媒体 UUID（并可选刷新路由）
soco routes status                                # 查看已保存地区、Geo 数据库与 soco 加载状态
soco routes show                                  # 查看所有出站规则明细
soco routes validate                              # TOML 语法合法性检查
soco routes disable [--yes]                       # 停用流媒体分流（备份移除 routes.toml + 重启）
```

---

## 6. 配置审计、备份、回滚与卸载

```bash
# 配置一致性审计（也支持别名 soco config）
soco conf check                    # 对比原版 soga 模板：缺键 / 自定义项 / 固定项
soco conf show                     # 打印当前配置全文（密钥自动脱敏）
soco conf keys                     # 列出全部配置键名
soco conf get webapi_key           # 读取单个键的完整明文值

# 备份与回滚
soco backup [--keep N]             # /usr/local/soco + 配置目录 → /root/so-backup-<时间>.tar.gz（默认留 3 份）
soco rollback [备份文件] [--yes]   # 列表选择或指定文件；停服恢复后自动拉起

# 卸载
soco uninstall                     # 停服务 + 删单元/目录/日志/hosts/nft，保留 /etc/soga 配置
soco uninstall --purge             # 连同配置目录（/etc/soga、/etc/soco、/etc/so）一并删除
soco uninstall --yes --purge       # 非交互卸载
```

---

## 7. 交互控制台主菜单（直接执行 `soco`）

```
╭─────────────────────────────────────────────────────────────
│ soco 3.1   arm64          2026-12-19 15:10:00
│ 主节点: #104 (VLESS) · 服务: 运行中 · 多机场实例: 2 个
╰─────────────────────────────────────────────────────────────
  ── 部署 ──────────────────────────────────
  [ 1] install   部署 / 修复主节点（向导：ID / 协议 / 面板 / 安全模式）
  [ 2] inst      多机场管理（一览 / 单实例状态 / 新增 / 修改 / 改名 / 启停 / 删除）
  ── 运维 ──────────────────────────────────
  [ 3] status    主节点状态总览（默认 soco：服务 / 端口 / 人数 / 分流 / 守护）
  [ 4] service   主服务启停 / 重启 / 开机自启
  [ 5] logs      查看日志（默认主服务最后 100 行，支持实例名）
  [ 6] users     本地 vs 面板用户数对照
  ── 验证 ──────────────────────────────────
  [ 7] probe     真实握手验证（3 / N / all，实时输出）
  [ 8] gate      600 秒闸门自检
  [ 9] doctor    全量 17 项自检
  [10] verify    程序指纹 / 适配层 / 服务单元校验
  ── 数据 ──────────────────────────────────
  [11] routes    流媒体分流（一键配置 / 切换地区 / UUID / 校验 / 停用）
  [12] backup    备份（二进制 + 配置）
  [13] rollback  从备份回滚
  [14] paths     真实文件路径与全局命令
  [15] conf      配置一致性（对比原版 soga 模板）
  [16] reality   VLESS REALITY 工具（查看面板下发参数 / 生成私钥·公钥·Short ID）
  ── 卸载 ──────────────────────────────────
  [17] uninstall 卸载本项目（停服务 + 删单元/目录/端口/hosts/nft，可保留配置）
  [ 0] quit      退出控制台（支持 0 / q / exit / Ctrl+C）

  ▸ 请选择编号（1–17）或直接输入命令 （如 status / restart / inst / help；0 或 q 退出）
  soco> 
```

- 全控制台选项统一采用紧凑 `[编号] 描述` 排版，编号紧贴选项文字，一目了然；
- 所有输入提示独立换行输出并强制刷新，兼容普通 SSH、WebSSH 与带独立输入框的终端；
- 向导与子菜单全程支持 `b` 逐级返回上一步（含证书配置内部与多机场选实例）、`0` / `q` / `Ctrl+C` 返回上级或主菜单；
- 交互终端下每条命令执行完毕后按回车返回主菜单（输入 `q`/`0` 直接退出；卸载成功后自动退出控制台）。

---

## 8. 配置文件 `/etc/so/console.conf` 与退出码

`soco install` 自动持久化路径配置（每行 `key=value`：`pkg`、`bin_dir`、`conf`、`inst_dir`、`service`、`port`、`arch`），可用 `SO_CONSOLE_CONF=/path/to/other.conf` 覆盖。

| 退出码 | 含义 |
|---|---|
| `0` | 成功 / 检查通过 |
| `1` | 检查未通过或操作未达成 |
| `2` | 参数错误 / 环境预检失败 / 非交互删除缺 `--yes` |
| `130` | 用户取消（`q` / `Ctrl-C` / EOF） |
