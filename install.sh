#!/usr/bin/env bash
# soco 一键部署引导：纯 IPv6/NAT64 检测 → 自动补齐依赖 → 拉项目 → 拉二进制 + sing-box-probe → 进交互控制台
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh)
#   curl -fsSL https://raw.githubusercontent.com/hk66443/soco/main/install.sh | bash
#
# 带参数则直接执行对应命令（不进菜单）：
#   ... | bash -s -- install --node-id 12 --type ss --url https://panel.example.com --webapi-key <密钥>
#
# 可用环境变量覆盖：
#   SO_REPO=user/repo   SO_BRANCH=main   SO_DEST=/root/so
#   SO_VER=v2.18.1      （soco 二进制 release 的 tag）
#   SO_SINGBOX_VER=v1.14.9  （探测客户端 sing-box-probe 版本）
#   SO_GH_PROXY=https://... （指定 GitHub 加速前缀；纯 v6 且 NAT64 不可用时自动探测）
#   SO_SKIP_PULL=1      （不拉/不更新项目文件，沿用现有的 ${SO_DEST}）
#   SO_SKIP_BIN=1       （跳过二进制下载，自己放 /usr/local/soco/）
#   SO_SKIP_PROBE_BIN=1 （跳过自动下载 sing-box-probe）
#   SO_FORCE_BIN=1      （即使已有二进制也重新下载覆盖）
#   SO_FORCE_PROBE_BIN=1（即使已有 sing-box-probe 也重新下载覆盖）
#   SO_SKIP_DEPS=1      （跳过自动安装 nftables/openssl 等系统包）
#   SO_SKIP_IPV6_FIX=1  （跳过纯 IPv6 自动配置 NAT64/DNS64）
set -euo pipefail

# su 非登录 shell 可能缺少 /usr/sbin，导致已安装的 nft / ss / ldconfig 找不到
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

REPO="${SO_REPO:-hk66443/soco}"
BRANCH="${SO_BRANCH:-main}"
DEST="${SO_DEST:-/root/so}"
VER="${SO_VER:-v2.18.1}"
SB_VER="${SO_SINGBOX_VER:-v1.14.9}"
BIN_DIR="${SO_BIN_DIR:-/usr/local/soco}"
GH_PROXY="${SO_GH_PROXY:-}"
GH_MIRRORS=(
    "https://gh-proxy.com/"
    "https://ghfast.top/"
    "https://ghproxy.net/"
    "https://mirror.ghproxy.com/"
)

