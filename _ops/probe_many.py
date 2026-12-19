#!/usr/bin/env python3
"""多用户真实握手抽检：从面板取用户，逐个用 sing-box 客户端打本机节点。

用法：probe_many.py <count> [--idx 1,50,89,91,100,150,200,300,400,497]
协议自动识别：ss / vless(REALITY/TLS/明文) / vmess / trojan / anytls / hysteria(v1/v2)。
"""
import base64
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.parse
import uuid
from pathlib import Path

CONF = (Path(os.environ['SO_PROBE_CONF']) if os.environ.get('SO_PROBE_CONF')
        else next((p for p in [Path('/etc/soga/soga.conf'), Path('/etc/soco/soco.conf')]
                   if p.is_file()), None))
BIN_DIR = Path(os.environ.get('SO_BIN_DIR') or '/usr/local/soco')
SBOX = Path(os.environ['SO_SBOX']) if os.environ.get('SO_SBOX') else (BIN_DIR / 'sing-box-probe')
# 每次运行用独立目录 + 独立端口段：两个 probe 同时跑（或实例部署的验证和手动 probe 撞上）
# 会抢同一个 socks 端口，表现为随机 FAIL。
# 目录放 /var/tmp（根分区）而不是 /tmp：/tmp 常是 tmpfs，写满时 sing-box 配置写不进去，
# 表现为 `OSError: [Errno 28] No space left on device`（AMD 上实测过，tmpfs 只有 482 MB）。
WORK = Path('/var/tmp/probe-multi-%d' % os.getpid())
PORT_BASE = 13000 + (os.getpid() % 1000) * 2      # 每个 idx 占 2 个号，跨 pid 段不重叠
PORT_SPAN = 400
TRACE = 'https://www.cloudflare.com/cdn-cgi/trace'
_INVIS_RX = re.compile(r'[\u200b-\u200f\u202a-\u202e\u2060\ufeff\r]+')


def kv(path):
    d = {}
    for line in path.read_text(encoding='utf-8', errors='replace').splitlines():
        line = _INVIS_RX.sub('', line).strip()
        if line and not line.startswith('#') and '=' in line:
            k, v = line.split('=', 1)
            d[k.strip()] = v.strip()
    return d


def _as_dict(val):
    """兼容面板把 tls_settings / networkSettings 返回成 JSON 字符串或 None/list 的脏数据。"""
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
    """宽容解析整数（兼容 '100', '100 Mbps', True/False, None/脏串）。"""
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
    """生成 SS-2022 用户 PSK：优先按标准 UUID 截断编码，非 UUID 自定义串也能安全降级不抛 ValueError。"""
    s = str(raw_uid or '').strip()
    try:
        s = str(uuid.UUID(s))
    except ValueError:
        pass
    raw = s.encode('utf-8')
    if len(raw) < key_len:
        raw = raw.ljust(key_len, b'\x00')
    return base64.b64encode(raw[:key_len]).decode()


def _reap(proc, timeout=3):
    """终止并彻底回收子进程，防止 kill() 后未 wait() 产生僵尸进程（<defunct>）。"""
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


def panel(conf, what):
    missing = [k for k in ('webapi_url', 'node_id', 'webapi_key') if not conf.get(k)]
    if missing:
        raise SystemExit('配置缺少 %s（conf=%s）' % (', '.join(missing), CONF))
    base = conf['webapi_url'].rstrip('/')
    node = conf['node_id']
    stype = (conf.get('server_type') or 'vless').lower()
    node_type = {'ss': 'shadowsocks', 'v2ray': 'vmess', 'hysteria2': 'hysteria'}.get(stype, stype)
    tok = urllib.parse.quote(conf['webapi_key'], safe='')
    url = '%s/api/v1/server/UniProxy/%s?node_id=%s&node_type=%s&token=%s' % (
        base, what, node, node_type, tok)
    try:
        out = subprocess.run(['curl', '-sS', '--connect-timeout', '8', '--max-time', '20',
                              '--retry', '2', '--retry-delay', '1', url],
                             capture_output=True, text=True, timeout=45)
    except subprocess.TimeoutExpired:
        raise SystemExit('panel fetch timeout: %s' % base)
    if out.returncode != 0:
        raise SystemExit('panel fetch failed: %s' % out.stderr[:200])
    try:
        return json.loads(out.stdout)
    except ValueError:
        raise SystemExit('面板返回的不是 JSON（前 160 字节：%s）—— 查 webapi_url 是否正确、面板是否在维护'
                         % out.stdout[:160].replace('\n', ' '))


