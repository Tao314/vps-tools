#!/usr/bin/env python3
# vps-tools v3.0.0 - lib/vpngate.py
# VPNGate 住宅网关守护进程（纯 Python3 标准库，无第三方依赖）。
#
# 定位：接在 Hy2 / Xray / trojan-x 后面供「住宅出口」——拉 VPNGate 公共节点、
# 筛出家宽（住宅）节点、维持一条 OpenVPN 隧道并自动漂移，对本机只提供一个
# 绑 127.0.0.1 的 SOCKS5 口；上层核心把命中规则的流量递给这个口即可。
#
# 安全口径（逐条落实，不许放宽）：
#   1. 节点列表只走 VPNGate 官方 API 的 HTTPS 且验证书，失败就用上次缓存，
#      绝不降级到不验签 / 明文 HTTP。
#   2. .ovpn 配置喂 openvpn 前先剥掉一切可执行/危险指令（up/down/plugin/
#      script-security/route-up/management/learn-address 等），并强制
#      route-nopull（不许节点接管本机默认路由）+ auth-nocache。
#   3. SOCKS5 只绑 127.0.0.1，不开放任何其他入站网络面。
#   4. 日志只写本机文件；对外联系只有 VPNGate API 与 ip-api（查公开节点 IP
#      的类型，只发节点 IP、不发本机任何信息）这两个功能必需项。
#
# 设置/状态文件（第二步控制台、脚本菜单共用同一套格式，改这里必须同步）：
#   settings.json：{"country": "JP", "port": 17928, "enabled": true}
#     country 大写两位国家码，空字符串 = 不限国家；port = 本地 SOCKS 端口。
#   status.json：{"updated_at": 秒, "state": "up|down|switching|disabled",
#     "country_pref": "JP", "socks_port": 17928,
#     "current_node": {"hostname","ip","country_code","score"} 或 null,
#     "exit": {"ip","country_code","country","isp","residential"} 或 null,
#     "pool_total": 全部节点数,
#     "pool_residential_by_country": {"JP": 12, ...},
#     "last_switch_at": 秒}
import base64
import json
import os
import select
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.request

# --- 可调常量 ---
API_URL = "https://www.vpngate.net/api/iphone/"
IP_API_BATCH_URL = "http://ip-api.com/batch"  # 免费版只有 http；只查公开节点 IP，不发本机信息
# batch 必须显式点名 fields：默认字段集不含 proxy/hosting，缺了这两项住宅判定永远落空
IP_API_FIELDS = "status,query,country,countryCode,isp,org,as,mobile,proxy,hosting"
IP_API_JSON_URL = "http://ip-api.com/json/"
DEFAULT_COUNTRY = "JP"
DEFAULT_PORT = 17928
TYPE_CACHE_TTL = 6 * 3600        # 节点 IP 类型缓存 6 小时
REFRESH_INTERVAL = 900           # 节点列表刷新间隔（秒）
HEALTH_INTERVAL = 60             # 出口健康检查间隔（秒）
HEALTH_FAIL_THRESHOLD = 2        # 连续失败几次才切换（防抖）
SWITCH_COOLDOWN = 300            # 两次切换最小间隔（秒，防抖）
TUNNEL_VERIFY_TIMEOUT = 25       # openvpn 握手精验等待上限（秒）
PRESCREEN_TIMEOUT = 3            # TCP 粗筛单节点超时（秒）
PRESCREEN_WORKERS = 24           # TCP 粗筛并发
SOCKS_CONNECT_TIMEOUT = 15       # SOCKS 出站连接超时（秒）
SO_BINDTODEVICE = 25             # Linux socket 选项：出站绑指定网卡（tun 设备）

BASE_DIR = os.environ.get("VPNGATE_DIR", "/opt/vps-tools/vpngate")
SETTINGS_PATH = os.path.join(BASE_DIR, "settings.json")
STATUS_PATH = os.path.join(BASE_DIR, "status.json")
NODES_CACHE_PATH = os.path.join(BASE_DIR, "nodes-cache.json")
TYPE_CACHE_PATH = os.path.join(BASE_DIR, "ip-types.json")
RUN_OVPN_PATH = os.path.join(BASE_DIR, "current.ovpn")
LOG_PATH = os.path.join(BASE_DIR, "vpngate.log")

_log_lock = threading.Lock()


