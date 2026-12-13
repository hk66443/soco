#!/usr/bin/env python3
"""soco watchdog（统一版）：**协议自适应**的真实握手探活 + 停摆自动重启。

背景：AMD 跑 SS2022、ARM 跑 VLESS+REALITY，旧版把「VLESS 专用」脚本装到 AMD，
      REALITY 参数对 ss 节点无意义 → 探针永远失败 → 每 ~2 min 把健康的 soco 重启一次。

做法（两架构同一份，靠 soga.conf 的 server_type 自适应）：
  - 每 PROBE_EVERY 秒，从面板拉 config + user（node_type 按 server_type 自动映射）；
  - 用 sing-box 在本机 127.0.0.1:<空闲端口，默认 11009> 起 socks 入口，经本机节点打到 marker
    http://127.0.0.1:18089/，必须回 "M" 才算健康（端口在听不算）；
  - 连续 FAILS_TO_RESTART 次失败 → systemctl restart soco；
  - 面板拉不到用户 / 网络异常 → unknown，不重启；
  - 进程启动 30 s 内不判；PREEMPT_SECONDS>0 时按运行时长兜底先行重启（默认 0 = 关）；
  - 退出（SIGTERM/SIGINT/SIGHUP）时把自己拉起的 sing-box 一起收掉，不留孤儿占端口。

配置路径候选：/etc/soga/soga.conf（现行）→ /etc/soco/soco.conf（旧路径）。
"""
import atexit
import base64
import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CONF_CANDIDATES = [Path('/etc/soga/soga.conf'), Path('/etc/soco/soco.conf')]
SBOX = Path('/usr/local/soco/sing-box-probe')
CFGPATH = Path('/usr/local/soco/watchdog-client.json')
SBOX_ERR = Path('/var/tmp/soco-watchdog-sbox.err')
LOG = Path('/var/log/soco-watchdog.log')
SERVICE = 'soco.service'
MARKER_PORT = 18089
SOCKS_PORT = 11009
PROBE_EVERY = int(os.environ.get('PROBE_EVERY', '30'))
FAILS_TO_RESTART = int(os.environ.get('FAILS_TO_RESTART', '3'))
PREEMPT = float(os.environ.get('PREEMPT_SECONDS', '0'))
MAX_LOG = 5 * 1024 * 1024
STORM_LIMIT = int(os.environ.get('STORM_LIMIT', '5'))   # 连续重启这么多次就停手