say() { printf '%s\n' "$*"; }
die() { printf '!! %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "请用 root 执行（安装要写 /usr/local/soco 与 systemd 单元）"

# 跨脚本写锁（与 so-console / soco-multi.sh 共用 /var/lock/soco-ops.lock），防止并发安装互相踩踏；
# 在 exec so-console 之前显式释放 fd 9，避免控制台内部再次加锁冲突。
LOCK_FD_OPEN=0
if command -v flock >/dev/null 2>&1; then
    LOCK_FILE="/var/lock/soco-ops.lock"
    [ -d /var/lock ] || LOCK_FILE="/tmp/.so-console.deploy.lock"
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        die "另一个 soco 安装/运维任务正在执行（${LOCK_FILE}），请等待完成后再试"
    fi
    LOCK_FD_OPEN=1
fi

# 临时目录统一由 trap 收：以前每个失败分支都要自己 rm -rf，漏一个就在 /var/tmp 里留一个解包目录
TMP_PATHS=()
cleanup_tmp() {
    local d
    for d in "${TMP_PATHS[@]:-}"; do
        [ -n "$d" ] && rm -rf "$d"
    done
}
trap cleanup_tmp EXIT

# ── 0. 基础包安装辅助（按需更新索引，只执行一次 apt-get update）────────────────
APT_UPDATED=0
pkg_install() {
    [ "$#" -gt 0 ] || return 0
    if command -v apt-get >/dev/null 2>&1; then
        local apt_opts=(-o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o Acquire::Retries=2)
        if [ "$APT_UPDATED" = "0" ]; then
            DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" update -qq >/dev/null 2>&1 || true
            APT_UPDATED=1
        fi
        DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" install -y -qq "$@" >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
        dnf --setopt=timeout=15 --setopt=retries=2 install -y -q "$@" >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
        yum --setopt=timeout=15 --setopt=retries=2 install -y -q "$@" >/dev/null 2>&1
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache -q "$@" >/dev/null 2>&1
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm --needed "$@" >/dev/null 2>&1
    else
        return 1
    fi
}

# 缺最基础的 curl / tar / python3 时先尝试自动装
ensure_bootstrap_tools() {
    local miss=()
    command -v curl    >/dev/null 2>&1 || miss+=(curl)
    command -v tar     >/dev/null 2>&1 || miss+=(tar)
    command -v python3 >/dev/null 2>&1 || miss+=(python3)
    if [ "${#miss[@]}" -gt 0 ] && [ "${SO_SKIP_DEPS:-0}" != "1" ]; then
        say "== 补齐基础工具：${miss[*]}"
        pkg_install "${miss[@]}" || true
    fi
    command -v curl    >/dev/null 2>&1 || die "缺 curl，先手动安装 curl"
    command -v tar     >/dev/null 2>&1 || die "缺 tar，先手动安装 tar"
    command -v python3 >/dev/null 2>&1 || die "缺 python3（控制台是 python 脚本），先手动安装 python3"
}

# ── 0.1 纯 IPv6 检测：无可用 IPv4 且直连 GitHub 失败时，自动配 NAT64/DNS64 或代理 ──
dns64_query_github() {
    local ns="$1"
    python3 - "$ns" <<'PY' 2>/dev/null || true
import socket, struct, sys

ns = sys.argv[1]
tid = 0x534f
q = struct.pack('!HHHHHH', tid, 0x0100, 1, 0, 0, 0) + b'\x06github\x03com\x00' + struct.pack('!HH', 28, 1)
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.settimeout(3.0)
try:
    s.sendto(q, (ns, 53))
    resp, _ = s.recvfrom(2048)
finally:
    s.close()

if len(resp) < 12:
    sys.exit(0)
qd, an = struct.unpack('!HH', resp[4:8])

def skip_name(buf, pos):
    for _ in range(64):
        if pos >= len(buf):
            return len(buf)
        ln = buf[pos]
        if ln == 0:
            return pos + 1
        if (ln & 0xc0) == 0xc0:
            return pos + 2
        pos += 1 + ln
    return len(buf)

pos = 12
for _ in range(qd):
    pos = skip_name(resp, pos) + 4
for _ in range(an):
    pos = skip_name(resp, pos)
    if pos + 10 > len(resp):
        break
    rtype, rcls, _ttl, rdlen = struct.unpack('!HHIH', resp[pos:pos + 10])
    pos += 10
    if rtype == 28 and rdlen == 16 and pos + 16 <= len(resp):
        print(socket.inet_ntop(socket.AF_INET6, resp[pos:pos + 16]))
        break
    pos += rdlen
PY
}

apply_dns64() {
    local ns1="$1" ns2="${2:-}"
    # 备份原始 resolv.conf（只备一次）
    if [ -f /etc/resolv.conf ] && [ ! -f /etc/resolv.conf.soco.bak ]; then
        cp -aL /etc/resolv.conf /etc/resolv.conf.soco.bak 2>/dev/null || true
    fi
    # 情况 1：systemd-resolved 接管 /etc/resolv.conf
    local real_rc=""
    real_rc="$(readlink -f /etc/resolv.conf 2>/dev/null || true)"
    if command -v systemctl >/dev/null 2>&1 \
       && systemctl is-active --quiet systemd-resolved 2>/dev/null \
       && [[ "$real_rc" == /run/systemd/resolve/* ]]; then
        mkdir -p /etc/systemd/resolved.conf.d
        {
            printf '[Resolve]\n'
            if [ -n "$ns2" ]; then
                printf 'DNS=%s %s\n' "$ns1" "$ns2"
            else
                printf 'DNS=%s\n' "$ns1"
            fi
        } > /etc/systemd/resolved.conf.d/99-soco-nat64.conf
        systemctl restart systemd-resolved >/dev/null 2>&1 || true
        sleep 1
        return 0
    fi
    # 情况 2：普通 /etc/resolv.conf，将 DNS64 置顶并保留原有 nameserver
    local tmp_rc
    tmp_rc="$(mktemp /var/tmp/so-resolv.XXXXXX 2>/dev/null || mktemp)"
    TMP_PATHS+=("$tmp_rc")
    {
        printf 'nameserver %s # soco-nat64\n' "$ns1"
        [ -n "$ns2" ] && printf 'nameserver %s # soco-nat64\n' "$ns2"
        if [ -r /etc/resolv.conf ]; then
            grep -v '# soco-nat64' /etc/resolv.conf 2>/dev/null || true
        fi
    } > "$tmp_rc"
    chmod 644 "$tmp_rc" 2>/dev/null || true
    if ! mv -f "$tmp_rc" /etc/resolv.conf 2>/dev/null; then
        # 容器挂卷的 /etc/resolv.conf 不能 mv 替换，退回直接覆写
        cat "$tmp_rc" > /etc/resolv.conf 2>/dev/null || return 1
        chmod 644 /etc/resolv.conf 2>/dev/null || true
    fi
    command -v resolvectl >/dev/null 2>&1 && resolvectl flush-caches >/dev/null 2>&1 || true
    return 0
}

ensure_github_v6() {
    [ "${SO_SKIP_IPV6_FIX:-0}" = "1" ] && return 0
    # 已经显式指定加速前缀时直接规范化末尾斜杠
    if [ -n "$GH_PROXY" ]; then
        GH_PROXY="${GH_PROXY%/}/"
        say "== 使用指定 GitHub 代理：${GH_PROXY}"
        return 0
    fi
    # 先测直连 GitHub：已有可用 IPv4 或厂商自带 NAT64 时直接通过，不改动 DNS
    if curl -fsSI --connect-timeout 4 --max-time 8 https://github.com >/dev/null 2>&1; then
        return 0
    fi
    local has_v4=0 has_v6=0
    if curl -4fsSI --connect-timeout 3 --max-time 5 https://www.cloudflare.com/cdn-cgi/trace >/dev/null 2>&1; then
        has_v4=1
    fi
    if curl -6fsSI --connect-timeout 3 --max-time 5 https://www.cloudflare.com/cdn-cgi/trace >/dev/null 2>&1; then
        has_v6=1
    elif command -v ip >/dev/null 2>&1 && [ -n "$(ip -6 route show default 2>/dev/null || true)" ]; then
        has_v6=1
    fi

    if [ "$has_v4" = "0" ] && [ "$has_v6" = "1" ]; then
        say "== 检测到纯 IPv6 服务器（无可用 IPv4）且直连 GitHub 不可达，自动配置 NAT64/DNS64…"
        local pair ns1 ns2 aaaa
        # 公共 NAT64/DNS64 候选（TREX / Mythic Beasts / nat64.net / Level66）
        for pair in \
            "2001:67c:2b0::4|2001:67c:2b0::6" \
            "2a00:1098:2b::1|2a00:1098:2c::1" \
            "2a01:4f8:c2c:123f::1|2a01:4f9:c010:3f02::1" \
            "2602:fc59:b0:64::64|"; do
            ns1="${pair%%|*}"
            ns2="${pair#*|}"
            aaaa="$(dns64_query_github "$ns1")"
            [ -n "$aaaa" ] || continue
            if curl -6fsSI --connect-timeout 4 --max-time 7 \
                    --resolve "github.com:443:[${aaaa}]" https://github.com >/dev/null 2>&1; then
                say "   探测到可用 NAT64/DNS64：${ns1}（github.com → ${aaaa}）"
                if apply_dns64 "$ns1" "$ns2" \
                   && curl -fsSI --connect-timeout 5 --max-time 10 https://github.com >/dev/null 2>&1; then
                    say "   NAT64/DNS64 已写入并生效，GitHub 可直接通过 IPv6 访问"
                    return 0
                fi
            fi
        done
        say "   ! 公共 NAT64/DNS64 均不可达，尝试回退到支持 IPv6 的 GitHub 镜像…"
    else
        say "== 直连 GitHub 失败，尝试自动探测 GitHub 镜像…"
    fi

    # 兜底：探测支持 IPv6/双栈的 GitHub 镜像前缀（用 GET 64 字节而非 HEAD，兼容禁用 HEAD 的镜像）
    local p
    for p in "${GH_MIRRORS[@]}"; do
        if curl -fsSL --connect-timeout 4 --max-time 8 -r 0-63 \
                "${p}https://raw.githubusercontent.com/${REPO}/${BRANCH}/README.md" -o /dev/null 2>/dev/null; then
            GH_PROXY="$p"
            say "   已自动切换 GitHub 镜像：${GH_PROXY}"
            return 0
        fi
    done
    say "   ! 未找到可用 NAT64 或镜像，将尝试直接拉取（也可手动设 SO_GH_PROXY=https://镜像/）"
}

gh_url() {
    local u="$1"
    if [ -n "$GH_PROXY" ]; then
        printf '%s%s' "$GH_PROXY" "$u"
    else
        printf '%s' "$u"
    fi
}

# 弱网/纯 v6 统一拉取：含连接超时、低速熔断、有限重试；直连/当前镜像失败时自动轮询其它镜像回退
# 用法：curl_fetch_gh <直连URL> <输出文件> [max_time=180] [progress=0|1] [镜像改写URL]
curl_fetch_gh() {
    local raw_url="$1" dst="$2" max_t="${3:-180}" prog="${4:-0}" mirror_raw="${5:-$1}"
    local cflags=(-fL --connect-timeout 15 --max-time "$max_t" --speed-limit 1024 --speed-time 30 --retry 2 --retry-delay 2 --retry-connrefused)
    if [ "$prog" = "1" ]; then
        cflags+=(--progress-bar)
    else
        cflags+=(-sS)
    fi

    # 1) 优先按当前模式尝试（已有 GH_PROXY 走镜像，否则直连）
    local first_url="$raw_url"
    if [ -n "$GH_PROXY" ]; then
        first_url="${GH_PROXY}${mirror_raw}"
    fi
    rm -f "$dst"
    if curl "${cflags[@]}" "$first_url" -o "$dst" && [ -s "$dst" ]; then
        return 0
    fi
    rm -f "$dst"

    # 2) 若用户显式指定了 SO_GH_PROXY，先尝试直连兜底，再轮询内置镜像
    if [ -n "$GH_PROXY" ]; then
        say "   ! 镜像拉取失败，尝试直连：${raw_url}"
        if curl "${cflags[@]}" "$raw_url" -o "$dst" && [ -s "$dst" ]; then
            return 0
        fi
        rm -f "$dst"
    fi

    # 3) 自动轮询公共镜像，命中后切换 GH_PROXY 供后续步骤复用
    local p
    for p in "${GH_MIRRORS[@]}"; do
        [ "$p" = "$GH_PROXY" ] && continue
        say "   ! 直连/上一节点超时或失败，尝试镜像回退：${p}"
        rm -f "$dst"
        if curl "${cflags[@]}" "${p}${mirror_raw}" -o "$dst" && [ -s "$dst" ]; then
            GH_PROXY="$p"
            return 0
        fi
    done
    rm -f "$dst"
    return 1
}

# 原子替换可执行文件：避免覆盖正在运行的 soco / sing-box-probe 时触发 ETXTBSY (Text file busy)
atomic_install_file() {
    local mode="$1" src="$2" dst="$3"
    local dir base tmp_dst
    dir="$(dirname "$dst")"
    base="$(basename "$dst")"
    mkdir -p "$dir"
    tmp_dst="${dir}/.${base}.new.$$"
    cp -f "$src" "$tmp_dst" || { rm -f "$tmp_dst"; return 1; }
    chmod "$mode" "$tmp_dst" || { rm -f "$tmp_dst"; return 1; }
    mv -f "$tmp_dst" "$dst" || { rm -f "$tmp_dst"; return 1; }
}

# ── 0.2 自动补齐运行期系统依赖（nftables / iproute2 / openssl / ca-certificates / libsoco 依赖库）
ensure_sys_deps() {
    [ "${SO_SKIP_DEPS:-0}" = "1" ] && return 0
    local pkgs=()
    command -v nft     >/dev/null 2>&1 || pkgs+=(nftables)
    command -v ss      >/dev/null 2>&1 || pkgs+=(iproute2)
    command -v openssl >/dev/null 2>&1 || pkgs+=(openssl)
    if [ ! -f /etc/ssl/certs/ca-certificates.crt ] && [ ! -f /etc/pki/tls/certs/ca-bundle.crt ]; then
        pkgs+=(ca-certificates)
    fi
    # libsoco.so 动态依赖 libjson-c.so.5 与 libcurl.so.4（缺任意一个 LD_PRELOAD 静默失效，用户数卡 88）
    local ldcache=""
    ldcache="$(ldconfig -p 2>/dev/null || true)"
    local need_libcurl=0
    if [ -n "$ldcache" ]; then
        case "$ldcache" in
            *libjson-c.so.5*) ;;
            *)
                if command -v apt-get >/dev/null 2>&1; then
                    pkgs+=(libjson-c5)
                else
                    pkgs+=(json-c)
                fi
                ;;
        esac
        case "$ldcache" in
            *libcurl.so.4*) ;;
            *) need_libcurl=1 ;;
        esac
    fi
    if [ "${#pkgs[@]}" -gt 0 ]; then
        say "== 自动补齐系统依赖：${pkgs[*]}"
        if ! pkg_install "${pkgs[@]}"; then
            say "   ! 自动安装部分依赖失败（${pkgs[*]}），可稍后手动安装；继续尝试部署"
        fi
    fi
    if [ "$need_libcurl" = "1" ]; then
        say "== 自动补齐 libcurl 运行库…"
        if command -v apt-get >/dev/null 2>&1; then
            pkg_install libcurl4t64 || pkg_install libcurl4 || say "   ! libcurl4 自动安装失败"
        else
            pkg_install libcurl || say "   ! libcurl 自动安装失败"
        fi
    fi
}

ensure_bootstrap_tools
ensure_github_v6
ensure_sys_deps

# 镜像走 github.com/archive（大多数 ghproxy 不代理 codeload.github.com）
TARBALL_DIRECT="https://codeload.github.com/${REPO}/tar.gz/refs/heads/${BRANCH}"
TARBALL_MIRROR="https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz"

# ── 1. 拉项目 ────────────────────────────────────────────────────────────
say "== 拉取/更新 ${REPO}@${BRANCH} → ${DEST}"
if [ "${SO_SKIP_PULL:-0}" = "1" ] && [ -x "${DEST}/console/so-console" ]; then
    say "   跳过拉取（SO_SKIP_PULL=1），沿用现有 ${DEST}"
elif [ "${SO_SKIP_PULL:-0}" = "1" ]; then
    die "SO_SKIP_PULL=1，但 ${DEST}/console/so-console 不存在"
else
    # 默认「拉最新并覆盖程序文件」：/etc 下的配置与面板参数不受影响（配置在 /etc/soga/soga.conf）。
    # 项目包放 /var/tmp：/tmp 常是 tmpfs，解包 + 后续写盘挤在一起容易炸。
    tmp="$(mktemp -d /var/tmp/so-src.XXXXXX 2>/dev/null || mktemp -d)"
    TMP_PATHS+=("$tmp")
    # install.sh 自身只在**可能被自己覆盖**时排除（`bash /root/so/install.sh`）；
    # `bash <(curl …)` 跑的是 /dev/fd/63，可以正常覆盖更新。
    cur=""
    case "$0" in
        */*) cur="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")" ;;
        *)   [ -f "$0" ] && cur="$(pwd)/$0" ;;
    esac
    tar_excl=""
    if [ -n "$cur" ] && [ -f "${DEST}/install.sh" ] \
       && [ "$(readlink -f "$cur" 2>/dev/null)" = "$(readlink -f "${DEST}/install.sh" 2>/dev/null)" ]; then
        tar_excl="--exclude=./install.sh"
        say "   （正在执行 ${DEST}/install.sh：跳过覆盖它自己）"
    fi
    if curl_fetch_gh "$TARBALL_DIRECT" "${tmp}/so.tgz" 180 0 "$TARBALL_MIRROR"; then
        say "   下载完成，覆盖更新程序文件（/etc 下的配置不动；要保留本地改动可设 SO_SKIP_PULL=1）"
        tar xzf "${tmp}/so.tgz" -C "$tmp" || { rm -rf "$tmp"; die "项目包解包失败：${tmp}/so.tgz"; }
        src="$(find "$tmp" -mindepth 1 -maxdepth 1 -type d -print -quit)"
        [ -n "$src" ] || { rm -rf "$tmp"; die "解包后找不到项目目录"; }
        mkdir -p "$DEST"
        ( cd "$src" && tar cf - ${tar_excl:-} . ) | ( cd "$DEST" && tar xf - ) \
            || { rm -rf "$tmp"; die "复制项目到 ${DEST} 失败"; }
    elif command -v git >/dev/null 2>&1; then
        say "   tarball 失败，改用 git clone（含低速熔断与超时保护）"
        clone_root="$(mktemp -d /var/tmp/so-clone.XXXXXX 2>/dev/null || mktemp -d)"
        TMP_PATHS+=("$clone_root")
        clone_url="$(gh_url "https://github.com/${REPO}.git")"
        git_cmd=(git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=30 clone --depth 1 -b "$BRANCH" "$clone_url" "${clone_root}/so")
        if command -v timeout >/dev/null 2>&1; then
            git_cmd=(timeout 180 "${git_cmd[@]}")
        fi
        if "${git_cmd[@]}"; then
            mkdir -p "$DEST"
            ( cd "${clone_root}/so" && tar cf - --exclude='./.git' ${tar_excl:-} . ) \
                | ( cd "$DEST" && tar xf - ) || { rm -rf "$clone_root"; die "复制项目到 ${DEST} 失败"; }
            rm -rf "$clone_root"
        else
            rm -rf "$clone_root"
            die "git clone 失败或超时：${clone_url}（${BRANCH}）"
        fi
    else
        die "下载失败，且没有 git 可用"
    fi
    rm -rf "$tmp"
fi

chmod +x "${DEST}/console/so-console" 2>/dev/null || true
[ -x "${DEST}/console/so-console" ] || die "项目里没有 console/so-console"
# 统一全局命令入口：/usr/local/bin/soco 与 /usr/bin/soco 均指向主控制台；同时保留 /usr/local/bin/so-console 兼容别名
mkdir -p /usr/local/bin 2>/dev/null || true
if ln -sf "${DEST}/console/so-console" /usr/local/bin/soco 2>/dev/null; then
    [ -d /usr/bin ] && ln -sf "${DEST}/console/so-console" /usr/bin/soco 2>/dev/null || true
    ln -sf "${DEST}/console/so-console" /usr/local/bin/so-console 2>/dev/null || true
    say "== 项目就绪：${DEST}（全局命令：soco，示例：soco / soco help / soco status）"
else
    say "== 项目就绪：${DEST}（! 无法写入 /usr/local/bin/soco，请检查权限）"
fi
# 某些精简系统非登录 shell 的 PATH 只有 /usr/bin，确保 soco 与 so-console 均可用
if [ -d /usr/bin ]; then
    [ -e /usr/bin/soco ] || ln -sf "${DEST}/console/so-console" /usr/bin/soco 2>/dev/null || true
    if ! command -v so-console >/dev/null 2>&1; then
        ln -sf "${DEST}/console/so-console" /usr/bin/so-console 2>/dev/null || true
    fi
fi

# ── 2. 拉二进制（release 附件，按架构）──────────────────────────────────
case "$(uname -m)" in
    x86_64|amd64)  ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) die "不支持的架构：$(uname -m)（只提供 amd64 / arm64）" ;;