def log(msg):
    line = "%s %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg)
    with _log_lock:
        try:
            with open(LOG_PATH, "a", encoding="utf-8") as f:
                f.write(line + "\n")
        except OSError:
            pass
        print(line, flush=True)


# --- 设置 ---
def load_settings(path=SETTINGS_PATH):
    """读 settings.json，缺文件/坏 JSON/字段非法一律回退默认值，绝不抛异常。
    返回 {"country": 大写两位码或 "", "port": int, "enabled": bool}。"""
    s = {"country": DEFAULT_COUNTRY, "port": DEFAULT_PORT, "enabled": True}
    try:
        with open(path, encoding="utf-8") as f:
            raw = json.load(f)
    except (OSError, ValueError):
        return s
    if not isinstance(raw, dict):
        return s
    c = raw.get("country", s["country"])
    if isinstance(c, str):
        c = c.strip().upper()
        if c == "" or (len(c) == 2 and c.isalpha()):
            s["country"] = c
    p = raw.get("port", s["port"])
    if isinstance(p, int) and not isinstance(p, bool) and 1 <= p <= 65535:
        s["port"] = p
    if isinstance(raw.get("enabled"), bool):
        s["enabled"] = raw["enabled"]
    return s


# --- VPNGate 列表解析 ---
def parse_vpngate_csv(text):
    """解析 VPNGate iphone API 的类 CSV 文本 -> 节点 dict 列表。
    行格式：*vpn_servers 开头、# 表头、数据行、* 结尾；Operator/Message 可能含
    逗号，所以按固定列位取：IP=1, Score=2, Ping=3, Speed=4, 国家=6, 配置=最后一列。"""
    nodes = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("*") or line.startswith("#"):
            continue
        parts = line.split(",")
        if len(parts) < 15:
            continue
        try:
            score = int(parts[2])
        except ValueError:
            score = 0
        try:
            speed = int(parts[4])
        except ValueError:
            speed = 0
        nodes.append({
            "hostname": parts[0],
            "ip": parts[1],
            "score": score,
            "speed": speed,
            "country_long": parts[5],
            "country_code": parts[6].strip().upper(),
            "config_b64": parts[-1],
        })
    return nodes


def fetch_nodes():
    """只走 HTTPS+验证书拉节点列表；失败抛异常由调用方回退缓存，绝不降级。"""
    ctx = ssl.create_default_context()  # 默认验证书
    req = urllib.request.Request(API_URL, headers={"User-Agent": "vps-tools-vpngate"})
    with urllib.request.urlopen(req, timeout=20, context=ctx) as resp:
        return parse_vpngate_csv(resp.read().decode("utf-8", "replace"))


def save_nodes_cache(nodes, path=NODES_CACHE_PATH):
    try:
        with open(path, "w", encoding="utf-8") as f:
            json.dump(nodes, f)
    except OSError:
        pass


def load_nodes_cache(path=NODES_CACHE_PATH):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, list) else []
    except (OSError, ValueError):
        return []


# --- .ovpn 安全处理 ---
# 可执行/提权类 + 网络劫持类指令：一律剥掉。route/redirect-gateway/dhcp-option
# 虽不执行代码，但能改本机路由/DNS，与 route-nopull 同属「不许节点接管本机网络」。
OVPN_DANGEROUS = {
    "up", "down", "plugin", "script-security", "route-up", "route-pre",
    "ipchange", "client-connect", "client-disconnect", "management",
    "learn-address", "tls-verify", "auth-user-pass-verify", "auth-gen-token",
    "route", "redirect-gateway", "dhcp-option", "push",
    "ifconfig-push", "iroute", "server", "server-bridge",
}
# 我们强制注入的两条：剥掉配置里自带的同名项后统一追加，避免重复/冲突
OVPN_FORCED = ("route-nopull", "auth-nocache")


def sanitize_ovpn(text):
    """过滤 .ovpn 文本：剥危险指令、强制 route-nopull + auth-nocache。
    <ca>/<cert>/<key>/<tls-auth> 等内联块内容逐字保留（块内不是指令）。"""
    out = []
    in_block = False
    for raw in text.splitlines():
        stripped = raw.strip()
        if in_block:
            out.append(raw)
            if stripped.startswith("</"):
                in_block = False
            continue
        if stripped.startswith("<") and not stripped.startswith("</") and stripped.endswith(">"):
            in_block = True
            out.append(raw)
            continue
        if not stripped or stripped.startswith("#") or stripped.startswith(";"):
            continue
        first = stripped.split(None, 1)[0].lower()
        if first in OVPN_DANGEROUS or first in OVPN_FORCED:
            continue
        out.append(raw.rstrip())
    out.append("route-nopull")
    out.append("auth-nocache")
    return "\n".join(out) + "\n"


