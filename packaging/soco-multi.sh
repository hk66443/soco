#!/bin/bash
# soco 多实例管理脚本（对齐 soga-cmd 的命令集，配置目录沿用 soga 的 /etc/soga）
#
# 布局：
#   /usr/local/soco/soco                 主程序（soga 2.18.1 后端 + soco 适配层）
#   /usr/local/soco/libsoco.so           LD_PRELOAD 适配层
#   /etc/soga/soga.conf                  主实例配置（soco.service / 无 -c 时的默认路径）
#   /etc/soga/<name>.conf                其它实例配置（soco@<name>.service -c 指向它）
#   /etc/soga/instances/<name>/          实例私有运行目录（log_file_dir / ip_user_cache_save_dir / access_log_dir）
#   /etc/soga/routes.toml                流媒体路由（所有实例共享，nfu / soga 工具直接改这里）
#   /etc/systemd/system/soco@.service    实例模板
#
# 实例隔离：每个实例独立 log_file_dir、ip_user_cache_save_dir、access_log_dir，
# 避免同机多实例共用 /etc/soga 下的日志与 IP-用户缓存文件互相覆盖。
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; PLAIN='\033[0m'
BIN_DIR="${SO_BIN_DIR:-/usr/local/soco}"
SOCo_BIN="${SOCO_BIN:-$BIN_DIR/soco}"
SOCo_LIB="${SOCO_LIB:-$BIN_DIR/libsoco.so}"
CONF_DIR="${SOCO_CONF_DIR:-/etc/soga}"
INST_DIR="$CONF_DIR/instances"
UNIT_DIR="/etc/systemd/system"
MAIN_CONF="$CONF_DIR/soga.conf"
TEMPLATE_UNIT="$UNIT_DIR/soco@.service"
UPDATE_TMP=""
LOCK_FILE="/var/lock/soco-ops.lock"
[ -d /var/lock ] || LOCK_FILE="/tmp/.so-console.deploy.lock"

cleanup_update_tmp() { [[ -n "${UPDATE_TMP:-}" ]] && rm -rf "$UPDATE_TMP"; }
trap cleanup_update_tmp EXIT

acquire_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        err "另一个 soco 操作正在执行（$LOCK_FILE），请稍后再试"
        exit 2
    fi
}

msg()  { echo -e "$*"; }
ok()   { echo -e "${GREEN}$*${PLAIN}"; }
warn() { echo -e "${YELLOW}$*${PLAIN}"; }
err()  { echo -e "${RED}$*${PLAIN}" >&2; }

need_root() { [[ $EUID -eq 0 ]] || { err "必须用 root 运行"; exit 1; }; }

names() { ls -1 "$CONF_DIR" 2>/dev/null | sed -n 's/^\(.*\)\.conf$/\1/p' | grep -Ev '^(soga|soco)$' ; }

conf_of() { echo "$CONF_DIR/$1.conf"; }

ensure_layout() {
    mkdir -p "$CONF_DIR" "$INST_DIR"
    [[ -f "$MAIN_CONF" ]] || { err "缺少主配置 $MAIN_CONF（先装好 soga/soco 配置）"; exit 1; }
    [[ -x "$SOCo_BIN" ]] || { err "缺少主程序 $SOCo_BIN"; exit 1; }
    if [[ ! -f "$TEMPLATE_UNIT" ]]; then
        err "缺少实例模板 $TEMPLATE_UNIT（先跑 install-soco.sh）"; exit 1
    fi
}