def log(rec):
    rec['utc'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
    try:
        if LOG.exists() and LOG.stat().st_size > MAX_LOG:
            os.replace(str(LOG), str(LOG) + '.1')
        with LOG.open('a') as f:
            f.write(json.dumps(rec) + '\n')
    except Exception:
        pass


class Marker(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Length', '1')
        self.end_headers()
        self.wfile.write(b'M')

    def log_message(self, *a):
        pass


def conf_path():
    for p in CONF_CANDIDATES:
        if p.is_file():
            return p
    return None


def kv(path):
    d = {}
    for line in path.read_text(errors='replace').splitlines():
        line = line.strip()
        if line and not line.startswith('#') and '=' in line:
            k, v = line.split('=', 1)
            d[k.strip()] = v.strip()
    return d


def panel(conf, what):
    base = conf['webapi_url'].rstrip('/')
    stype = (conf.get('server_type') or 'vless').lower()
    node_type = {'ss': 'shadowsocks', 'v2ray': 'vmess', 'hysteria2': 'hysteria'}.get(stype, stype)
    tok = urllib.parse.quote(conf['webapi_key'], safe='')
    url = '%s/api/v1/server/UniProxy/%s?node_id=%s&node_type=%s&token=%s' % (
        base, what, conf['node_id'], node_type, tok)
    out = subprocess.run(['curl', '-sS', '--connect-timeout', '8', '--max-time', '20',
                          '--retry', '1', '--retry-delay', '1', url],
                         capture_output=True, text=True, timeout=35)
    if out.returncode != 0:
        raise RuntimeError('panel fetch rc=%d %s' % (out.returncode, out.stderr.strip()[:120]))
    try:
        return json.loads(out.stdout)
    except ValueError:
        # 面板返回 HTML（域名错 / 面板维护）时以前直接抛 ValueError，日志里只有一个类型名
        raise RuntimeError('panel returned non-JSON: %s' % out.stdout[:120].replace('\n', ' '))


def _transport(node):
    net = (node.get('network') or '').lower()
    ns = node.get('networkSettings') or node.get('network_settings') or {}
    if net == 'ws':
        t = {'type': 'ws', 'path': ns.get('path') or '/'}
        hdrs = ns.get('headers') or {}
        if hdrs.get('Host'):
            t['headers'] = {'Host': hdrs['Host']}
        return t
    if net == 'grpc':
        return {'type': 'grpc', 'service_name': ns.get('serviceName') or ns.get('service_name') or ''}
    return None


def build_cfg(conf, node, user, port):
    """按 server_type 与面板配置生成 sing-box 配置；不支持或配置不完整时返回 (None, None)（绝不误杀健康节点）。"""
    stype = (conf.get('server_type') or 'vless').lower()
    if not isinstance(node, dict) or not node.get('server_port') or not user.get('uuid'):
        return None, None
    sport = int(node['server_port'])
    tls = node.get('tls_settings') or {}
    if not isinstance(tls, dict):
        tls = {}
    sni = tls.get('server_name') or node.get('server_name') or node.get('host') or conf.get('cert_domain') or ''

    if stype == 'ss':
        cipher = node.get('cipher')
        if not cipher:
            return None, None
        if cipher.startswith('2022-'):
            if not node.get('server_key'):
                return None, None
            key_len = 16 if '128' in cipher else 32
            uk = base64.b64encode(str(uuid.UUID(str(user['uuid']))).encode('utf-8')[:key_len]).decode()
            pw = node['server_key'] + ':' + uk
        else:
            pw = str(user['uuid'])
        out = {'type': 'shadowsocks', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'method': cipher, 'password': pw, 'network': 'tcp'}
        key = 'ss|%s|%s|%s' % (cipher, sport, pw)
    elif stype == 'trojan':
        out = {'type': 'trojan', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'password': str(user['uuid']),
               'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
        tr = _transport(node)
        if tr:
            out['transport'] = tr
        key = 'trojan|%s|%s|%s' % (sport, user['uuid'], sni)
    elif stype in ('vmess', 'v2ray'):
        out = {'type': 'vmess', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'uuid': str(user['uuid']), 'security': 'auto', 'alter_id': 0}
        if node.get('tls'):
            out['tls'] = {'enabled': True, 'insecure': True, 'server_name': sni}
        tr = _transport(node)
        if tr:
            out['transport'] = tr
        key = 'vmess|%s|%s|%s' % (sport, user['uuid'], node.get('network') or '')
    elif stype == 'anytls':
        out = {'type': 'anytls', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'password': str(user['uuid']),
               'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
        key = 'anytls|%s|%s|%s' % (sport, user['uuid'], sni)
    elif stype in ('hysteria', 'hysteria2'):
        ver = int(node.get('version') or 2)
        if ver == 1:
            out = {'type': 'hysteria', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'auth_str': str(user['uuid']),
                   'up_mbps': int(node.get('up_mbps') or 100),
                   'down_mbps': int(node.get('down_mbps') or 100),
                   'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
            if node.get('obfs'):
                out['obfs'] = str(node['obfs'])
            key = 'hy1|%s|%s|%s|%s' % (sport, user['uuid'], sni, node.get('obfs') or '')
        else:
            out = {'type': 'hysteria2', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'password': str(user['uuid']),
                   'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
            if int(node.get('up_mbps') or 0) > 0:
                out['up_mbps'] = int(node['up_mbps'])
            if int(node.get('down_mbps') or 0) > 0:
                out['down_mbps'] = int(node['down_mbps'])
            if node.get('obfs'):
                out['obfs'] = {'type': str(node['obfs']),
                               'password': str(node.get('obfs-password') or node.get('obfs_password') or '')}
            key = 'hy2|%s|%s|%s|%s' % (sport, user['uuid'], sni, node.get('obfs') or '')
    elif stype == 'vless':
        if node.get('tls') == 0 and not tls.get('public_key'):
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': user['uuid']}
            if node.get('flow'):
                out['flow'] = node['flow']
            tr = _transport(node)
            if tr:
                out['transport'] = tr
            key = 'vless-plain|%s|%s' % (sport, user['uuid'])
        elif node.get('tls') == 1 and not tls.get('public_key'):
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': user['uuid'],
                   'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
            if node.get('flow'):
                out['flow'] = node['flow']
            tr = _transport(node)
            if tr:
                out['transport'] = tr
            key = 'vless-tls|%s|%s|%s' % (sport, user['uuid'], sni)
        else:
            if not tls.get('public_key'):
                return None, None
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': user['uuid'],
                   'flow': node.get('flow') or 'xtls-rprx-vision',
                   'tls': {'enabled': True,
                           'server_name': tls.get('server_name') or 'www.apple.com',
                           'utls': {'enabled': True, 'fingerprint': 'chrome'},
                           'reality': {'enabled': True,
                                       'public_key': tls.get('public_key'),
                                       'short_id': tls.get('short_id') or ''}}}
            key = 'vless|%s|%s|%s|%s' % (sport, user['uuid'],
                                         tls.get('public_key'), tls.get('short_id'))
    else:
        return None, None
    cfg = {'log': {'level': 'error'},
           'inbounds': [{'type': 'socks', 'tag': 'in', 'listen': '127.0.0.1',
                         'listen_port': port}],
           'outbounds': [out], 'route': {'final': 'node'}}
    return cfg, key


def service_state():
    try:
        o = subprocess.run(['systemctl', 'show', SERVICE,
                            '--property=MainPID,ActiveState,NRestarts'],
                           capture_output=True, text=True, timeout=15).stdout
        return dict(l.split('=', 1) for l in o.splitlines() if '=' in l)
    except Exception:
        return {}


def soco_uptime():
    try:
        mono = int(subprocess.run(
            ['systemctl', 'show', SERVICE, '--property=ActiveEnterTimestampMonotonic', '--value'],
            capture_output=True, text=True, timeout=15).stdout.strip() or 0)
        if mono <= 0:
            return None
        now = int(float(Path('/proc/uptime').read_text().split()[0]) * 1_000_000)
        return max(0.0, (now - mono) / 1_000_000)
    except Exception:
        return None


def restart(reason, extra=None):
    rec = {'event': 'restart', 'reason': reason}
    if extra:
        rec.update(extra)
    log(rec)
    rc = -1
    try:
        rc = subprocess.run(['systemctl', 'restart', SERVICE],
                            capture_output=True, timeout=90).returncode
    except Exception as e:               # systemctl 超时/不存在：不要让 watchdog 自己崩掉
        log({'event': 'restart_error', 'reason': reason,
             'type': type(e).__name__, 'message': str(e)[:120]})
    if rc != 0:
        log({'event': 'restart_failed', 'reason': reason, 'rc': rc})
    time.sleep(25)


def probe_once(port=SOCKS_PORT):
    c = subprocess.run(['curl', '-sS', '-x', 'socks5h://127.0.0.1:%d' % port,
                        '--connect-timeout', '5', '--max-time', '10', 'http://127.0.0.1:%d/' % MARKER_PORT],
                       capture_output=True, text=True, timeout=20)
    return (c.returncode == 0 and c.stdout.strip() == 'M'), c


def port_free(port, host='127.0.0.1'):
    """端口是否空闲（用来挑一个能用的 socks 端口）。"""
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind((host, port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def pick_socks_port(preferred=SOCKS_PORT, span=50):
    """挑一个空闲的 socks 端口。

    以前固定 11009：遗留的 sing-box（父进程被杀、子进程没回收）会一直占着它，
    重启 watchdog 后探针就永久起不来 —— 要么判成故障去重启健康服务，要么永远 skip。
    """
    for p in range(preferred, preferred + span):
        if port_free(p):
            return p
    return None


def main():
    try:
        srv = ThreadingHTTPServer(('127.0.0.1', MARKER_PORT), Marker)
    except OSError as e:
        # marker 端口被占：整个探针无法工作。以前直接 traceback → systemd 无限重启。
        log({'event': 'marker_bind_failed', 'port': MARKER_PORT, 'err': str(e)[:160],
             'action': 'exit'})
        print('watchdog: marker 端口 %d 被占用（%s）；不启动，避免把健康服务判成故障'
              % (MARKER_PORT, e), file=sys.stderr, flush=True)
        return 1
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    client = None
    client_key = None
    # 退出时把 sing-box 一起收掉：以前 systemctl stop/kill 只会杀 watchdog 本体，
    # sing-box 变孤儿继续占着 socks 端口和 ~80 MB 内存（实测踩过，下次启动只能换端口）。
    client_box = [None]

    def _cleanup_client():
        p = client_box[0]
        if p is not None and p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=5)
            except Exception:
                p.kill()

    atexit.register(_cleanup_client)

    def _on_term(signum, _frame):
        log({'event': 'watchdog_signal', 'signal': int(signum), 'action': 'exit'})
        raise SystemExit(0)

    for _sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        try:
            signal.signal(_sig, _on_term)
        except (ValueError, OSError):
            pass

    fails = 0
    restarts = 0
    storm = False
    logged_ok = False
    logged_sbox_missing = False
    logged_unsupported = False
    last_preempt = 0.0
    socks = pick_socks_port()
    if socks is None:
        log({'event': 'no_free_socks_port', 'preferred': SOCKS_PORT, 'action': 'exit'})
        print('watchdog: 11009..%d 全被占用，找不到空闲 socks 端口；不启动'
              % (SOCKS_PORT + 49), file=sys.stderr, flush=True)
        return 1
    cp = conf_path()
    log({'event': 'watchdog_start', 'conf': str(cp), 'probe_every': PROBE_EVERY,
         'fails_to_restart': FAILS_TO_RESTART, 'preempt_seconds': PREEMPT,
         'socks_port': socks, 'sbox': str(SBOX), 'sbox_present': SBOX.is_file()})

    while True:
        try:
            cp = conf_path()
            if cp is None:
                log({'event': 'conf_missing', 'candidates': [str(p) for p in CONF_CANDIDATES],
                     'action': 'skip'})
                time.sleep(PROBE_EVERY)
                continue
            if not (SBOX.is_file() and os.access(str(SBOX), os.X_OK)):
                if not logged_sbox_missing:
                    log({'event': 'sbox_missing', 'sbox': str(SBOX), 'action': 'skip'})
                    logged_sbox_missing = True
                time.sleep(PROBE_EVERY)
                continue
            logged_sbox_missing = False
            up = soco_uptime()
            if up is not None and PREEMPT > 0 and up >= PREEMPT and (time.time() - last_preempt) > 60:
                last_preempt = time.time()
                restarts += 1
                restart('preemptive_before_key_check',
                        {'soco_uptime_s': round(up, 1), 'restarts': restarts})
                continue
            if up is not None and up < 30:
                time.sleep(PROBE_EVERY)
                continue

            conf = kv(cp)
            node = panel(conf, 'config')
            users = (panel(conf, 'user') or {}).get('users') or []
            if not users:
                log({'event': 'panel_no_users', 'action': 'skip'})
                time.sleep(PROBE_EVERY)
                continue

            cfg, key = build_cfg(conf, node, users[0], socks)
            if cfg is None:
                if not logged_unsupported:
                    log({'event': 'probe_cfg_skipped', 'type': conf.get('server_type'),
                         'action': 'skip', 'note': '协议不支持或面板 config 字段不完整，不触发重启'})
                    logged_unsupported = True
                time.sleep(PROBE_EVERY)
                continue
            logged_unsupported = False

            if client is None or client.poll() is not None or client_key != key:
                if client is not None and client.poll() is None:
                    client.terminate()
                    try:
                        client.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        client.kill()
                CFGPATH.write_text(json.dumps(cfg), encoding='utf-8')
                CFGPATH.chmod(0o600)
                try:
                    ef = SBOX_ERR.open('wb')
                except OSError:
                    ef = None
                try:
                    client = subprocess.Popen([str(SBOX), 'run', '-c', str(CFGPATH)],
                                              stdin=subprocess.DEVNULL,
                                              stdout=subprocess.DEVNULL,
                                              stderr=ef if ef is not None else subprocess.DEVNULL)
                finally:
                    if ef is not None:
                        ef.close()
                client_box[0] = client
                client_key = key
                time.sleep(3)

            # 探针客户端自身启动失败时绝不能把健康 soco 判成故障去重启
            if client.poll() is not None:
                err_tail = ''
                try:
                    lines = SBOX_ERR.read_text(encoding='utf-8', errors='replace').strip().splitlines()
                    err_tail = lines[-1][:160] if lines else ''
                except OSError:
                    pass
                log({'event': 'sbox_exited', 'rc': client.returncode, 'err': err_tail,
                     'type': conf.get('server_type'), 'action': 'skip'})
                client_key = None
                time.sleep(PROBE_EVERY)
                continue

            ok, c = probe_once(socks)
            if ok:
                if fails:
                    log({'event': 'recovered', 'fails_before': fails})
                elif not logged_ok:
                    log({'event': 'probe_ok', 'type': conf.get('server_type'),
                         'server_port': node.get('server_port'),
                         'uuid': str(users[0].get('uuid'))[:8] + '…'})
                    logged_ok = True
                if storm:
                    log({'event': 'storm_cleared', 'restarts_before': restarts})
                    storm = False
                # 成功一次就清零：以前只在 storm 时清零，几小时前那 1–4 次会一直累加，
                # 下一次连续失败很快就撞到 STORM_LIMIT → 该重启时反而不重启了
                restarts = 0
                fails = 0
            else:
                fails += 1
                log({'event': 'probe_failed', 'fails': fails, 'curl_exit': c.returncode,
                     'err': (c.stderr or '').strip()[:120], 'service': service_state(),
                     'soco_uptime_s': round(up or -1, 1), 'type': conf.get('server_type')})
                if fails >= FAILS_TO_RESTART:
                    restarts += 1
                    fails = 0
                    if restarts >= STORM_LIMIT:
                        # 重启 5 次还是不通：多半是节点/面板/网络本身的问题，继续重启只会
                        # 把服务来回掐断（每次 restart 都会断一次所有用户）。停手，只记录。
                        if not storm:
                            log({'event': 'restart_storm', 'restarts': restarts,
                                 'action': 'stop_restarting',
                                 'note': '恢复一次探活成功即自动解除并清零'})
                        storm = True
                    if not storm:
                        restart('probe_failed', {'restarts': restarts,
                                                 'type': conf.get('server_type')})
                        ok2, c2 = probe_once(socks)
                        log({'event': 'after_restart', 'ok': ok2, 'curl_exit': c2.returncode,
                             'restarts': restarts, 'service': service_state()})
        except Exception as e:
            log({'event': 'probe_error', 'type': type(e).__name__,
                 'message': str(e)[:200], 'action': 'skip'})
        time.sleep(PROBE_EVERY)


if __name__ == '__main__':
    sys.exit(main())