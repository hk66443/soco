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
import re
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

BIN_DIR = Path(os.environ.get('SO_BIN_DIR') or '/usr/local/soco')
CONF_CANDIDATES = [Path('/etc/soga/soga.conf'), Path('/etc/soco/soco.conf')]
SBOX = Path(os.environ['SO_SBOX']) if os.environ.get('SO_SBOX') else (BIN_DIR / 'sing-box-probe')
CFGPATH = BIN_DIR / 'watchdog-client.json'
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
_INVIS_RX = re.compile(r'[\u200b-\u200f\u202a-\u202e\u2060\ufeff\r]+')


def log(rec):
    rec['utc'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
    try:
        if LOG.exists() and LOG.stat().st_size > MAX_LOG:
            os.replace(str(LOG), str(LOG) + '.1')
        with LOG.open('a', encoding='utf-8') as f:
            f.write(json.dumps(rec) + '\n')
    except Exception:
        pass


class Marker(BaseHTTPRequestHandler):
    timeout = 5.0                  # 防止慢连接/半开连接永久占住处理线程

    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Length', '1')
        self.end_headers()
        self.wfile.write(b'M')

    def log_message(self, *a):
        pass


class ReusableHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def conf_path():
    for p in CONF_CANDIDATES:
        if p.is_file():
            return p
    return None


def kv(path):
    d = {}
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        line = _INVIS_RX.sub('', line).strip()
        if line and not line.startswith('#') and '=' in line:
            k, v = line.split('=', 1)
            d[k.strip()] = v.strip()
    return d


def _as_dict(val):
    if isinstance(val, dict):
        return val
    if isinstance(val, str):
        s = val.strip()
        if s.startswith('{'):
            try:
                parsed = json.loads(s)
                if isinstance(parsed, dict):
                    return parsed
            except ValueError:
                pass
    return {}


def _to_int(val, default=None):
    if isinstance(val, bool):
        return int(val)
    if isinstance(val, (int, float)):
        return int(val)
    if isinstance(val, str):
        m = re.search(r'-?\d+', val.strip())
        if m:
            try:
                return int(m.group(0))
            except ValueError:
                pass
    return default


def _ss2022_user_psk(raw_uid, key_len):
    s = str(raw_uid or '').strip()
    try:
        s = str(uuid.UUID(s))
    except ValueError:
        pass
    raw = s.encode('utf-8')
    if len(raw) < key_len:
        raw = raw.ljust(key_len, b'\x00')
    return base64.b64encode(raw[:key_len]).decode()


def _parse_hy2_obfs(node):
    obfs = node.get('obfs')
    if not obfs:
        return None
    if isinstance(obfs, dict):
        if obfs.get('open') is False:
            return None
        otype = str(obfs.get('type') or '').strip()
        opw = str(obfs.get('password') or '').strip()
        return {'type': otype, 'password': opw} if otype else None
    otype = str(obfs).strip()
    if not otype or otype.lower() in ('none', 'false', '0'):
        return None
    opw = str(node.get('obfs-password') or node.get('obfs_password') or '')
    return {'type': otype, 'password': opw}


def _reap(proc, timeout=5):
    """安全终止并 wait 回收子进程，彻底避免 SIGKILL 后遗留僵尸进程。"""
    if proc is None:
        return
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=3)
                except Exception:
                    pass
        else:
            proc.wait(timeout=1)
    except Exception:
        pass


def wait_socks_ready(port, proc, timeout=8.0):
    """等待 sing-box 的 socks 入口就绪；若期间进程退出返回 False（绝不误判 soco 故障）。"""
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc is not None and proc.poll() is not None:
            return False
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.settimeout(0.3)
            if s.connect_ex(('127.0.0.1', port)) == 0:
                return True
        except OSError:
            pass
        finally:
            s.close()
        time.sleep(0.15)
    return False


def panel(conf, what):
    for req in ('webapi_url', 'node_id', 'webapi_key'):
        if not conf.get(req):
            raise RuntimeError('conf missing %s' % req)
    base = conf['webapi_url'].rstrip('/')
    stype = (conf.get('server_type') or 'vless').strip().lower()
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
    net = str(node.get('network') or '').strip().lower()
    ns = _as_dict(node.get('networkSettings') or node.get('network_settings'))
    if net == 'ws':
        t = {'type': 'ws', 'path': str(ns.get('path') or '/')}
        hdrs = _as_dict(ns.get('headers'))
        host = hdrs.get('Host') or hdrs.get('host') or ns.get('host')
        if host:
            t['headers'] = {'Host': str(host)}
        return t
    if net == 'grpc':
        return {'type': 'grpc', 'service_name': str(ns.get('serviceName') or ns.get('service_name') or '')}
    if net == 'httpupgrade':
        t = {'type': 'httpupgrade', 'path': str(ns.get('path') or '/')}
        if ns.get('host'):
            t['host'] = str(ns['host'])
        return t
    return None