set_kv() { # set_kv <file> <key> <value>（原子写回，保留 0600，安全处理 & / | / \）
    local f="$1" k="$2" v="$3"
    # 清洗 key/value 首尾空白，防止写入非法配置行
    k=$(printf '%s' "$k" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    v=$(printf '%s' "$v" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { warn "忽略非法键名: $k"; return 1; }
    local esc tmpf
    esc=$(printf '%s\n' "$v" | sed -e 's/[\\&|]/\\&/g')
    tmpf=$(mktemp "$(dirname "$f")/.soco-kv.XXXXXX") || return 1
    if grep -Eq "^[[:space:]]*${k}[[:space:]]*=" "$f"; then
        sed -E "s|^[[:space:]]*${k}[[:space:]]*=.*|${k}=${esc}|" "$f" > "$tmpf"
    else
        cat "$f" > "$tmpf"
        printf '%s=%s\n' "$k" "$v" >> "$tmpf"
    fi
    chmod --reference="$f" "$tmpf" 2>/dev/null || chmod 600 "$tmpf"
    mv -f "$tmpf" "$f"
}

get_kv() { # get_kv <file> <key>
    sed -n -E "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" | tail -n1
}

isolate_conf() { # isolate_conf <name> <file>
    local name="$1" f="$2" d="$INST_DIR/$1"
    mkdir -p "$d/access_log"
    set_kv "$f" log_file_dir "$d/"
    set_kv "$f" ip_user_cache_save_dir "$d/"
    set_kv "$f" access_log_dir "$d/access_log"
}

cmd_list() {
    ensure_layout
    printf '%-16s %-12s %-10s %s\n' NAME STATUS RESTARTS LOGDIR
    for n in $(names); do
        local st nu
        st=$(systemctl is-active "soco@$n" 2>/dev/null || true)
        nu=$(systemctl show "soco@$n" -p NRestarts --value 2>/dev/null || echo '?')
        printf '%-16s %-12s %-10s %s\n' "$n" "${st:-unknown}" "$nu" "$(get_kv "$(conf_of "$n")" log_file_dir)"
    done
    local st
    st=$(systemctl is-active soco 2>/dev/null || true)
    [[ -n "$st" ]] && printf '%-16s %-12s %-10s %s\n' '(main)' "$st" "$(systemctl show soco -p NRestarts --value 2>/dev/null)" "$(get_kv "$MAIN_CONF" log_file_dir || echo /etc/soga/)"
}

cmd_status() {
    local name="${1:-}"
    if [[ -z "$name" ]]; then
        systemctl status soco --no-pager
    else
        systemctl status "soco@$name" --no-pager
    fi
}

cmd_new() {
    acquire_lock
    ensure_layout
    local name="${1:-}"; shift || true
    [[ -n "$name" ]] || { err "用法: soco new <name> [k=v ...]"; exit 1; }
    [[ "$name" =~ ^[a-z0-9_]{2,16}$ ]] || { err "实例名只能用小写字母/数字/_，长度 2-16 位：$name"; exit 2; }
    [[ "$name" != "soga" && "$name" != "soco" && "$name" != "so" && "$name" != "main" ]] || { err "实例名不能是保留名 soga / soco / so / main"; exit 2; }
    local f; f=$(conf_of "$name")
    if [[ -f "$f" ]]; then err "实例 $name 已存在：$f"; exit 1; fi
    cp -a "$MAIN_CONF" "$f"
    isolate_conf "$name" "$f"
    for kv in "$@"; do
        case "$kv" in *=*) set_kv "$f" "${kv%%=*}" "${kv#*=}" ;; *) warn "忽略无效参数: $kv" ;; esac
    done
    chmod 600 "$f"
    systemctl daemon-reload
    systemctl start soco-licence-sink soco-sink-redirect >/dev/null 2>&1 || true
    systemctl enable --now "soco@$name" >/dev/null 2>&1
    sleep 2
    local st; st=$(systemctl is-active "soco@$name" 2>/dev/null || true)
    if [[ "$st" == "active" ]]; then
        ok "实例 $name 已创建并启动：$f"
        ok "  私有目录: $INST_DIR/$name/"
        ok "  日志:     $INST_DIR/$name/"
    else
        warn "实例 $name 已创建但未进入 active（$st），看：soco log $name"
    fi
    warn "面板下发的服务端口必须与已有实例/进程不冲突（ss -lntup 自查）"
}