def pick_port(start):
    """从 start 往后找一个现在能 bind 的空闲端口。

    以前用「PORT_BASE + i」：两个 probe 同时跑时 pid%1000 只差几个号，端口段直接重叠，
    表现为随机 FAIL（端口被别人的 sing-box 占着）。逐个 bind 试最省事。
    """
    for p in range(start, start + PORT_SPAN):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(('127.0.0.1', p))
            return p
        except OSError:
            continue
        finally:
            s.close()
    return None


def wait_port(port, timeout=6.0):
    """等 sing-box 的 socks 入口真的开始监听（以前是死等 2 s，机器忙时不够、闲时白等）。"""
    deadline = time.time() + timeout
    while time.time() < deadline:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.settimeout(0.3)
            if s.connect_ex(('127.0.0.1', port)) == 0:
                return True
        finally:
            s.close()
        time.sleep(0.1)
    return False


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


def _parse_hy2_obfs(node):
    """兼容 XBoard/V2Board 两种 Hysteria2 obfs 结构：字符串+obfs-password 或 dict。"""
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


def build_cfg(conf, node, user, port):
    stype = (conf.get('server_type') or 'vless').strip().lower()
    if not isinstance(node, dict):
        raise SystemExit('面板 config 返回结构异常（非 JSON 对象，%s 节点）' % stype)
    if not isinstance(user, dict):
        raise SystemExit('面板用户条目结构异常（非 JSON 对象，%s 节点）' % stype)
    sport = _to_int(node.get('server_port'))
    if not sport or not (1 <= sport <= 65535):
        raise SystemExit('面板 config 缺少有效 server_port（%s 节点，收到：%r）' % (stype, node.get('server_port')))
    uid = str(user.get('uuid') or '').strip()
    if not uid:
        raise SystemExit('面板用户缺少 uuid（%s 需要）；查面板用户表' % stype)
    tls = _as_dict(node.get('tls_settings'))
    sni = str(tls.get('server_name') or node.get('server_name') or node.get('host')
              or conf.get('cert_domain') or '').strip()
    tls_flag = _to_int(node.get('tls'), default=None)

    if stype == 'ss':
        cipher = str(node.get('cipher') or '').strip()
        if not cipher:
            raise SystemExit('面板 config 缺少 cipher（ss 节点）；查面板侧该节点的 ss 配置')
        if cipher.startswith('2022-'):
            skey = str(node.get('server_key') or '').strip()
            if not skey:
                raise SystemExit('面板 config 缺少 server_key（ss 节点）；查面板侧该节点的 ss 配置')
            key_len = 16 if '128' in cipher else 32
            uk = _ss2022_user_psk(uid, key_len)
            pw = skey + ':' + uk
        else:
            pw = uid
        out = {'type': 'shadowsocks', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'method': cipher, 'password': pw, 'network': 'tcp'}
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
    elif stype in ('vmess', 'v2ray'):
        out = {'type': 'vmess', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'uuid': uid, 'security': 'auto', 'alter_id': 0}
        if tls_flag:
            out['tls'] = {'enabled': True, 'insecure': True, 'server_name': sni}
        tr = _transport(node)
        if tr:
            out['transport'] = tr
    elif stype == 'anytls':
        out = {'type': 'anytls', 'tag': 'node', 'server': '127.0.0.1',
               'server_port': sport, 'password': uid,
               'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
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
    elif stype == 'vless':
        if tls_flag == 0 and not tls.get('public_key'):
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': uid}
            if node.get('flow'):
                out['flow'] = str(node['flow'])
            tr = _transport(node)
            if tr:
                out['transport'] = tr
        elif tls_flag == 1 and not tls.get('public_key'):
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': uid,
                   'tls': {'enabled': True, 'insecure': True, 'server_name': sni}}
            if node.get('flow'):
                out['flow'] = str(node['flow'])
            tr = _transport(node)
            if tr:
                out['transport'] = tr
        else:
            pk = str(tls.get('public_key') or '').strip()
            if not pk:
                # REALITY 必须要有 public_key；面板没配好时以前会生成非法配置 → sing-box 起不来 → 全 FAIL
                raise SystemExit('节点是 %s + REALITY，但面板 config 没有 tls_settings.public_key'
                                 '（面板侧这个节点没配 REALITY？）' % stype)
            out = {'type': 'vless', 'tag': 'node', 'server': '127.0.0.1',
                   'server_port': sport, 'uuid': uid,
                   'tls': {'enabled': True, 'server_name': str(tls.get('server_name') or 'www.apple.com'),
                           'utls': {'enabled': True, 'fingerprint': 'chrome'},
                           'reality': {'enabled': True, 'public_key': pk,
                                       'short_id': str(tls.get('short_id') or '')}}}
            tr = _transport(node)
            if tr:
                out['transport'] = tr
            flow_val = str(node.get('flow') or '').strip() if 'flow' in node else ('' if tr else 'xtls-rprx-vision')
            if flow_val:
                out['flow'] = flow_val
    else:
        raise SystemExit('暂不支持该协议的自动握手探测：%s' % stype)
    return {'log': {'level': 'error'},
            'inbounds': [{'type': 'socks', 'tag': 'in', 'listen': '127.0.0.1', 'listen_port': port}],
            'outbounds': [out], 'route': {'final': 'node'}}