def decode_ovpn(node):
    """节点 dict -> 净化后的 .ovpn 文本；解码失败返回空串。"""
    try:
        raw = base64.b64decode(node.get("config_b64", "")).decode("utf-8", "replace")
    except Exception:
        return ""
    return sanitize_ovpn(raw)


def ovpn_remote(cfg_text):
    """从 .ovpn 文本取第一个 remote 的 (host, port, proto)；取不到返回 None。"""
    proto = "udp"
    host = port = None
    for raw in cfg_text.splitlines():
        parts = raw.strip().split()
        if not parts:
            continue
        if parts[0] == "proto" and len(parts) >= 2:
            proto = parts[1].lower()
        elif parts[0] == "remote" and len(parts) >= 3:
            host = parts[1]
            try:
                port = int(parts[2])
            except ValueError:
                port = None
            if len(parts) >= 4:
                proto = parts[3].lower()
            break
    if host and port:
        return (host, port, proto)
    return None


# --- 住宅判定（ip-api 类型） ---
def is_residential(typeinfo):
    """住宅 = 明确查到 proxy 与 hosting 都为 False；查不到/缺字段一律不算住宅。"""
    if not isinstance(typeinfo, dict):
        return False
    return typeinfo.get("proxy") is False and typeinfo.get("hosting") is False


def filter_nodes(nodes, types, country):
    """筛住宅 + 国家（country 空 = 不限），按 Score、Speed 从高到低排序。
    types: {ip: ip-api 类型 dict}。返回新列表，不改入参。"""
    out = []
    for n in nodes:
        t = types.get(n.get("ip", ""))
        if not is_residential(t):
            continue
        if country and n.get("country_code", "") != country:
            continue
        out.append(n)
    out.sort(key=lambda n: (n.get("score", 0), n.get("speed", 0)), reverse=True)
    return out


def pool_by_country(nodes, types):
    """统计各国可用住宅节点数：{国家码: 数量}（只数住宅节点）。"""
    counts = {}
    for n in nodes:
        if is_residential(types.get(n.get("ip", ""))):
            cc = n.get("country_code", "") or "??"
            counts[cc] = counts.get(cc, 0) + 1
    return counts


def load_type_cache(path=TYPE_CACHE_PATH):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _type_info_complete(info):
    """缓存里的类型信息可用 = proxy 与 hosting 都明确有值（True/False）。
    早期没带 fields 查回的条目这两项是 None/缺失，必须视为未命中、重新查询，
    不能让坏缓存在 6 小时 TTL 内一直把节点判成非住宅。"""
    return (isinstance(info, dict)
            and info.get("proxy") is not None
            and info.get("hosting") is not None)


def lookup_types(ips, cache):
    """批量查 ip-api 类型，结果写进 cache（带 ts，TTL 6 小时）并返回 {ip: 类型}。
    只发节点 IP 列表，不发本机任何信息；查询失败就用缓存里已有的（哪怕过期）。"""
    now = time.time()
    todo = []
    result = {}
    for ip in ips:
        ent = cache.get(ip)
        if (isinstance(ent, dict) and now - ent.get("ts", 0) < TYPE_CACHE_TTL
                and _type_info_complete(ent.get("info"))):
            result[ip] = ent["info"]
        else:
            todo.append(ip)
    for i in range(0, len(todo), 100):
        batch = todo[i:i + 100]
        try:
            body = json.dumps(
                [{"query": ip, "fields": IP_API_FIELDS} for ip in batch]).encode()
            req = urllib.request.Request(
                IP_API_BATCH_URL, data=body,
                headers={"Content-Type": "application/json", "User-Agent": "vps-tools-vpngate"})
            with urllib.request.urlopen(req, timeout=20) as resp:
                rows = json.loads(resp.read().decode("utf-8", "replace"))
            for row in rows if isinstance(rows, list) else []:
                ip = row.get("query")
                if not ip:
                    continue
                info = {k: row.get(k) for k in
                        ("proxy", "hosting", "mobile", "country", "countryCode", "isp", "org", "as")}
                cache[ip] = {"ts": now, "info": info}
                result[ip] = info
        except Exception as e:
            log("ip-api 批量查询失败（用已有缓存兜底）：%s" % e)
            for ip in batch:
                ent = cache.get(ip)
                if isinstance(ent, dict) and "info" in ent:
                    result[ip] = ent["info"]
    try:
        with open(TYPE_CACHE_PATH, "w", encoding="utf-8") as f:
            json.dump(cache, f)
    except OSError:
        pass
    return result