cmd_remove() {
    acquire_lock
    ensure_layout
    [[ $# -gt 0 ]] || { err "用法: soco remove <name> [name...]"; exit 1; }
    for name in "$@"; do
        if [[ "$name" == "soga" || "$name" == "soco" || "$name" == "so" || "$name" == "main" ]]; then
            err "不能用 remove 删除保留名/主配置: $name"; exit 2
        fi
        local f; f=$(conf_of "$name")
        [[ -f "$f" ]] || { warn "实例不存在: $name"; continue; }
        systemctl disable --now "soco@$name" >/dev/null 2>&1
        rm -f "$f"
        rm -rf "$BIN_DIR/cert/$name" 2>/dev/null || true
        warn "配置已删：$f（私有目录 $INST_DIR/$name 保留，手动确认后再删）"
    done
    systemctl daemon-reload
}

cmd_rename() {
    acquire_lock
    ensure_layout
    local old="${1:-}" new="${2:-}"
    [[ -n "$old" && -n "$new" ]] || { err "用法: soco rename <old> <new>"; exit 1; }
    [[ "$old" != "soga" && "$old" != "soco" && "$old" != "so" && "$old" != "main" && "$new" != "soga" && "$new" != "soco" && "$new" != "so" && "$new" != "main" ]] || { err "实例名不能是保留名 soga / soco / so / main"; exit 2; }
    [[ "$new" =~ ^[a-z0-9_]{2,16}$ ]] || { err "新实例名只能用小写字母/数字/_，长度 2-16 位：$new"; exit 2; }
    [[ -f "$(conf_of "$old")" ]] || { err "实例不存在: $old"; exit 1; }
    [[ -f "$(conf_of "$new")" ]] && { err "目标实例已存在: $new"; exit 1; }
    local was_active=0 was_enabled=0 ts_tag
    systemctl is-active --quiet "soco@$old" 2>/dev/null && was_active=1
    systemctl is-enabled --quiet "soco@$old" 2>/dev/null && was_enabled=1
    ts_tag="$(date +%Y%m%d%H%M%S)"
    systemctl disable --now "soco@$old" >/dev/null 2>&1 || true
    mv "$(conf_of "$old")" "$(conf_of "$new")"
    if [[ -d "$INST_DIR/$old" ]]; then
        [[ -e "$INST_DIR/$new" ]] && mv "$INST_DIR/$new" "$INST_DIR/$new.stale.$ts_tag"
        mv "$INST_DIR/$old" "$INST_DIR/$new"
    fi
    if [[ -d "$BIN_DIR/cert/$old" ]]; then
        [[ -e "$BIN_DIR/cert/$new" ]] && mv "$BIN_DIR/cert/$new" "$BIN_DIR/cert/$new.stale.$ts_tag"
        mv "$BIN_DIR/cert/$old" "$BIN_DIR/cert/$new"
    fi
    local new_conf; new_conf="$(conf_of "$new")"
    set_kv "$new_conf" log_file_dir "$INST_DIR/$new/"
    set_kv "$new_conf" ip_user_cache_save_dir "$INST_DIR/$new/"
    set_kv "$new_conf" access_log_dir "$INST_DIR/$new/access_log"
    # 同步改写实例私有证书路径（如 /usr/local/soco/cert/<old>/ -> /usr/local/soco/cert/<new>/）
    for ck in cert_file key_file; do
        local cv; cv="$(awk -F= -v k="$ck" '$1==k {sub(/^[^=]*=/,""); print; exit}' "$new_conf")"
        if [[ -n "$cv" && "$cv" == *"$BIN_DIR/cert/$old"* ]]; then
            set_kv "$new_conf" "$ck" "${cv//$BIN_DIR\/cert\/$old/$BIN_DIR\/cert\/$new}"
        fi
    done
    systemctl daemon-reload
    if [[ "$was_active" -eq 1 ]]; then
        systemctl start soco-licence-sink soco-sink-redirect >/dev/null 2>&1 || true
        if [[ "$was_enabled" -eq 1 ]]; then
            systemctl enable --now "soco@$new" >/dev/null 2>&1 || true
        else
            systemctl start "soco@$new" >/dev/null 2>&1 || true
        fi
    elif [[ "$was_enabled" -eq 1 ]]; then
        systemctl enable "soco@$new" >/dev/null 2>&1 || true
    fi
    ok "已重命名 $old -> $new"
}

cmd_ctl() { # start|stop|restart|enable|disable
    local act="$1" name="${2:-}"
    ensure_layout
    if [[ "$act" == "stop" && -z "$name" ]]; then
        # 停主服务时同步停 watchdog，防止 90 秒后被自动拉起
        systemctl stop soco-watchdog >/dev/null 2>&1 || true
    elif [[ "$act" == "start" || "$act" == "restart" ]]; then
        systemctl start soco-licence-sink soco-sink-redirect >/dev/null 2>&1 || true
    fi
    if [[ -z "$name" ]]; then
        systemctl "$act" soco >/dev/null 2>&1 || true
        for n in $(names); do systemctl "$act" "soco@$n" >/dev/null 2>&1 || true; done
        if [[ "$act" == "start" || "$act" == "restart" ]] && systemctl is-enabled soco-watchdog >/dev/null 2>&1; then
            systemctl start soco-watchdog >/dev/null 2>&1 || true
        fi
        ok "已对所有实例执行 $act"
        return
    fi
    [[ -f "$(conf_of "$name")" ]] || { err "实例不存在: $name"; exit 1; }
    systemctl "$act" "soco@$name"
}

cmd_log() {
    ensure_layout
    local name="${1:-}"; shift || true
    local fflag=""
    for a in "$@"; do [[ "$a" == "-f" ]] && fflag="-f"; done
    if [[ -z "$name" || "$name" == "-f" ]]; then
        journalctl -u soco -n 1000 $fflag
        return
    fi
    [[ -f "$(conf_of "$name")" ]] || { err "实例不存在: $name"; exit 1; }
    local d; d=$(get_kv "$(conf_of "$name")" log_file_dir)
    local logfile=""
    if [[ -n "$d" && -d "$d" ]]; then
        logfile=$(ls -1t "$d"/soga-*.log 2>/dev/null | awk 'NR==1' || true)
    fi
    if [[ -n "$logfile" ]]; then
        tail -n 1000 $fflag "$logfile"
    else
        journalctl -u "soco@$name" -n 1000 $fflag
    fi
}

cmd_config() {
    ensure_layout
    local name="${1:-}"; shift || true
    if [[ -z "$name" ]]; then
        msg "# $MAIN_CONF"; cat "$MAIN_CONF"; return
    fi
    local f; f=$(conf_of "$name")
    [[ -f "$f" ]] || { err "实例不存在: $name"; exit 1; }
    if [[ $# -eq 0 ]]; then cat "$f"; return; fi
    acquire_lock
    for kv in "$@"; do
        case "$kv" in
            *=*) set_kv "$f" "${kv%%=*}" "${kv#*=}" && ok "已写入 $kv" ;;
            *) warn "忽略: $kv" ;;
        esac
    done
    systemctl restart "soco@$name" >/dev/null 2>&1 && ok "已重启 soco@$name"
}

cmd_update() {
    acquire_lock
    ensure_layout
    local src="${1:-}"
    [[ -n "$src" ]] || { err "用法: soco update <本地文件|http(s)://...> [libsoco路径]"; exit 1; }
    # 临时目录必须收：以前只 mktemp 不删，每 update 一次就在 /tmp 留一份带二进制/私钥的目录。
    # 用全局变量 + 顶层 EXIT trap（函数内的 trap 在函数返回后就看不到 local 变量了）
    UPDATE_TMP=$(mktemp -d /var/tmp/soco-upd.XXXXXX 2>/dev/null || mktemp -d)
    local tmp="$UPDATE_TMP"
    case "$src" in
        http://*|https://*) curl -fsSL --connect-timeout 15 --max-time 300 --speed-limit 1024 --speed-time 30 --retry 3 --retry-delay 2 --retry-connrefused "$src" -o "$tmp/soco" || { err "下载失败"; exit 1; } ;;
        *) cp -f "$src" "$tmp/soco" ;;
    esac
    chmod +x "$tmp/soco"
    "$tmp/soco" -v >/dev/null 2>&1 || { err "新二进制无法运行（-v 失败）"; exit 1; }
    local ts; ts=$(date +%Y%m%d%H%M%S)
    cp -a "$SOCo_BIN" "$SOCo_BIN.bak.$ts"
    cp -f "$tmp/soco" "$SOCo_BIN.new.$$" && chmod 755 "$SOCo_BIN.new.$$" && mv -f "$SOCo_BIN.new.$$" "$SOCo_BIN"
    if [[ -n "${2:-}" && -f "${2}" ]]; then
        cp -a "$SOCo_LIB" "$SOCo_LIB.bak.$ts"
        cp -f "$2" "$SOCo_LIB.new.$$" && chmod 600 "$SOCo_LIB.new.$$" && mv -f "$SOCo_LIB.new.$$" "$SOCo_LIB"
    fi
    systemctl restart soco >/dev/null 2>&1 || true
    for n in $(names); do systemctl restart "soco@$n" >/dev/null 2>&1 || true; done
    ok "已更新 $SOCo_BIN（备份 .bak.$ts）并重启全部实例"
}

cmd_uninstall() {
    local purge=0 yes=0 a
    for a in "$@"; do
        case "$a" in
            --purge) purge=1 ;;
            --yes|-y) yes=1 ;;
            *) err "用法: soco uninstall [--purge] [--yes]"; exit 2 ;;
        esac
    done
    warn "这会停止并禁用所有 soco 实例 + watchdog + 授权 sink，删除 $BIN_DIR 与 systemd 单元，"
    if [[ "$purge" -eq 1 ]]; then
        warn "并清掉 /etc/hosts 本项目授权域名、nft 专用链，以及 /etc/soga、/etc/soco、/etc/so 配置（--purge）。"
    else
        warn "并清掉 /etc/hosts 里本项目的 4 条授权域名与 nft 里本项目的链；/etc/soga 配置保留。"
    fi
    if [[ "$yes" -ne 1 ]]; then
        msg "▸ 确认卸载？请输入 yes 确认（直接回车或其它输入取消）："
        read -r a || a=""
        [[ "$a" == "yes" ]] || { warn "已取消"; return; }
    fi
    acquire_lock

    # 先掐 watchdog：否则它会在 soco 停掉之后把 soco 拉回来
    systemctl disable --now soco-watchdog soco-routes-guard.path soco-routes-guard.service 2>/dev/null || true
    systemctl disable --now soco 2>/dev/null || true
    for n in $(names); do systemctl disable --now "soco@$n" 2>/dev/null || true; done
    for u in $(systemctl list-units --type=service --all --no-legend --no-pager 'soco@*.service' 2>/dev/null | awk '{print $1}'); do
        systemctl disable --now "$u" 2>/dev/null || true
    done
    systemctl disable --now soco-licence-sink soco-sink-redirect 2>/dev/null || true

    rm -f "$UNIT_DIR/soco.service" "$UNIT_DIR/soco@.service" "$UNIT_DIR/soco-watchdog.service" \
          "$UNIT_DIR/soco-licence-sink.service" "$UNIT_DIR/soco-sink-redirect.service" \
          "$UNIT_DIR/soco-routes-guard.service" "$UNIT_DIR/soco-routes-guard.path" \
          /usr/local/bin/soco /usr/bin/soco /usr/local/bin/so-console /usr/bin/so-console /usr/bin/soga /usr/bin/soco-verify /usr/bin/soco-uninstall /usr/bin/soco-multi /usr/bin/soga-compat.sh
    rm -f "$UNIT_DIR"/*.target.wants/soco*.service "$UNIT_DIR"/*.target.wants/soco-routes-guard.path
    rm -rf "$BIN_DIR" /var/log/soco-watchdog.log /var/log/soco-watchdog.log.1 /var/log/soco-routes-guard.log /var/tmp/soco-watchdog-sbox.err /var/lock/soco-routes-guard.lock
    rm -rf /tmp/probe-multi-* /var/tmp/probe-multi-* /var/tmp/so-bin.* /var/tmp/so-clone.* /var/tmp/so-src.* /var/tmp/so-sb.* /var/tmp/so-resolv.* 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed 2>/dev/null || true

    # hosts：只剥离本项目的授权域名（若与 localhost 混写同行，保留 localhost；原子写回）
    local lh="sksjd.vaxilu.com agdfgkdfg.singledance.xyz boiudihsdfk.singledance.xyz sxp7hu5t.cilema.xyz"
    if grep -qiE "([[:space:]]|^)($(printf '%s' "$lh" | tr ' ' '|'))([[:space:]]|$)" /etc/hosts 2>/dev/null; then
        local ht; ht=$(mktemp /etc/.hosts.XXXXXX 2>/dev/null || mktemp) || ht=""
        if [[ -n "$ht" ]]; then
            if awk -v list="$lh" '
                BEGIN { n = split(list, a, " "); for (i = 1; i <= n; i++) ours[tolower(a[i])] = 1 }
                /^[[:space:]]*#/ { print; next }
                {
                    orig = $0
                    body = $0
                    sub(/#.*/, "", body)
                    m = split(body, f, /[[:space:]]+/)
                    if (m >= 2) {
                        hit = 0; kept = ""
                        for (i = 2; i <= m; i++) {
                            if (tolower(f[i]) in ours) hit = 1
                            else kept = (kept == "" ? f[i] : kept " " f[i])
                        }
                        if (hit) {
                            if (kept != "") print f[1] " " kept
                            next
                        }
                    }
                    print orig
                }' /etc/hosts > "$ht"; then
                chmod --reference=/etc/hosts "$ht" 2>/dev/null || chmod 644 "$ht"
                chown --reference=/etc/hosts "$ht" 2>/dev/null || true
                mv -f "$ht" /etc/hosts 2>/dev/null || { cat "$ht" > /etc/hosts; rm -f "$ht"; }
            else
                rm -f "$ht"; warn "/etc/hosts 改写失败（原文件未动）"
            fi
        fi
    fi

    # nft：只删本项目自己的链/表，绝不删整张 ip nat（docker/iptables-nft 的 NAT 也在这张表里）
    if command -v nft >/dev/null 2>&1; then
        nft delete chain ip nat redir 2>/dev/null || true
        nft delete table ip soco_sink 2>/dev/null || true
    fi

    if [[ "$purge" -eq 1 ]]; then
        rm -rf "$CONF_DIR" /etc/soco /etc/so
        ok "已彻底卸载（配置已一并删除）"
    else
        ok "已卸载；$CONF_DIR 下的配置与实例目录未删除"
    fi
}

