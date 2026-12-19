#!/bin/bash
# soco 卸载脚本（安装为 /usr/bin/soco-uninstall）
#
# 这里只拆「本项目装上去的东西」，而且**只拆自己那几条**：
#   · 停 soco / soco@* / watchdog / licence-sink / sink-redirect / routes-guard；
#   · 删本项目写的 systemd 单元（不动客户自己的单元）；
#   · /etc/hosts 只删本项目的 4 条授权域名（原子写回，中途被杀也不会留空文件）；
#   · nft 只删 ip nat 里的 redir 链与遗留的 ip soco_sink 表，
#     **绝不删整张 ip nat 表**——docker / iptables-nft / 防火墙的 NAT 也在这张表里，
#     早期版本在这里 `nft delete table ip nat`，等于卸载时顺手把同机容器网络打断。
#   · /etc/soga 配置与 instances 目录默认保留（有面板密钥，--purge 才删）。
#
# 用法：soco-uninstall [--purge] [--yes]
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

PURGE=0
YES=0
for a in "$@"; do
    case "$a" in
        --purge) PURGE=1 ;;
        --yes|-y) YES=1 ;;
        *) echo "用法: $0 [--purge] [--yes]"; exit 2 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || { echo "必须以 root 运行"; exit 1; }

LICENCE_HOSTS="sksjd.vaxilu.com agdfgkdfg.singledance.xyz boiudihsdfk.singledance.xyz sxp7hu5t.cilema.xyz"
UNIT_DIRS="/etc/systemd/system /usr/lib/systemd/system /lib/systemd/system"
BIN_DIR="${SO_BIN_DIR:-/usr/local/soco}"
CONF_DIR="${SOCO_CONF_DIR:-/etc/soga}"

echo "=============================================="
echo " soco 卸载"
echo "=============================================="

if [ "$YES" -ne 1 ]; then
    echo ""
    echo "将停止并删除：soco / soco@* / watchdog / licence-sink / sink-redirect / routes-guard"
    echo "将删除：${BIN_DIR}、/usr/bin/soco* 辅助命令、/etc/hosts 里本项目的 4 条授权域名"
    if [ "$PURGE" -eq 1 ]; then
        echo "将删除：/etc/soga 与 /etc/soco 配置（--purge）"
    else
        echo "将保留：/etc/soga 配置（--purge 才删）"
    fi
    echo "▸ 确认卸载？请输入 yes 确认（直接回车或其它输入取消）："
    read -r ans || ans=""
    [ "$ans" = "yes" ] || { echo "已取消"; exit 0; }
fi

echo ""
echo "=== 1. 停止并禁用服务 ==="
# 顺序有讲究：soco-watchdog 会把 soco 拉回来，所以先掐 watchdog，再停下游。
# 只碰 LoadState=loaded 的单元（以前对着一堆猜出来的名字 systemctl stop，
# 不存在就刷一屏 "Unit ... not loaded"，看着像卸载失败）。
STOP_ORDER="soco-watchdog soco-routes-guard.path soco-routes-guard.service soco-licence-sink soco-sink-redirect soco"
for u in $STOP_ORDER; do
    st="$(systemctl show -p LoadState --value "$u" 2>/dev/null)"
    [ "$st" = "loaded" ] || [ "$st" = "masked" ] || continue
    systemctl stop "$u" 2>/dev/null || true
    systemctl disable "$u" 2>/dev/null || true
    echo "  $u 已停用"
done
# 多实例：同时覆盖 wants 软链、/etc/soga/*.conf 与 systemd 当前存活的 soco@*.service
INST_UNITS=""
for f in /etc/systemd/system/multi-user.target.wants/soco@*.service; do
    [ -e "$f" ] || continue
    INST_UNITS="$INST_UNITS $(basename "$f")"
done
for f in "$CONF_DIR"/*.conf; do
    [ -f "$f" ] || continue
    n="$(basename "$f" .conf)"
    [ "$n" = "soga" ] || [ "$n" = "soco" ] && continue
    INST_UNITS="$INST_UNITS soco@${n}.service"
done
for u in $(systemctl list-units --type=service --all --no-legend --no-pager 'soco@*.service' 2>/dev/null | awk '{print $1}'); do
    INST_UNITS="$INST_UNITS $u"
done
for u in $(printf '%s\n' $INST_UNITS | sort -u); do
    [ -n "$u" ] || continue
    systemctl stop "$u" 2>/dev/null || true
    systemctl disable "$u" 2>/dev/null || true
    echo "  $u 已停用"
done
systemctl reset-failed 2>/dev/null || true

echo ""
echo "=== 2. 删除 unit 文件 ==="
for d in $UNIT_DIRS; do
    for u in soco-watchdog soco-licence-sink soco-sink-redirect soco-routes-guard soco soco@; do
        rm -f "$d/$u.service" 2>/dev/null || true
    done
    rm -f "$d/soco-routes-guard.path" 2>/dev/null || true
    rm -f "$d"/*.target.wants/soco*.service "$d"/*.target.wants/soco-routes-guard.path 2>/dev/null || true
done
systemctl daemon-reload 2>/dev/null || true
echo "  已删除"

echo ""
echo "=== 3. 清理残留进程与程序文件 ==="
for pid_dir in /proc/[0-9]*; do
    exe="$(readlink "$pid_dir/exe" 2>/dev/null || true)"
    case "$exe" in
        "${BIN_DIR}"/*|/usr/local/soga/*)
            kill -9 "${pid_dir##*/}" 2>/dev/null || true
            ;;
    esac