def main():
    raw_count = sys.argv[1].strip() if len(sys.argv) > 1 else '12'
    if raw_count.lower() in ('all', 'full'):
        count = None
    else:
        try:
            count = int(raw_count)
        except ValueError:
            print('count 必须是正整数（或 all）：%s' % raw_count)
            return 2
        if count <= 0:
            print('count 必须是正整数（或 all）：%s' % count)
            return 2
    idx_arg = sys.argv[2] if len(sys.argv) > 2 else ''
    if idx_arg and not all(x.strip().isdigit() for x in idx_arg.split(',') if x.strip()):
        print('索引只能是逗号分隔的数字：%s' % idx_arg)
        return 2
    if CONF is None or not CONF.is_file():
        print('找不到配置文件（/etc/soga/soga.conf 或 /etc/soco/soco.conf，或设置 SO_PROBE_CONF）')
        return 2
    if not (SBOX.is_file() and os.access(str(SBOX), os.X_OK)):
        print('找不到探测客户端：%s（可通过 SO_SBOX 或 SO_BIN_DIR 覆盖）' % SBOX)
        return 2
    # 收到 SIGTERM/SIGHUP 时转为 SystemExit，确保 finally 回收所有 sing-box 子进程并清理含密钥的 WORK 目录
    def _on_sig(signum, _frame):
        raise SystemExit(128 + int(signum))
    for _sig in (signal.SIGTERM, getattr(signal, 'SIGHUP', None)):
        if _sig is not None:
            try:
                signal.signal(_sig, _on_sig)
            except (ValueError, OSError):
                pass
    conf = kv(CONF)
    cfg = panel(conf, 'config')
    resp = panel(conf, 'user')
    raw_users = (resp.get('users') if isinstance(resp, dict) else None)
    users = [u for u in raw_users if isinstance(u, dict)] if isinstance(raw_users, list) else []
    n = len(users)
    if n == 0:
        # 面板这个节点一个用户都没有：以前 idxs 为空 → TOTAL ok=0/0 → rc=0（假成功）
        print('面板没有用户（node_id=%s, type=%s）' % (conf.get('node_id'), conf.get('server_type')))
        return 3
    if idx_arg:
        seen_idx = set()
        idxs = []
        for raw_x in idx_arg.split(','):
            xs = raw_x.strip()
            if not xs:
                continue
            iv = int(xs)
            if 1 <= iv <= n and (iv - 1) not in seen_idx:
                seen_idx.add(iv - 1)
                idxs.append(iv - 1)
    elif count is None or count >= n:
        idxs = list(range(n))
    else:
        step = max(1, n // count)
        idxs = list(range(0, n, step))[:count]
    if not idxs:
        print('索引全部越界（面板只有 %d 个用户）' % n)
        return 3
    try:
        WORK.mkdir(parents=True, exist_ok=True)
        WORK.chmod(0o700)       # 目录里全是含密钥的配置
    except OSError as e:
        print('临时目录不可写：%s（%s）—— 检查 /var/tmp 空间' % (WORK, e))
        return 4
    print('users=%d sample=%d type=%s conf=%s uptime_done'
          % (n, len(idxs), conf.get('server_type'), CONF))
    ok = 0
    fails = []
    procs = []
    try:
        for i, ix in enumerate(idxs):
            user = users[ix]
            uid = str(user.get('uuid') or '')
            if not uid:
                print('  idx=%-4d 面板用户缺 uuid，跳过' % (ix + 1))
                fails.append((ix + 1, '-', -1, 'missing uuid'))
                continue
            port = pick_port(PORT_BASE + i * 2)
            if port is None:
                print('  idx=%-4d 端口段被占满（%d–%d），跳过' % (ix + 1, PORT_BASE, PORT_BASE + PORT_SPAN))
                fails.append((ix + 1, uid[:8], -1, 'no free port'))
                continue
            p = WORK / ('%d.json' % i)
            p.write_text(json.dumps(build_cfg(conf, cfg, user, port)), encoding='utf-8')
            try:
                p.chmod(0o600)      # 配置里有 server_key + uuid，别让同机其它用户读到
            except OSError:
                pass
            errf = WORK / ('%d.err' % i)
            with errf.open('wb') as ef:
                proc = subprocess.Popen([str(SBOX), 'run', '-c', str(p)],
                                        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                        stderr=ef)
            procs.append(proc)
            if not wait_port(port):
                sb_err = ''
                try:
                    sb_err = errf.read_text(encoding='utf-8', errors='replace').strip().splitlines()[-1][:100]
                except Exception:
                    pass
                fails.append((ix + 1, uid[:8], -2, ('sing-box 未就绪: ' + sb_err) if sb_err else 'sing-box 未就绪'))
                print('  idx=%-4d id=%-6s uuid=%s FAIL (%s)'
                      % (ix + 1, user.get('id', '?'), uid[:8], sb_err or 'sing-box not listening'))
            else:
                try:
                    r = subprocess.run(['curl', '-sS', '-x', 'socks5h://127.0.0.1:%d' % port,
                                        '--connect-timeout', '6', '--max-time', '12', TRACE],
                                       capture_output=True, text=True, timeout=20)
                except subprocess.TimeoutExpired:
                    r = subprocess.CompletedProcess([], 124, '', 'timeout')
                good = r.returncode == 0 and 'ip=' in r.stdout
                if good:
                    ok += 1
                else:
                    fails.append((ix + 1, uid[:8], r.returncode, r.stderr.strip()[:60]))
                print('  idx=%-4d id=%-6s uuid=%s %s' % (ix + 1, user.get('id', '?'), uid[:8],
                                                         'OK' if good else 'FAIL'))
            procs.remove(proc)
            _reap(proc, timeout=4)
            time.sleep(0.2)
    finally:
        # 不管是 SystemExit（配置非法 / SIGTERM）还是 Ctrl-C，都不能留下 sing-box 僵尸或带密钥的临时目录
        for proc in procs:
            _reap(proc, timeout=3)
        shutil.rmtree(WORK, ignore_errors=True)
    print('TOTAL ok=%d/%d' % (ok, len(idxs)))
    for f in fails:
        print('  FAIL %s' % (f,))
    return 0 if ok == len(idxs) and not fails else 1


if __name__ == '__main__':
    sys.exit(main())