menu() {
    msg "soco-multi 底层多实例脚本（日常运维推荐直接使用统一控制台：soco / soco inst）"
    msg "  soco-multi list                          - 列出实例及状态"
    msg "  soco-multi new <name> [k=v ...]          - 新建实例"
    msg "  soco-multi remove <name> [name...]       - 删除实例"
    msg "  soco-multi rename <old> <new>            - 重命名实例"
    msg "  soco-multi start|stop|restart [name]     - 启停实例（省略 name = 全部）"
    msg "  soco-multi status [name]                 - 看 systemd 状态"
    msg "  soco-multi enable|disable [name]         - 开机自启"
    msg "  soco-multi log [name] [-f]               - 看实例日志"
    msg "  soco-multi config [name] [k=v ...]       - 读/改实例配置"
    msg "  soco-multi update <文件|URL> [lib]       - 更新主程序/适配层"
    msg "  soco-multi uninstall                     - 卸载"
    msg "  soco-multi version                       - 版本"
}

cmd_version() { "$SOCo_BIN" -v 2>/dev/null | awk 'NR==1' || true; }

main() {
    need_root
    local sub="${1:-}"; shift || true
    case "$sub" in
        list|ls)        cmd_list ;;
        new|add)        cmd_new "$@" ;;
        remove|rm|del)  cmd_remove "$@" ;;
        rename|mv)      cmd_rename "$@" ;;
        start|stop|restart|enable|disable) cmd_ctl "$sub" "$@" ;;
        status)         cmd_status "$@" ;;
        log|logs)       cmd_log "$@" ;;
        config|conf)    cmd_config "$@" ;;
        update|upgrade) cmd_update "$@" ;;
        uninstall)      cmd_uninstall "$@" ;;
        version|v)      cmd_version ;;
        ''|menu|help|-h|--help) menu ;;
        *) menu ;;
    esac
}

main "$@"