esac

need_bin=0
[ "${SO_FORCE_BIN:-0}" = "1" ] && need_bin=1
# 清理上次异常中断（SIGKILL）可能遗留的原子替换临时文件
rm -f "${BIN_DIR}"/.*.new.* 2>/dev/null || true
if [ ! -s "${BIN_DIR}/soco" ] || [ ! -x "${BIN_DIR}/soco" ] || ! "${BIN_DIR}/soco" -v >/dev/null 2>&1; then
    need_bin=1
fi
[ -s "${BIN_DIR}/libsoco.so" ] || need_bin=1

if [ "${SO_SKIP_BIN:-0}" = "1" ]; then
    say "== 跳过二进制下载（SO_SKIP_BIN=1），请自行放到 ${BIN_DIR}/"
elif [ "$need_bin" = "1" ]; then
    say "== 下载二进制（${ARCH}, ${VER}）→ ${BIN_DIR}"
    mkdir -p "$BIN_DIR"
    need_mb=350
    avail_mb=$(df -Pm "$(dirname "$BIN_DIR")" 2>/dev/null | awk 'NR==2{print $4}')
    if [[ "${avail_mb:-}" =~ ^[0-9]+$ ]] && [ "$avail_mb" -lt "$need_mb" ]; then
        die "磁盘空间不足：$(dirname "$BIN_DIR") 只剩 ${avail_mb} MB，装这套二进制至少要 ${need_mb} MB
   先清理：du -sh /tmp/* /root/* | sort -h | tail"
    fi
    tmpb="$(mktemp -d /var/tmp/so-bin.XXXXXX 2>/dev/null || mktemp -d)"
    TMP_PATHS+=("$tmpb")
    tball="${tmpb}/soco-bin-${ARCH}.tar.gz"
    raw_bin_url="https://github.com/${REPO}/releases/download/${VER}/soco-bin-${ARCH}.tar.gz"
    if ! curl_fetch_gh "$raw_bin_url" "$tball" 420 1; then
        rm -rf "$tmpb"
        die "二进制下载失败（直连与镜像回退均失败）：$raw_bin_url
   可手动下载后放到 ${BIN_DIR}/（soco + libsoco.so），或用 SO_SKIP_BIN=1 跳过"
    fi
    raw_sums_url="https://github.com/${REPO}/releases/download/${VER}/SHA256SUMS"
    if curl_fetch_gh "$raw_sums_url" "${tmpb}/SHA256SUMS.raw" 45 0 2>/dev/null \
       && [ -s "${tmpb}/SHA256SUMS.raw" ]; then
        tr -d '\r' < "${tmpb}/SHA256SUMS.raw" > "${tmpb}/SHA256SUMS" 2>/dev/null || true
        line="$(grep -E "soco-bin-${ARCH}\.tar\.gz$" "${tmpb}/SHA256SUMS" 2>/dev/null || true)"
        if [ -z "$line" ]; then
            say "   （SHA256SUMS 里没有 ${ARCH} 条目，跳过校验）"
        elif printf '%s\n' "$line" | ( cd "$tmpb" && sha256sum -c - >/dev/null 2>&1 ); then
            say "   sha256 校验通过（SHA256SUMS）"
        else
            rm -rf "$tmpb"
            die "sha256 校验失败：$raw_bin_url（下载损坏或版本对不上；重试或用 SO_FORCE_BIN=1）"
        fi
    else
        say "   （release 里没有 SHA256SUMS，跳过校验）"
    fi
    tar xzf "$tball" -C "$tmpb" || {
        rm -rf "$tmpb"
        die "解包失败（多数是磁盘空间不足，看上面 tar 的报错）：$tball"
    }
    for f in soco libsoco.so; do
        [ -f "${tmpb}/${f}" ] || { rm -rf "$tmpb"; die "包里缺 ${f}"; }
    done
    atomic_install_file 755 "${tmpb}/soco"        "${BIN_DIR}/soco"
    atomic_install_file 600 "${tmpb}/libsoco.so"  "${BIN_DIR}/libsoco.so"
    rm -rf "$tmpb"
    say "   soco:        $(sha256sum "${BIN_DIR}/soco" | cut -c1-16)…"
    say "   libsoco.so:  $(sha256sum "${BIN_DIR}/libsoco.so" | cut -c1-16)…"
else
    say "== 二进制已存在（${BIN_DIR}），跳过下载（SO_FORCE_BIN=1 可强制覆盖）"
fi

# ── 2b. 自动安装探测客户端 sing-box-probe（probe / watchdog / install [7/7] 用）──
need_sb=0
[ "${SO_FORCE_PROBE_BIN:-0}" = "1" ] && need_sb=1
if [ ! -x "${BIN_DIR}/sing-box-probe" ] || ! "${BIN_DIR}/sing-box-probe" version >/dev/null 2>&1; then
    need_sb=1
else
    # anytls 需要 sing-box >= 1.12.0；若机器上是更老版本则自动升级
    sb_cur="$("${BIN_DIR}/sing-box-probe" version 2>/dev/null | awk 'NR==1' || true)"
    if ! python3 - "$sb_cur" <<'PY' 2>/dev/null; then
import re, sys
m = re.search(r'(\d+)\.(\d+)', sys.argv[1] if len(sys.argv) > 1 else '')
sys.exit(0 if (m and (int(m.group(1)), int(m.group(2))) >= (1, 12)) else 1)
PY
        need_sb=1
    fi
fi
if [ "${SO_SKIP_BIN:-0}" = "1" ] || [ "${SO_SKIP_PROBE_BIN:-0}" = "1" ]; then
    say "== 跳过 sing-box-probe 下载（SO_SKIP_PROBE_BIN=1）"
elif [ "$need_sb" = "1" ]; then
    say "== 安装探测客户端 sing-box-probe（${ARCH}, ${SB_VER}）→ ${BIN_DIR}/sing-box-probe"
    mkdir -p "$BIN_DIR"
    tmpsb="$(mktemp -d /var/tmp/so-sb.XXXXXX 2>/dev/null || mktemp -d)"
    TMP_PATHS+=("$tmpsb")
    sb_ver_num="${SB_VER#v}"
    raw_sb_url="https://github.com/SagerNet/sing-box/releases/download/${SB_VER}/sing-box-${sb_ver_num}-linux-${ARCH}.tar.gz"
    if curl_fetch_gh "$raw_sb_url" "${tmpsb}/sb.tgz" 240 1 \
       && tar xzf "${tmpsb}/sb.tgz" -C "$tmpsb" 2>/dev/null; then
        sb_bin="$(find "$tmpsb" -maxdepth 2 -type f -name 'sing-box' -print -quit)"
        if [ -n "$sb_bin" ] && chmod 755 "$sb_bin" && "$sb_bin" version >/dev/null 2>&1 \
           && atomic_install_file 755 "$sb_bin" "${BIN_DIR}/sing-box-probe"; then
            say "   sing-box-probe: $("${BIN_DIR}/sing-box-probe" version 2>/dev/null | awk 'NR==1' || true)"
        else
            say "   ! sing-box-probe 解包/校验失败（不影响主服务运行，可稍后重试或手动放入 ${BIN_DIR}/sing-box-probe）"
        fi
    else
        say "   ! sing-box-probe 下载失败（${raw_sb_url}），不影响主服务运行，可稍后用 soco install 补装"
    fi
    rm -rf "$tmpsb"
else
    say "== sing-box-probe 已就绪（$("${BIN_DIR}/sing-box-probe" version 2>/dev/null | awk 'NR==1' || true)）"
fi

# ── 3. 同步运行期脚本（探针 / watchdog / 路由守卫 / licence sink）───────────
if [ -d "${BIN_DIR}" ]; then
    synced=0
    watchdog_synced=0
    sink_synced=0
    for pair in \
        "${DEST}/_ops/probe_many.py|${BIN_DIR}/probe_many.py" \
        "${DEST}/packaging/soco-watchdog.py|${BIN_DIR}/soco-watchdog.py" \
        "${DEST}/packaging/routes-guard.py|${BIN_DIR}/routes-guard.py" \
        "${DEST}/amd64/src/licence-sink.py|${BIN_DIR}/licence/sink.py" \
        "${DEST}/packaging/soco-multi.sh|/usr/bin/soco-multi" \
        "${DEST}/packaging/soga-compat.sh|/usr/bin/soga"; do
        src="${pair%%|*}"; dst="${pair##*|}"
        [ -f "$src" ] || continue
        mkdir -p "$(dirname "$dst")" 2>/dev/null || true
        if [ -f "$dst" ] && cmp -s "$src" "$dst"; then continue; fi
        if [ -f "$dst" ]; then
            cp -a "$dst" "$dst.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
        fi
        if atomic_install_file 755 "$src" "$dst"; then
            say "   同步 $(basename "$dst")"
            synced=$((synced+1))
            [ "$(basename "$dst")" = "soco-watchdog.py" ] && watchdog_synced=1
            [ "$(basename "$dst")" = "sink.py" ] && sink_synced=1
        else
            say "   !! 同步失败（权限/只读？）：$dst"
        fi
    done
    if [ "$synced" = "0" ]; then
        say "== 运行期脚本已是最新"
    fi
    if [ "$sink_synced" = "1" ] && command -v systemctl >/dev/null 2>&1 \
       && systemctl is-active --quiet soco-licence-sink 2>/dev/null; then
        systemctl restart soco-licence-sink >/dev/null 2>&1 || true
        say "   已自动重启 soco-licence-sink 使新版生效"
    fi
    if [ "$watchdog_synced" = "1" ] && command -v systemctl >/dev/null 2>&1 \
       && systemctl is-active --quiet soco-watchdog 2>/dev/null; then
        systemctl restart soco-watchdog >/dev/null 2>&1 || true
        say "   已自动重启 soco-watchdog 使新版生效"
    fi
fi

# 显式传递路径与镜像契约给 so-console，消除自定义 SO_DEST / SO_BIN_DIR 时的路径漂移
export SO_DEST="$DEST"
export SO_BIN_DIR="$BIN_DIR"
[ -n "$GH_PROXY" ] && export SO_GH_PROXY="$GH_PROXY"

# 释放引导阶段的锁，交由 so-console 在部署/卸载等写操作时自行加锁
if [ "$LOCK_FD_OPEN" = "1" ]; then
    flock -u 9 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
fi

say "== 进入 soco 控制台（后续随时可运行 soco / soco help / soco status；菜单 0/q 退出）"
# 清掉下载/同步期间误按进终端缓冲的字符，防止进入菜单后首条输入拼串（如 1 + 1 误触发 11 routes）
if [ "$#" -eq 0 ] && [ -t 0 ]; then
    python3 -c 'import sys,termios; termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)' 2>/dev/null || true
elif [ ! -t 0 ] && [ -r /dev/tty ]; then
    # 兼容 `curl -fsSL .../install.sh | bash` 与 `... | bash -s -- install`（stdin 是管道）：
    # 显式把控制终端绑回 /dev/tty，使无参菜单与带参向导均可正常交互
    python3 -c 'import termios; f=open("/dev/tty","rb"); termios.tcflush(f.fileno(), termios.TCIFLUSH); f.close()' 2>/dev/null || true
    exec "${DEST}/console/so-console" "$@" </dev/tty
fi
exec "${DEST}/console/so-console" "$@"