# --- TCP 粗筛 ---
def tcp_reachable(host, port, timeout=PRESCREEN_TIMEOUT):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def prescreen(candidates):
    """第一层粗筛：TCP 节点做 connect 探活；UDP 节点 connect 测不了，直接放行
    交给第二层 openvpn 握手精验。返回存活节点（保持入参顺序）。"""
    import concurrent.futures
    checks = {}
    todo = []
    for n in candidates:
        cfg = decode_ovpn(n)
        n["_ovpn"] = cfg
        r = ovpn_remote(cfg) if cfg else None
        n["_remote"] = r
        if r and r[2].startswith("tcp"):
            todo.append(n)
        else:
            checks[id(n)] = True  # UDP 或解析不出 remote：不在粗筛淘汰
    if todo:
        with concurrent.futures.ThreadPoolExecutor(max_workers=PRESCREEN_WORKERS) as ex:
            futs = {ex.submit(tcp_reachable, n["_remote"][0], n["_remote"][1]): n for n in todo}
            for fut in futs:
                n = futs[fut]
                try:
                    checks[id(n)] = bool(fut.result())
                except Exception:
                    checks[id(n)] = False
    return [n for n in candidates if checks.get(id(n))]


# --- 隧道管理 ---
def list_tun_devices():
    try:
        return {d for d in os.listdir("/sys/class/net") if d.startswith("tun")}
    except OSError:
        return set()


class Tunnel:
    """一条 openvpn 隧道：启动子进程、等握手完成标记、记录新出现的 tun 设备。"""

    def __init__(self):
        self.proc = None
        self.dev = None
        self.node = None

    def alive(self):
        """子进程是否还活着：proc 对象还在不代表进程还在（退出后对象仍在、
        甚至成僵尸），必须 poll() 问一句才算数。判活一律走这里。"""
        return self.proc is not None and self.proc.poll() is None

    def stop(self):
        if self.proc is not None:
            try:
                self.proc.terminate()
                self.proc.wait(timeout=8)
            except Exception:
                try:
                    self.proc.kill()
                except Exception:
                    pass
            self.proc = None
        self.dev = None
        self.node = None

    def start(self, node):
        """第二层精验 + 拉起：写净化配置 -> 起 openvpn -> 等
        'Initialization Sequence Completed'（真握手完成才算数，超时判死）。"""
        self.stop()
        cfg = node.get("_ovpn") or decode_ovpn(node)
        if not cfg:
            return False
        try:
            with open(RUN_OVPN_PATH, "w", encoding="utf-8") as f:
                f.write(cfg)
            os.chmod(RUN_OVPN_PATH, 0o600)
        except OSError as e:
            log("写当前 .ovpn 失败：%s" % e)
            return False
        before = list_tun_devices()
        try:
            self.proc = subprocess.Popen(
                ["openvpn", "--config", RUN_OVPN_PATH],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, bufsize=1)
        except OSError as e:
            log("启动 openvpn 失败：%s" % e)
            self.proc = None
            return False
        deadline = time.time() + TUNNEL_VERIFY_TIMEOUT
        ok = False
        while time.time() < deadline:
            if self.proc.poll() is not None:
                break
            r, _, _ = select.select([self.proc.stdout], [], [], 1.0)
            if not r:
                continue
            line = self.proc.stdout.readline()
            if not line:
                break
            if "Initialization Sequence Completed" in line:
                ok = True
                break
            if "AUTH_FAILED" in line or "Exiting due to fatal error" in line:
                break
        if not ok:
            log("节点 %s 握手精验未过，淘汰" % node.get("hostname", "?"))
            self.stop()
            return False
        # 找出新建的 tun 设备（openvpn 输出里也可能带 dev 名，目录 diff 更可靠）
        for _ in range(20):
            new = list_tun_devices() - before
            if new:
                self.dev = sorted(new)[0]
                break
            time.sleep(0.25)
        if not self.dev:
            log("节点 %s 握手完成但没找到 tun 设备，淘汰" % node.get("hostname", "?"))
            self.stop()
            return False
        self.node = node
        log("隧道已建立：%s（%s，%s）dev=%s" % (
            node.get("hostname", "?"), node.get("ip", "?"),
            node.get("country_code", "?"), self.dev))
        return True