done
rm -rf "$BIN_DIR"
rm -f /usr/local/bin/soco /usr/bin/soco /usr/local/bin/so-console /usr/bin/so-console /usr/bin/soga /usr/bin/soco-verify /usr/bin/soco-uninstall /usr/bin/soco-multi /usr/bin/soga-compat.sh
rm -f /var/log/soco-watchdog.log /var/log/soco-watchdog.log.1 /var/log/soco-routes-guard.log /var/tmp/soco-watchdog-sbox.err /var/lock/soco-routes-guard.lock /var/lock/soco-ops.lock /tmp/.so-console.deploy.lock
rm -rf /tmp/probe-multi-* /var/tmp/probe-multi-* /var/tmp/so-bin.* /var/tmp/so-clone.* /var/tmp/so-src.* /var/tmp/so-sb.* /var/tmp/so-resolv.* 2>/dev/null || true
echo "  已删除 ${BIN_DIR}、日志/临时文件与辅助命令"

echo ""
echo "=== 4. hosts：只剥离本项目的授权域名（混写 localhost 时保留 localhost，原子写回）==="
if grep -qiE "([[:space:]]|^)($(echo "$LICENCE_HOSTS" | tr ' ' '|'))([[:space:]]|$)" /etc/hosts 2>/dev/null; then
    tmp="$(mktemp /etc/.hosts.XXXXXX 2>/dev/null || mktemp)" || { echo "  无法建临时文件，跳过"; tmp=""; }
    if [ -n "$tmp" ]; then
        if awk -v list="$LICENCE_HOSTS" '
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
            }' /etc/hosts > "$tmp"; then
            chmod --reference=/etc/hosts "$tmp" 2>/dev/null || chmod 644 "$tmp"
            chown --reference=/etc/hosts "$tmp" 2>/dev/null || true
            (mv -f "$tmp" /etc/hosts 2>/dev/null || { cat "$tmp" > /etc/hosts && rm -f "$tmp"; }) && echo "  已删除授权域名条目"
        else
            rm -f "$tmp"
            echo "  !! 改写 /etc/hosts 失败（原文件未动）"
        fi
    fi
else
    echo "  无本项目条目"
fi
# 让 glibc 丢掉缓存的解析结果（有就执行，没有不影响）
if command -v resolvectl >/dev/null 2>&1; then resolvectl flush-caches >/dev/null 2>&1 || true; fi

echo ""
echo "=== 5. nft：只删本项目自己的链/表 ==="
if command -v nft >/dev/null 2>&1; then
    nft delete chain ip nat redir 2>/dev/null && echo "  已删 ip nat redir 链" || echo "  ip nat redir 不存在"
    nft delete table ip soco_sink 2>/dev/null && echo "  已删 ip soco_sink 表" || echo "  ip soco_sink 不存在"
    echo "  （ip nat 表本身保留：docker / iptables-nft 的 NAT 也在这里）"
else
    echo "  无 nft 命令，跳过"
fi

echo ""
echo "=== 6. 配置文件 ==="
if [ "$PURGE" -eq 1 ]; then
    rm -rf "$CONF_DIR" /etc/soco /etc/so
    echo "  已删除 ${CONF_DIR}、/etc/soco 与 /etc/so（--purge）"
elif [ -d "$CONF_DIR" ] || [ -d /etc/soco ]; then
    echo "  保留 ${CONF_DIR}（面板密钥在里面）；确认不需要后手动：rm -rf ${CONF_DIR} /etc/soco /etc/so"
fi

echo ""
echo "=== 7. 备份目录 ==="
BACKUPS="$(ls -d /root/so-backup-*.tar.gz /root/soco-backup-* 2>/dev/null | tail -5)"
if [ -n "$BACKUPS" ]; then
    echo "$BACKUPS"
else
    echo "  无备份"
fi

echo ""
echo "=============================================="
echo " 卸载完成"
echo "=============================================="
echo "如需回到原版 soga：systemctl start soga"
echo ""
exit 0