def build_cfg(conf, node, user, port):
    """按 server_type 与面板配置生成 sing-box 配置；不支持或配置不完整/脏数据时返回 (None, None)（绝不误杀健康节点）。"""
    if not isinstance(conf, dict) or not isinstance(node, dict) or not isinstance(user, dict):
        return None, None
    stype = (conf.get('server_type') or 'vless').strip().lower()
    sport = _to_int(node.get('server_port'))
    uid = str(user.get('uuid') or '').strip()
    if not sport or not (1 <= sport <= 65535) or not uid:
        return None, None
    tls = _as_dict(node.get('tls_settings'))
    sni = str(tls.get('server_name') or node.get('server_name') or node.get('host')
              or conf.get('cert_domain') or '').strip()
    tls_flag = _to_int(node.get('tls'), default=None)

    if stype == 'ss':
        cipher = str(node.get('cipher') or '').strip()
        if not cipher:
            return None, None
        if cipher.startswith('2022-'):
            skey = str(node.get('server_key') or '').strip()
            if not skey:
                return None, None
            key_len = 16 if '128' in cipher else 32
            uk = _ss2022_user_psk(uid, key_len)
            pw = skey + ':' + uk
        else:
            pw = uid
        out = {'type': 'shadowsocks', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'method': cipher, 'password': pw, 'network': 'tcp'}
        key = 'ss|%s|%s|%s' % (cipher, sport, pw)
    elif stype == 'trojan':
        if tls_flag == 2 and tls.get('public_key'):
            tls_obj = {'enabled': True, 'server_name': sni or 'www.apple.com',
                       'utls': {'enabled': True, 'fingerprint': 'chrome'},
                       'reality': {'enabled': True, 'public_key': str(tls['public_key']),
                                   'short_id': str(tls.get('short_id') or '')}}
        else:
            tls_obj = {'enabled': True, 'insecure': True, 'server_name': sni}
        out = {'type': 'trojan', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'password': uid, 'tls': tls_obj}
        tr = _transport(node)
        if tr:
            out['transport'] = tr
        key = 'trojan|%s|%s|%s|%s' % (sport, uid, sni, tls.get('public_key') or '')
    elif stype in ('vmess', 'v2ray'):
        out = {'type': 'vmess', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'uuid': uid, 'security': 'auto', 'alter_id': 0}
        if tls_flag:
            out['tls'] = {'enabled': True, 'insecure': True, 'server_name': sni}
        tr = _transport(node)
        if tr:
            out['transport'] = tr
        key = 'vmess|%s|%s|%s|%s' % (sport, uid, node.get('network') or '', tls_flag or 0)
    elif stype == 'anytls':
        out = {'type': 'anytls', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'password': uid,
               'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
        key = 'anytls|%s|%s|%s' % (sport, uid, sni)
    elif stype in ('hysteria', 'hysteria2'):
        ver = _to_int(node.get('version'), default=2)
        up = _to_int(node.get('up_mbps'), default=0) or 0
        down = _to_int(node.get('down_mbps'), default=0) or 0
        if ver == 1:
            out = {'type': 'hysteria', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'auth_str': uid,
                   'up_mbps': up if up > 0 else 100,
                   'down_mbps': down if down > 0 else 100,
                   'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
            if node.get('obfs'):
                out['obfs'] = str(node['obfs'])
            key = 'hy1|%s|%s|%s|%s' % (sport, uid, sni, node.get('obfs') or '')
        else:
            out = {'type': 'hysteria2', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'password': uid,
                   'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
            if up > 0:
                out['up_mbps'] = up
            if down > 0:
                out['down_mbps'] = down
            obfs_obj = _parse_hy2_obfs(node)
            if obfs_obj:
                out['obfs'] = obfs_obj
            key = 'hy2|%s|%s|%s|%s' % (sport, uid, sni, json.dumps(obfs_obj or {}, sort_keys=True))
    elif stype == 'vless':
        if tls_flag == 0 and not tls.get('public_key'):
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': uid}
            if node.get('flow'):
                out['flow'] = str(node['flow'])
            tr = _transport(node)
            if tr:
                out['transport'] = tr
            key = 'vless-plain|%s|%s' % (sport, uid)
        elif tls_flag == 1 and not tls.get('public_key'):
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': uid,
                   'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
            if node.get('flow'):
                out['flow'] = str(node['flow'])
            tr = _transport(node)
            if tr:
                out['transport'] = tr
            key = 'vless-tls|%s|%s|%s' % (sport, uid, sni)
        else:
            pk = str(tls.get('public_key') or '').strip()
            if not pk:
                return None, None
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': uid,
                   'tls': {'enabled': True,
                           'server_name': str(tls.get('server_name') or 'www.apple.com'),
                           'utls': {'enabled': True, 'fingerprint': 'chrome'},
                           'reality': {'enabled': True,
                                       'public_key': pk,
                                       'short_id': str(tls.get('short_id') or '')}}}
            tr = _transport(node)
            if tr:
                out['transport'] = tr
            flow_val = str(node.get('flow') or '').strip() if 'flow' in node else ('' if tr else 'xtls-rprx-vision')
            if flow_val:
                out['flow'] = flow_val
            key = 'vless|%s|%s|%s|%s|%s|%s' % (
                sport, uid, pk, tls.get('short_id') or '', flow_val, json.dumps(tr or {}, sort_keys=True))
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


FALLBACK_PROBE_URL = os.environ.get('WATCHDOG_FALLBACK_URL', 'https://www.cloudflare.com/cdn-cgi/trace').strip()


def probe_once(port=SOCKS_PORT):
    """优先测本机回环 marker；若面板审计规则拦截了 127.0.0.1/geoip:private，回退公网轻量探测避免误杀健康节点。"""
    try:
        c = subprocess.run(['curl', '-sS', '-x', 'socks5h://127.0.0.1:%d' % port,
                            '--connect-timeout', '5', '--max-time', '10', 'http://127.0.0.1:%d/' % MARKER_PORT],
                           capture_output=True, text=True, timeout=20)
    except subprocess.TimeoutExpired:
        c = subprocess.CompletedProcess([], 124, '', 'curl timeout')
    if c.returncode == 0 and c.stdout.strip() == 'M':
        return True, c
    fb = FALLBACK_PROBE_URL
    if fb and fb.lower() not in ('0', 'off', 'none', 'false'):
        try:
            c2 = subprocess.run(['curl', '-sS', '-x', 'socks5h://127.0.0.1:%d' % port,
                                 '--connect-timeout', '6', '--max-time', '12', fb],
                                capture_output=True, text=True, timeout=22)
        except subprocess.TimeoutExpired:
            c2 = subprocess.CompletedProcess([], 124, '', 'fallback curl timeout')
        if c2.returncode == 0 and (('ip=' in c2.stdout) if 'cdn-cgi/trace' in fb else bool(c2.stdout.strip())):
            return True, c2
    return False, c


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
        srv = ReusableHTTPServer(('127.0.0.1', MARKER_PORT), Marker)
    except OSError as e:
        # marker 端口被占：整个探针无法工作。以前直接 traceback → systemd 无限重启。
        log({'event': 'marker_bind_failed', 'port': MARKER_PORT, 'err': str(e)[:160],
             'action': 'exit'})
        print('watchdog: marker 端口 %d 被占用（%s）；不启动，避免把健康服务判成故障'
              % (MARKER_PORT, e), file=sys.stderr, flush=True)
        return 1
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    client = None
    client_key = None
    # 退出时把 sing-box 彻底回收并关掉 marker 监听，不留僵尸与孤儿端口
    client_box = [None]

    def _cleanup_all():
        _reap(client_box[0], timeout=5)
        client_box[0] = None
        try:
            srv.shutdown()
            srv.server_close()
        except Exception:
            pass

    atexit.register(_cleanup_all)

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
            u_resp = panel(conf, 'user')
            raw_users = u_resp.get('users') if isinstance(u_resp, dict) else None
            users = [u for u in raw_users if isinstance(u, dict) and str(u.get('uuid') or '').strip()] \
                if isinstance(raw_users, list) else []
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
                if client is not None:
                    _reap(client, timeout=5)
                    client = None
                    client_box[0] = None
                CFGPATH.parent.mkdir(parents=True, exist_ok=True)
                tmp_cfg = CFGPATH.with_name('.' + CFGPATH.name + '.tmp')
                tmp_cfg.write_text(json.dumps(cfg), encoding='utf-8')
                tmp_cfg.chmod(0o600)
                os.replace(str(tmp_cfg), str(CFGPATH))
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
                if not wait_socks_ready(socks, client, timeout=8.0):
                    err_tail = ''
                    try:
                        lines = SBOX_ERR.read_text(encoding='utf-8', errors='replace').strip().splitlines()
                        err_tail = lines[-1][:160] if lines else ''
                    except OSError:
                        pass
                    rc_val = client.poll()
                    log({'event': 'sbox_not_ready', 'rc': rc_val, 'err': err_tail,
                         'type': conf.get('server_type'), 'action': 'skip'})
                    _reap(client, timeout=3)
                    client = None
                    client_box[0] = None
                    client_key = None
                    time.sleep(PROBE_EVERY)
                    continue

            # 探针客户端若中途异常退出，只清理重拉、绝不把健康 soco 判成故障去重启
            if client.poll() is not None:
                err_tail = ''
                try:
                    lines = SBOX_ERR.read_text(encoding='utf-8', errors='replace').strip().splitlines()
                    err_tail = lines[-1][:160] if lines else ''
                except OSError:
                    pass
                log({'event': 'sbox_exited', 'rc': client.returncode, 'err': err_tail,
                     'type': conf.get('server_type'), 'action': 'skip'})
                _reap(client, timeout=2)
                client = None
                client_box[0] = None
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