# --- SOCKS5（只绑 127.0.0.1，出站绑 tun 设备） ---
class SocksServer:
    def __init__(self, get_dev):
        self.get_dev = get_dev  # 回调：当前 tun 设备名或 None
        self.port = None
        self._srv = None
        self._thread = None
        self._stop = threading.Event()

    def start(self, port):
        self.stop()
        self._stop.clear()
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", port))
        srv.listen(128)
        srv.settimeout(1.0)
        self._srv = srv
        self.port = port
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()
        log("SOCKS5 已监听 127.0.0.1:%d" % port)

    def stop(self):
        self._stop.set()
        if self._srv is not None:
            try:
                self._srv.close()
            except OSError:
                pass
            self._srv = None
        self.port = None

    def _accept_loop(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    @staticmethod
    def _readn(conn, n):
        buf = b""
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("eof")
            buf += chunk
        return buf

    def _handle(self, conn):
        remote = None
        try:
            conn.settimeout(30)
            head = self._readn(conn, 2)
            if head[0] != 0x05:
                return
            self._readn(conn, head[1])  # 方法列表，不挑（只回无认证）
            conn.sendall(b"\x05\x00")
            req = self._readn(conn, 4)
            if req[0] != 0x05:
                return
            if req[1] != 0x01:  # 只支持 CONNECT
                conn.sendall(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
                return
            atyp = req[3]
            family = None
            if atyp == 0x01:
                host = socket.inet_ntoa(self._readn(conn, 4))
                family = socket.AF_INET
            elif atyp == 0x03:
                ln = self._readn(conn, 1)[0]
                host = self._readn(conn, ln).decode("utf-8", "replace")
            elif atyp == 0x04:
                host = socket.inet_ntop(socket.AF_INET6, self._readn(conn, 16))
                family = socket.AF_INET6
            else:
                conn.sendall(b"\x05\x08\x00\x01\x00\x00\x00\x00\x00\x00")
                return
            port = int.from_bytes(self._readn(conn, 2), "big")
            dev = self.get_dev()
            if not dev:
                conn.sendall(b"\x05\x04\x00\x01\x00\x00\x00\x00\x00\x00")
                return
            remote = self._connect_remote(host, port, atyp, family, dev)
            conn.settimeout(None)
            conn.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
            self._relay(conn, remote)
        except Exception:
            try:
                conn.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
            except Exception:
                pass
        finally:
            for s in (conn, remote):
                if s is not None:
                    try:
                        s.close()
                    except Exception:
                        pass

    def _connect_remote(self, host, port, atyp, family, dev):
        """建出站连接（绑 tun 设备）。IP 字面量用其地址族直连；域名先解析、
        再按返回顺序逐个地址尝试（出站 socket 必须用解析出的具体地址族，
        未指定地址族建出的 socket 连不出去——cc2 真机实测踩过）。
        任一成功即返回（已恢复阻塞超时语义），全部失败抛异常由外层回 0x05。"""
        if atyp == 0x03:
            targets = [(fam, sockaddr) for fam, _t, _p, _c, sockaddr
                       in socket.getaddrinfo(host, port, 0, socket.SOCK_STREAM)]
        else:
            targets = [(family, (host, port))]
        last_err = None
        for fam, sockaddr in targets:
            s = socket.socket(fam, socket.SOCK_STREAM)
            try:
                s.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, dev.encode() + b"\0")
                s.settimeout(SOCKS_CONNECT_TIMEOUT)
                s.connect(sockaddr)
                s.settimeout(None)
                return s
            except Exception as e:
                last_err = e
                try:
                    s.close()
                except Exception:
                    pass
        raise ConnectionError("出站连接失败（%s:%s）：%s" % (host, port, last_err))

    @staticmethod
    def _relay(a, b):
        socks = [a, b]
        while True:
            try:
                r, _, _ = select.select(socks, [], [], 120)
            except (OSError, ValueError):
                return
            if not r:
                return
            for s in r:
                try:
                    data = s.recv(65536)
                except OSError:
                    return
                if not data:
                    return
                other = b if s is a else a
                try:
                    other.sendall(data)
                except OSError:
                    return


# --- 出口健康检查：绑 tun 设备直连 ip-api 单查，验出口 IP/国家/住宅属性 ---
def http_get_via_device(dev, url, timeout=12):
    """极简 HTTP GET：解析主机 -> 绑 dev 的 socket 直连 80 口 -> 读到 EOF。
    只用于 ip-api 单查（明文小 JSON），不做通用 HTTP 客户端。"""
    host = url.split("://", 1)[1].split("/", 1)[0]
    path = "/" + url.split("://", 1)[1].split("/", 1)[1] if "/" in url.split("://", 1)[1] else "/"
    ip = socket.gethostbyname(host)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, SO_BINDTODEVICE, dev.encode() + b"\0")
        s.settimeout(timeout)
        s.connect((ip, 80))
        s.sendall(("GET %s HTTP/1.0\r\nHost: %s\r\nUser-Agent: vps-tools-vpngate\r\n\r\n"
                   % (path, host)).encode())
        chunks = []
        while True:
            data = s.recv(65536)
            if not data:
                break
            chunks.append(data)
    finally:
        s.close()
    body = b"".join(chunks).split(b"\r\n\r\n", 1)
    return body[1] if len(body) == 2 else b""


def check_exit(dev):
    """经隧道查真实出口：返回 {"ip","country_code","country","isp","residential"}，失败返回 None。"""
    try:
        raw = http_get_via_device(
            dev, IP_API_JSON_URL + "?fields=query,country,countryCode,isp,proxy,hosting")
        row = json.loads(raw.decode("utf-8", "replace"))
    except Exception:
        return None
    ip = row.get("query")
    if not ip:
        return None
    return {
        "ip": ip,
        "country_code": row.get("countryCode", ""),
        "country": row.get("country", ""),
        "isp": row.get("isp", ""),
        "residential": is_residential(row),
    }


def write_status(status):
    tmp = STATUS_PATH + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(status, f, ensure_ascii=False)
        os.replace(tmp, STATUS_PATH)
    except OSError:
        pass


# --- 主循环 ---
class Gateway:
    def __init__(self):
        self.settings = load_settings()
        self.tunnel = Tunnel()
        self.socks = SocksServer(lambda: self.tunnel.dev)
        self.nodes = []
        self.types = {}
        self.type_cache = load_type_cache()
        self.candidates = []
        self.exit_info = None
        self.last_refresh = 0.0
        self.last_switch = 0.0
        self.health_fails = 0
        self.state = "down"

    def refresh_nodes(self):
        try:
            self.nodes = fetch_nodes()
            save_nodes_cache(self.nodes)
            log("节点列表已刷新：%d 个" % len(self.nodes))
        except Exception as e:
            if not self.nodes:
                self.nodes = load_nodes_cache()
            log("拉节点失败（HTTPS 验签口径，用缓存 %d 个）：%s" % (len(self.nodes), e))
        ips = [n["ip"] for n in self.nodes if n.get("ip")]
        self.types = lookup_types(ips, self.type_cache)
        self.candidates = prescreen(
            filter_nodes(self.nodes, self.types, self.settings["country"]))
        self.last_refresh = time.time()
        log("候选（住宅+国家 %s）：%d 个" % (self.settings["country"] or "不限",
                                          len(self.candidates)))

    def rebuild_candidates(self):
        self.candidates = prescreen(
            filter_nodes(self.nodes, self.types, self.settings["country"]))

    def ensure_tunnel(self):
        """从候选里按顺序精验拉起第一条能通的隧道；全灭返回 False。"""
        cur_ip = self.tunnel.node.get("ip") if self.tunnel.node else None
        for n in self.candidates:
            if cur_ip and n.get("ip") == cur_ip and self.tunnel.proc:
                return True
            if self.tunnel.start(n):
                self.last_switch = time.time()
                self.health_fails = 0
                self.exit_info = check_exit(self.tunnel.dev)
                return True
        self.tunnel.stop()
        return False

    def publish_status(self):
        node = self.tunnel.node
        write_status({
            "updated_at": int(time.time()),
            "state": self.state,
            "country_pref": self.settings["country"],
            "socks_port": self.settings["port"],
            "current_node": ({
                "hostname": node.get("hostname"),
                "ip": node.get("ip"),
                "country_code": node.get("country_code"),
                "score": node.get("score"),
            } if node else None),
            "exit": self.exit_info,
            "pool_total": len(self.nodes),
            "pool_residential_by_country": pool_by_country(self.nodes, self.types),
            "last_switch_at": int(self.last_switch),
        })

    def health_once(self):
        """一轮健康检查。失败分两类：
        - 确凿死亡（openvpn 进程已退出、或经隧道完全查不到出口）：立即漂移，
          无视冷却期——冷却只防活节点之间来回抖，不能拿来留着尸体忍着；
        - 活着但不对（出口查得到、但国家不符/不再住宅）：维持原口径，
          连续失败达阈值且过了冷却期才漂移。"""
        dead = False
        if not self.tunnel.alive() or not self.tunnel.dev:
            dead = True
            self.health_fails = HEALTH_FAIL_THRESHOLD
        else:
            info = check_exit(self.tunnel.dev)
            if info is None:
                dead = True
                self.health_fails = HEALTH_FAIL_THRESHOLD
            else:
                self.exit_info = info
                bad = False
                pref = self.settings["country"]
                if pref and info["country_code"] != pref:
                    bad = True
                if not info["residential"]:
                    bad = True
                self.health_fails = self.health_fails + 1 if bad else 0
        if self.health_fails >= HEALTH_FAIL_THRESHOLD:
            if not dead and time.time() - self.last_switch < SWITCH_COOLDOWN and self.tunnel.proc:
                return  # 冷却期内先忍着，不抖（只对「活着但不对」）
            log("健康检查连续失败 %d 次，漂移换节点" % self.health_fails)
            self.state = "switching"
            self.publish_status()
            self.tunnel.stop()
            self.rebuild_candidates()
            if self.ensure_tunnel():
                self.state = "up"
            else:
                self.state = "down"
                self.last_switch = time.time()
            self.publish_status()

    def reload_settings(self):
        new = load_settings()
        if new == self.settings:
            return
        old_port = self.settings["port"]
        old_country = self.settings["country"]
        self.settings = new
        log("设置已变更：country=%s port=%d enabled=%s" % (
            new["country"] or "不限", new["port"], new["enabled"]))
        if new["port"] != old_port and new["enabled"]:
            self.socks.start(new["port"])
        if new["country"] != old_country:
            # 国家偏好变了：当前节点不在新国家就立刻漂移
            cur_cc = self.tunnel.node.get("country_code") if self.tunnel.node else None
            if new["country"] and cur_cc and cur_cc != new["country"]:
                self.tunnel.stop()
                self.rebuild_candidates()
                self.state = "up" if self.ensure_tunnel() else "down"
        self.publish_status()

    def run(self):
        os.makedirs(BASE_DIR, exist_ok=True)
        log("VPNGate 网关启动：country=%s port=%d enabled=%s" % (
            self.settings["country"] or "不限", self.settings["port"],
            self.settings["enabled"]))
        last_health = 0.0
        while True:
            try:
                self.reload_settings()
                if not self.settings["enabled"]:
                    if self.tunnel.proc:
                        self.tunnel.stop()
                    self.socks.stop()
                    self.state = "disabled"
                    self.publish_status()
                    time.sleep(10)
                    continue
                if self.socks.port != self.settings["port"]:
                    self.socks.start(self.settings["port"])
                if time.time() - self.last_refresh > REFRESH_INTERVAL:
                    self.refresh_nodes()
                if not self.tunnel.alive():
                    if self.tunnel.proc:
                        # 进程已退出但对象还在：先 stop 回收清理（顺带收僵尸），再重建
                        self.tunnel.stop()
                    self.state = "up" if self.ensure_tunnel() else "down"
                    self.publish_status()
                elif time.time() - last_health > HEALTH_INTERVAL:
                    last_health = time.time()
                    self.health_once()
                    self.publish_status()
            except Exception as e:  # 主循环不许死：单轮异常记日志后继续
                log("主循环异常（继续运行）：%r" % e)
            time.sleep(5)


def main():
    gw = Gateway()

    def _sigterm(_sig, _frm):
        gw.tunnel.stop()
        gw.socks.stop()
        sys.exit(0)

    signal.signal(signal.SIGTERM, _sigterm)
    signal.signal(signal.SIGINT, _sigterm)
    gw.run()


if __name__ == "__main__":
    main()
