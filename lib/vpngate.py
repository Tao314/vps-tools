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
#      的类型，只发节点 IP、不发本机任何信息）这两个功能必需项；配置了
#      proxycheck Key 时再加第三个：proxycheck.io 风险分 API（只走 HTTPS
#      验签、只发候选节点 IP；Key 只从数据目录 proxycheck.key 热读，
#      绝不进日志/status/控制台）。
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
#     "pool_refreshed_at": 上次候选池刷新完成时间（秒，未刷新过为 0）,
#     "pool_next_refresh_at": 按刷新间隔推算的下次刷新时间（秒，未刷新过为 0）,
#     "pool_ranking": 扁平榜单（全部国家一张表）：偏好国家在前、其余按
#       国家码序，国家内按本地实测延迟升序；每国上限 20、总量上限 100。
#       条目 {rank, hostname, ip, country_code, isp, score, speed, clean,
#       tier, latency_ms, loss_pct[, current][, ext_fraud, ext_clean]}：
#       score/speed 为 VPNGate 官方分/官方标称带宽（bps，非本地实测），
#       latency_ms/loss_pct 为本地实测（ICMP ping 10 次平均，ICMP 不通
#       回退 TCP 连 OpenVPN 端口计时），current 标记当前出口节点；
#       当前节点已掉出候选池（隧道还活着）时强制补入一行标 current
#       （不受每国/总量上限挤出），属性取连接时保存的节点元数据，
#       没测过的值（延迟/丢包/清洁度）置 null、前端显「—」；
#       ext_fraud/ext_clean 仅在配置了 proxycheck Key 时出现（风险分
#       0-100 与其清洁分 = 100 - risk，查不到/失败为 null），未配置时
#       条目不带这两个键（与未接 proxycheck 前逐字节一致）,
#     "last_switch_at": 秒}
#   refresh.request：控制台 -> 守护进程的一次性信号文件（空文件），出现在
#     数据目录即触发一次手动刷新（走定时刷新同一条路径），处理完删除。
#   switch.request：控制台 -> 守护进程的一次性信号文件（内容 = 目标节点
#     IP 一行），出现在数据目录即触发一次手动切换（handle_switch_request），
#     处理完删除。手动节点驻留：不改 country_pref，健康检查对驻留节点
#     豁免「出口国家须等于偏好」一条（其余失败口径不变）；节点被记坏
#     名单、国家偏好变更或手动切换失败回落后驻留自动解除。
#   bad_nodes.json：隧道级假活坏名单 {ip: {"ts": 秒, "reason": str}}，
#     冷却 30 分钟，冷却期内不进候选池，到期自动释放。
#   proxycheck.key：proxycheck.io 凭据（0600，单行纯文本：只有 API
#     Key），网页控制台写入，守护进程每轮刷新热读；文件缺失/为空 =
#     功能关闭。绝不进 state/settings.json/仓库。
#   proxycheck_cache.json：风险分缓存 {ip: {"fraud_score": int,
#     "checked_at": 秒}}，TTL 7 天；每轮刷新新查上限 10 个 IP
#     （免费档每天 1000 次，宁慢勿爆）。
#   us_retained.json：美国节点跨轮保留表 {ip: 节点全量参数}（hostname/
#     ip/score/ping/speed/国家/config_b64，重连所需参数齐备）。美国
#     专属通道（用户 2026-12-10 拍板）：US 候选不因纸面不合格（非住宅
#     标记/本地清洁度 <50）被直接剔除，改走独立隧道实连验证（出口
#     验为 US 才入池，每轮上限 US_VERIFY_PER_REFRESH 个，超出的顺延
#     下一轮）；已入池的 US 节点写入本表，后续轮次官方清单不再返回
#     时并入候选复检，活着继续留在榜里；探活死、proxycheck risk
#     >= 50（对 US 不豁免）或实连复验失败才移除并清掉保留记录。
import base64
import json
import os
import re
import select
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

# --- 可调常量 ---
API_URL = "https://www.vpngate.net/api/iphone/"
IP_API_BATCH_URL = "http://ip-api.com/batch"  # 免费版只有 http；只查公开节点 IP，不发本机信息
# batch 必须显式点名 fields：默认字段集不含 proxy/hosting，缺了这两项住宅判定永远落空
IP_API_FIELDS = "status,query,country,countryCode,isp,org,as,asname,mobile,proxy,hosting"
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
# --- 本地实测探活（每次池刷新对住宅候选全量执行） ---
PING_COUNT = 10                  # 每节点 ICMP 次数，延迟取 10 次平均
PING_INTERVAL = "0.2"            # ping 发包间隔（秒，-i 参数）
PING_REPLY_WAIT = "1"            # ping 单包等待上限（秒，-W 参数）
PING_NODE_TIMEOUT = 10           # 单节点 ping 子进程总超时（秒）
PROBE_WORKERS = 10               # 探活并发（线程池）
TCP_PROBE_ATTEMPTS = 3           # ICMP 不通时 TCP 回退连接次数
TCP_PROBE_TIMEOUT = 2            # TCP 回退单次连接超时（秒）
BAD_NODE_COOLDOWN = 1800         # 隧道级假活坏名单冷却（秒，30 分钟）
RANK_PER_COUNTRY = 20            # 榜单每国上限（防 status 膨胀）
RANK_TOTAL = 100                 # 榜单总量上限
# --- proxycheck.io 外部风险分（可选，配了 Key 才开；口径见文件头） ---
# 端点格式按 proxycheck.io v2：GET https://proxycheck.io/v2/<ip>
# ?key=<key>&risk=1，响应 JSON 以 IP 为键：{"status": "ok",
# "<ip>": {"risk": 66, ...}}，risk 为 0-100 整数（偏重近期攻击记录）；
# ext_fraud 取 risk、ext_clean = 100 - risk。
PROXYCHECK_API_BASE = "https://proxycheck.io/v2/"
PROXYCHECK_CACHE_TTL = 7 * 24 * 3600  # 风险分缓存 7 天
PROXYCHECK_MAX_NEW_PER_REFRESH = 10   # 每轮刷新新查上限（防爆配额；免费档每天 1000 次）
PROXYCHECK_TIMEOUT = 5                # 单查超时（秒，短超时 fail-open）
PROXYCHECK_FRAUD_FILTER = 50          # 新鲜外部分 risk >= 此值按高风险过滤
# --- 美国节点专属通道（用户 2026-12-10 拍板，口径见文件头） ---
US_VERIFY_PER_REFRESH = 3        # 纸面不合格 US 候选每轮实连验证上限（防刷新轮被拖长）

BASE_DIR = os.environ.get("VPNGATE_DIR", "/opt/vps-tools/vpngate")
SETTINGS_PATH = os.path.join(BASE_DIR, "settings.json")
STATUS_PATH = os.path.join(BASE_DIR, "status.json")
NODES_CACHE_PATH = os.path.join(BASE_DIR, "nodes-cache.json")
TYPE_CACHE_PATH = os.path.join(BASE_DIR, "ip-types.json")
RUN_OVPN_PATH = os.path.join(BASE_DIR, "current.ovpn")
LOG_PATH = os.path.join(BASE_DIR, "vpngate.log")
REFRESH_REQUEST_PATH = os.path.join(BASE_DIR, "refresh.request")
SWITCH_REQUEST_PATH = os.path.join(BASE_DIR, "switch.request")
BAD_NODES_PATH = os.path.join(BASE_DIR, "bad_nodes.json")
PROXYCHECK_KEY_PATH = os.path.join(BASE_DIR, "proxycheck.key")
PROXYCHECK_CACHE_PATH = os.path.join(BASE_DIR, "proxycheck_cache.json")
RETAINED_US_PATH = os.path.join(BASE_DIR, "us_retained.json")
VERIFY_OVPN_PATH = os.path.join(BASE_DIR, "verify.ovpn")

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
            ping = int(parts[3])
        except ValueError:
            ping = None  # API 给不出延迟时是「-」之类，存 None，榜单里就不带
        try:
            speed = int(parts[4])
        except ValueError:
            speed = 0
        nodes.append({
            "hostname": parts[0],
            "ip": parts[1],
            "score": score,
            "ping": ping,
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


# --- 清洁度评分（多信号合成，口径仿 vpngate-clean-mihomo：clean = 100 - risk） ---
# 信号只用 ip-api 已查到的数据（proxy/hosting/mobile/isp/org/as/asname）：
#   proxy/hosting 为 True 各重扣 60（这两类在候选池里已被 is_residential 硬
#   过滤掉，重扣主要对未过滤的全量节点与评分口径本身有意义）；
#   isp/org/as/asname 任一命中机房/云/VPN/服务器类关键词扣 25（只扣一次）；
#   mobile 为 True 加 10（运营商移动网络，最像真实住宅用户）。
# 结果钳在 0-100；分档：>=80「干净」/ 50-79「中等」/ <50「高风险」。
CLEAN_PENALTY_PROXY = 60
CLEAN_PENALTY_HOSTING = 60
CLEAN_PENALTY_KEYWORD = 25
CLEAN_BONUS_MOBILE = 10
CLEAN_TIER_CLEAN = 80
CLEAN_TIER_MEDIUM = 50
CLEAN_BAD_KEYWORDS = (
    "hosting", "cloud", "vpn", "proxy", "datacenter", "data center",
    "data centre", "vps", "server", "dedicated", "colocation",
    "ovh", "digitalocean", "linode", "vultr", "hetzner", "leaseweb",
    "choopa", "m247", "akamai", "amazon", "google", "microsoft",
    "oracle", "alibaba", "tencent",
)


def clean_score(typeinfo):
    """节点清洁度 0-100（纯函数，只看 ip-api 类型信息 dict）。
    非 dict（查无信息）记 0 分——未知不冒充干净。"""
    if not isinstance(typeinfo, dict):
        return 0
    score = 100
    if typeinfo.get("proxy") is True:
        score -= CLEAN_PENALTY_PROXY
    if typeinfo.get("hosting") is True:
        score -= CLEAN_PENALTY_HOSTING
    text = " ".join(str(typeinfo.get(k) or "")
                    for k in ("isp", "org", "asname", "as")).lower()
    if any(k in text for k in CLEAN_BAD_KEYWORDS):
        score -= CLEAN_PENALTY_KEYWORD
    if typeinfo.get("mobile") is True:
        score += CLEAN_BONUS_MOBILE
    return max(0, min(100, score))


def clean_tier(score):
    """清洁分分档（阈值含下限）：>=80 干净 / 50-79 中等 / <50 高风险。"""
    if score >= CLEAN_TIER_CLEAN:
        return "干净"
    if score >= CLEAN_TIER_MEDIUM:
        return "中等"
    return "高风险"


def candidate_order(nodes, types):
    """国家内统一排序（2026-12-09 新口径，取代清洁分优先）：本地实测延迟
    latency_ms 升序 -> 清洁分降序 -> 官方 Score 降序；未实测（latency_ms
    缺失/非法）的排最后。filter_nodes（守护进程在偏好国家内的实际选路
    顺序）与 pool_ranking（控制台展示）共用这一处，展示即选路。"""
    def key(n):
        lat = n.get("latency_ms")
        if not isinstance(lat, (int, float)) or isinstance(lat, bool):
            lat = float("inf")
        return (lat, -clean_score(types.get(n.get("ip", ""))),
                -n.get("score", 0))
    return sorted(nodes, key=key)


def filter_nodes(nodes, types, country):
    """筛住宅 + 国家（country 空 = 不限），按 candidate_order 排序。
    types: {ip: ip-api 类型 dict}。返回新列表，不改入参。"""
    out = []
    for n in nodes:
        t = types.get(n.get("ip", ""))
        if not is_residential(t):
            continue
        if country and n.get("country_code", "") != country:
            continue
        out.append(n)
    return candidate_order(out, types)


def pool_by_country(nodes, types):
    """统计各国可用住宅节点数：{国家码: 数量}（只数住宅节点）。"""
    counts = {}
    for n in nodes:
        if is_residential(types.get(n.get("ip", ""))):
            cc = n.get("country_code", "") or "??"
            counts[cc] = counts.get(cc, 0) + 1
    return counts


def _current_entry(node, types):
    """当前节点补入榜单用的条目（节点已掉出候选池、隧道还活着时）：
    属性取连接时保存在隧道对象上的节点元数据（hostname/ip/国家/官方
    score、speed）；实测延迟/丢包取该节点对象上最近一次探活值，
    没有置 None；清洁度只在有类型信息时计算、没有置 None——没测过
    的一律 None（前端显「—」），不冒充测得值。"""
    ip = node.get("ip", "")
    t = types.get(ip)
    have_type = isinstance(t, dict) and bool(t)
    clean = clean_score(t) if have_type else None
    lat = node.get("latency_ms")
    if not isinstance(lat, (int, float)) or isinstance(lat, bool):
        lat = None
    loss = node.get("loss_pct")
    if not isinstance(loss, (int, float)) or isinstance(loss, bool):
        loss = None
    e = {
        "rank": 0,
        "hostname": node.get("hostname", ""),
        "ip": ip,
        "country_code": node.get("country_code", ""),
        "isp": (t.get("isp") or t.get("org") or "") if have_type else "",
        "score": node.get("score", 0),
        "speed": node.get("speed", 0),
        "clean": clean,
        "tier": clean_tier(clean) if clean is not None else None,
        "latency_ms": lat,
        "loss_pct": loss,
        "current": True,
    }
    if "ext_fraud" in node:
        e["ext_fraud"] = node.get("ext_fraud")
        e["ext_clean"] = node.get("ext_clean")
    if node.get("_us_verified") or node.get("_from_retained"):
        e["us_exception"] = True
    return e


def _entry_order_key(e):
    """榜单条目自身的排序键（与 candidate_order 同口径：实测延迟升序
    -> 清洁分降序 -> 官方 Score 降序；缺失值沉底）。补入行组内定位用。"""
    lat = e.get("latency_ms")
    if not isinstance(lat, (int, float)) or isinstance(lat, bool):
        lat = float("inf")
    clean = e.get("clean")
    if not isinstance(clean, int) or isinstance(clean, bool):
        clean = -1
    return (lat, -clean, -(e.get("score") or 0))


def _insert_current_entry(out, entry, pref):
    """把当前节点补入条目插进扁平榜单：位置在其国家分组内（分组顺序
    与主构建一致：偏好国在前、其余国家码升序）；无实测延迟时置该组
    首位，有值时按 _entry_order_key 在组内定位；整组不在榜时在分组
    序应处的位置新建组。rank 由调用方插入后统一重排。"""
    cc = entry.get("country_code") or "??"

    def gkey(code):
        return (code != pref, code)

    start = end = None
    for i, e in enumerate(out):
        if (e.get("country_code") or "??") == cc:
            if start is None:
                start = i
            end = i + 1
    if start is None:
        pos = len(out)
        for i, e in enumerate(out):
            if gkey(e.get("country_code") or "??") > gkey(cc):
                pos = i
                break
        out.insert(pos, entry)
        return out
    if entry.get("latency_ms") is None:
        out.insert(start, entry)
        return out
    key = _entry_order_key(entry)
    pos = end
    for i in range(start, end):
        if _entry_order_key(out[i]) > key:
            pos = i
            break
    out.insert(pos, entry)
    return out


def pool_ranking(pool, types, current_ip=None, pref_country="",
                 current_node=None):
    """扁平榜单（全部国家一张表）：偏好国家在前、其余按国家码升序；
    国家内按 candidate_order（实测延迟升序，与偏好国家内的实际选路
    同一口径——偏好国家第一名即待选节点）。每国上限 RANK_PER_COUNTRY、
    总量上限 RANK_TOTAL。每条 {rank, hostname, ip, country_code, isp,
    score, speed, clean, tier, latency_ms, loss_pct}，当前出口节点带
    current=True。score/speed 是 VPNGate 官方分/官方标称带宽（bps，
    非本地实测）；latency_ms/loss_pct 是本地实测。节点带 ext_fraud 键
    时（= 已接 proxycheck）条目再加 ext_fraud/ext_clean 两键；未接时
    不加（关闭态零变化）。外部分只作过滤与展示，不进排序键。经美国
    专属通道入榜（实连验证通过）或跨轮保留并入的条目带内部标记
    us_exception=True（前端不依赖，仅供排查）。条目格式
    改这里必须同步控制台（lib/vpngate_console.py 总览节点池卡）。
    current_node（隧道对象上的当前节点 dict）给出且其 IP 不在榜内时
    ——节点已掉出候选池但隧道还活着——强制补入一行标 current（见
    _current_entry / _insert_current_entry），补入发生在每国/总量
    上限裁剪之后，不被上限挤出，rank 插入后统一重排。"""
    groups = {}
    for n in pool:
        groups.setdefault(n.get("country_code", "") or "??", []).append(n)
    pref = (pref_country or "").strip().upper()
    out = []
    for cc in sorted(groups, key=lambda c: (c != pref, c)):
        for n in candidate_order(groups[cc], types)[:RANK_PER_COUNTRY]:
            t = types.get(n.get("ip", "")) or {}
            clean = clean_score(t)
            e = {
                "rank": len(out) + 1,
                "hostname": n.get("hostname", ""),
                "ip": n.get("ip", ""),
                "country_code": n.get("country_code", ""),
                "isp": t.get("isp") or t.get("org") or "",
                "score": n.get("score", 0),
                "speed": n.get("speed", 0),
                "clean": clean,
                "tier": clean_tier(clean),
                "latency_ms": n.get("latency_ms"),
                "loss_pct": n.get("loss_pct"),
            }
            if "ext_fraud" in n:
                e["ext_fraud"] = n.get("ext_fraud")
                e["ext_clean"] = n.get("ext_clean")
            if n.get("_us_verified") or n.get("_from_retained"):
                e["us_exception"] = True
            if current_ip and n.get("ip") == current_ip:
                e["current"] = True
            out.append(e)
            if len(out) >= RANK_TOTAL:
                break
        if len(out) >= RANK_TOTAL:
            break
    if current_ip and current_node and current_node.get("ip") == current_ip \
            and not any(e.get("ip") == current_ip for e in out):
        _insert_current_entry(out, _current_entry(current_node, types), pref)
        for i, e in enumerate(out):
            e["rank"] = i + 1
    return out


# --- 隧道级假活坏名单（bad_nodes.json，冷却 BAD_NODE_COOLDOWN 秒） ---
def load_bad_nodes(path=BAD_NODES_PATH, now=None):
    """读坏名单 -> {ip: {"ts","reason"}}；已过冷却期的条目读时即剔除
    （到期自动释放）。文件缺失/损坏一律返回空 dict，绝不抛异常。"""
    now = time.time() if now is None else now
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}
    out = {}
    for ip, ent in data.items():
        if (isinstance(ent, dict)
                and isinstance(ent.get("ts"), (int, float))
                and now - ent["ts"] < BAD_NODE_COOLDOWN):
            out[ip] = {"ts": ent["ts"], "reason": str(ent.get("reason", ""))}
    return out


def save_bad_nodes(bad, path=BAD_NODES_PATH):
    tmp = path + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(bad, f, ensure_ascii=False)
        os.replace(tmp, path)
    except OSError:
        pass


def is_bad_node(bad, ip, now=None):
    """ip 是否在坏名单冷却期内。"""
    ent = (bad or {}).get(ip)
    if not isinstance(ent, dict) or not isinstance(ent.get("ts"), (int, float)):
        return False
    now = time.time() if now is None else now
    return now - ent["ts"] < BAD_NODE_COOLDOWN


# --- 美国节点跨轮保留（us_retained.json） ---
RETAINED_NODE_FIELDS = ("hostname", "ip", "score", "ping", "speed",
                        "country_long", "country_code", "config_b64")


def retained_record(node):
    """节点 dict -> 保留记录：只留重检与重连所需的全量参数（解析
    字段），运行时键（实测延迟/ext 分/内部标记）一律不带。"""
    return {k: node.get(k) for k in RETAINED_NODE_FIELDS}


def load_retained_us(path=RETAINED_US_PATH):
    """读美国保留表 -> {ip: 记录}；文件缺失/损坏/条目非法（键与 ip
    不符、非 US、缺 config）一律丢弃对应条目，绝不抛异常。"""
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}
    out = {}
    for ip, rec in data.items():
        if (isinstance(rec, dict) and rec.get("ip") == ip
                and rec.get("country_code") == "US"
                and isinstance(rec.get("config_b64"), str)
                and rec.get("config_b64")):
            out[ip] = retained_record(rec)
    return out


def save_retained_us(retained, path=RETAINED_US_PATH):
    tmp = path + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(retained, f, ensure_ascii=False)
        os.replace(tmp, path)
    except OSError:
        pass


# --- proxycheck.io 外部风险分（可选增强；无 Key 整体关闭、行为零变化） ---
def load_proxycheck_key(path=None):
    """热读 proxycheck.key -> Key 字符串；文件缺失/为空一律返回 None
    （功能关闭）。文件格式：单行纯文本，只有 API Key（0600，网页控制台
    或脚本侧写入）。Key 绝不进日志——本函数与调用方都不打印返回值。"""
    path = PROXYCHECK_KEY_PATH if path is None else path
    try:
        with open(path, encoding="utf-8") as f:
            lines = [ln.strip() for ln in f.read().splitlines()]
    except OSError:
        return None
    lines = [ln for ln in lines if ln]
    if not lines:
        return None
    return lines[0]


def proxycheck_parse(data, ip):
    """解析 v2 响应 JSON -> {"fraud_score": int}；格式不符/status 非 ok/
    risk 缺失/非整数/越界一律 None（fail-open 的一半：查不到当没查）。
    响应以 IP 为键：data["<ip>"]["risk"]（0-100 整数）；同时容忍
    risk_score 字段（有 risk 优先取 risk）。"""
    if not isinstance(data, dict):
        return None
    if data.get("status") != "ok":
        return None
    ent = data.get(ip)
    if not isinstance(ent, dict):
        return None
    score = ent.get("risk")
    if score is None:
        score = ent.get("risk_score")
    if isinstance(score, bool) or not isinstance(score, int):
        return None
    if not 0 <= score <= 100:
        return None
    return {"fraud_score": score}


def proxycheck_query(ip, key, timeout=None):
    """查一个 IP 的风险分（HTTPS 验签、短超时）；任何失败返回 None，
    绝不抛异常、绝不阻塞太久（fail-open）。URL 含 Key，绝不写日志。"""
    timeout = PROXYCHECK_TIMEOUT if timeout is None else timeout
    url = (PROXYCHECK_API_BASE
           + urllib.parse.quote(ip, safe="")
           + "?" + urllib.parse.urlencode({"key": key, "risk": 1}))
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "vps-tools"})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            data = json.loads(resp.read().decode("utf-8", "replace"))
    except Exception:
        return None
    return proxycheck_parse(data, ip)


def load_proxycheck_cache(path=None):
    """读风险分缓存 -> {ip: {"fraud_score","checked_at"}}；
    文件缺失/损坏/条目非法一律丢弃对应条目，绝不抛异常。"""
    path = PROXYCHECK_CACHE_PATH if path is None else path
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}
    out = {}
    for ip, ent in data.items():
        if (isinstance(ent, dict)
                and isinstance(ent.get("fraud_score"), int)
                and not isinstance(ent.get("fraud_score"), bool)
                and isinstance(ent.get("checked_at"), (int, float))):
            out[ip] = {"fraud_score": ent["fraud_score"],
                       "checked_at": ent["checked_at"]}
    return out


def save_proxycheck_cache(cache, path=None):
    path = PROXYCHECK_CACHE_PATH if path is None else path
    tmp = path + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(cache, f, ensure_ascii=False)
        os.replace(tmp, path)
    except OSError:
        pass


def enrich_proxycheck(nodes, key, cache, now=None, query_fn=None,
                      cache_path=None):
    """给榜单候选补查外部风险分，把 ext_fraud/ext_clean 写回节点 dict。
    缓存新鲜（< TTL）的直接用、不耗配额；过期/未查的才真查，每轮新查
    上限 PROXYCHECK_MAX_NEW_PER_REFRESH（按尝试计，宁慢勿爆）；查询
    失败/超预算一律置 null（fail-open，不阻塞刷新与选路）。有新结果时
    落盘缓存。返回本轮新查次数。"""
    now = time.time() if now is None else now
    qf = proxycheck_query if query_fn is None else query_fn
    budget = PROXYCHECK_MAX_NEW_PER_REFRESH
    queried = 0
    dirty = False
    for n in nodes:
        ip = n.get("ip", "")
        ent = (cache or {}).get(ip)
        if (isinstance(ent, dict)
                and now - ent.get("checked_at", 0) < PROXYCHECK_CACHE_TTL):
            n["ext_fraud"] = ent["fraud_score"]
            n["ext_clean"] = 100 - ent["fraud_score"]
            continue
        res = None
        if budget > 0:
            budget -= 1
            queried += 1
            res = qf(ip, key)
        if res is not None:
            cache[ip] = {"fraud_score": res["fraud_score"],
                         "checked_at": now}
            dirty = True
            n["ext_fraud"] = res["fraud_score"]
            n["ext_clean"] = 100 - res["fraud_score"]
        else:
            n["ext_fraud"] = None
            n["ext_clean"] = None
    if dirty:
        save_proxycheck_cache(cache, cache_path)
    return queried


def ext_fraud_blocked(node):
    """节点是否因新鲜外部风险分被过滤：ext_fraud >= 阈值（与本地清洁度
    高风险档同等对待）。ext 分缺失/为 null（没配 Key、没查到、查询
    失败）一律不拦——fail-open。"""
    f = (node or {}).get("ext_fraud")
    return (isinstance(f, int) and not isinstance(f, bool)
            and f >= PROXYCHECK_FRAUD_FILTER)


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
                        ("proxy", "hosting", "mobile", "country", "countryCode", "isp", "org", "as", "asname")}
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


# --- 本地实测探活（延迟实测 + 假活第一层过滤） ---
def parse_ping_output(text, sent):
    """解析 ping 输出 -> (avg_ms 或 None, loss_pct, received)。
    avg 取逐包 time= 的算术平均（10 次平均口径；逐包行缺失时退到 rtt
    汇总行的 avg）；丢包率按 transmitted/received 汇总行算，汇总行
    缺失时按逐包行数估。纯函数，不执行任何命令。"""
    text = text or ""
    times = []
    for m in re.finditer(r"time[=<]([0-9.]+)\s*ms", text):
        try:
            times.append(float(m.group(1)))
        except ValueError:
            pass
    transmitted, received = sent, len(times)
    m2 = re.search(r"(\d+)\s+packets transmitted,\s+(\d+)\s+(?:packets\s+)?received",
                   text)
    if m2:
        transmitted, received = int(m2.group(1)), int(m2.group(2))
    if transmitted <= 0:
        transmitted = sent
    loss = (100.0 * (transmitted - received) / transmitted
            if transmitted else 100.0)
    if times:
        avg = round(sum(times) / len(times), 1)
    elif received > 0:
        m3 = re.search(r"(?:rtt|round-trip)[^=]*=\s*[0-9.]+/([0-9.]+)/", text)
        avg = round(float(m3.group(1)), 1) if m3 else None
    else:
        avg = None
    return avg, round(loss, 1), received


def run_ping(ip):
    """对节点 IP 发 PING_COUNT 次 ICMP，返回 ping 原始输出；
    二进制缺失/超时/异常一律返回空串（由解析层判探活失败）。"""
    try:
        r = subprocess.run(
            ["ping", "-c", str(PING_COUNT), "-i", PING_INTERVAL,
             "-W", PING_REPLY_WAIT, ip],
            capture_output=True, text=True, timeout=PING_NODE_TIMEOUT)
        return r.stdout or ""
    except Exception:
        return ""


def run_tcp(host, port):
    """TCP 回退探活：连 OpenVPN 端口 TCP_PROBE_ATTEMPTS 次计时，
    返回 (成功次平均毫秒 或 None, loss_pct, 成功次数)。"""
    ok_times = []
    for _ in range(TCP_PROBE_ATTEMPTS):
        t0 = time.time()
        try:
            with socket.create_connection((host, port), timeout=TCP_PROBE_TIMEOUT):
                ok_times.append((time.time() - t0) * 1000.0)
        except OSError:
            pass
    if not ok_times:
        return None, 100.0, 0
    loss = 100.0 * (TCP_PROBE_ATTEMPTS - len(ok_times)) / TCP_PROBE_ATTEMPTS
    return round(sum(ok_times) / len(ok_times), 1), round(loss, 1), len(ok_times)


def measure_latency(node):
    """本地实测一个节点 -> {"latency_ms","loss_pct"}；探活失败返回 None。
    先 ICMP ping 10 次取平均；ICMP 一个包都回不来（全丢/被屏蔽）才
    回退 TCP 连其 OpenVPN 端口计时。"""
    avg, loss, received = parse_ping_output(run_ping(node.get("ip", "")),
                                            PING_COUNT)
    if received > 0 and avg is not None:
        return {"latency_ms": avg, "loss_pct": loss}
    remote = node.get("_remote")
    if not remote:
        remote = ovpn_remote(node.get("_ovpn") or decode_ovpn(node))
    if remote:
        avg, loss, ok = run_tcp(remote[0], remote[1])
        if ok > 0 and avg is not None:
            return {"latency_ms": avg, "loss_pct": loss}
    return None


def probe_latencies(nodes):
    """并发实测（线程池 PROBE_WORKERS）：把 latency_ms/loss_pct 写回
    节点 dict，返回探活通过的节点（保持入参顺序）；全无响应且 TCP
    也不通的节点被剔除（假活第一层过滤，不进候选也不进榜单）。"""
    import concurrent.futures
    if not nodes:
        return []
    alive = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=PROBE_WORKERS) as ex:
        futs = {ex.submit(measure_latency, n): n for n in nodes}
        for fut in futs:
            n = futs[fut]
            try:
                res = fut.result()
            except Exception:
                res = None
            if res:
                n["latency_ms"] = res["latency_ms"]
                n["loss_pct"] = res["loss_pct"]
                alive[id(n)] = True
    return [n for n in nodes if alive.get(id(n))]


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

    def start(self, node, cfg_path=None):
        """第二层精验 + 拉起：写净化配置 -> 起 openvpn -> 等
        'Initialization Sequence Completed'（真握手完成才算数，超时判死）。
        cfg_path 缺省写 current.ovpn（主隧道）；实连验证传独立路径，
        不覆盖主隧道的配置文件。"""
        self.stop()
        cfg = node.get("_ovpn") or decode_ovpn(node)
        if not cfg:
            return False
        path = cfg_path or RUN_OVPN_PATH
        try:
            with open(path, "w", encoding="utf-8") as f:
                f.write(cfg)
            os.chmod(path, 0o600)
        except OSError as e:
            log("写 .ovpn 失败：%s" % e)
            return False
        before = list_tun_devices()
        try:
            self.proc = subprocess.Popen(
                ["openvpn", "--config", path],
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


def verify_us_tunnel(node):
    """美国纸面不合格候选的独立实连验证：用一次性 Tunnel（独立配置
    文件 verify.ovpn，不动主隧道与其 current.ovpn）拉起 -> 出口校验
    （连查两次防 ip-api 瞬时抖动，与 _try_node 同口径）-> 拆隧道。
    出口查得到且国家为 US 才算通过，返回出口信息；握手/出口/国家
    任一不过返回 None（调用方按假活口径记坏名单）。"""
    t = Tunnel()
    if not t.start(node, cfg_path=VERIFY_OVPN_PATH):
        return None
    try:
        info = check_exit(t.dev)
        if info is None:
            info = check_exit(t.dev)
    finally:
        t.stop()
    if info is None or info.get("country_code") != "US":
        return None
    return info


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
        self.pool = []       # 全部国家探活通过的候选（榜单与选路的共同来源）
        self.candidates = []  # 偏好国家内的候选（pool 的子集，按延迟序）
        self.bad = load_bad_nodes(BAD_NODES_PATH)
        self.retained_us = load_retained_us(RETAINED_US_PATH)
        self.pc_cache = load_proxycheck_cache(PROXYCHECK_CACHE_PATH)
        self.exit_info = None
        self.manual_ip = None  # 手动切换指定的驻留节点 IP（None = 自动选择）
        self.last_refresh = 0.0
        self.last_switch = 0.0
        self.health_fails = 0
        self.state = "down"

    def mark_bad(self, ip, reason):
        """把节点记入持久化坏名单（隧道级假活）：落盘 bad_nodes.json、
        立即从池/候选剔除；冷却 BAD_NODE_COOLDOWN 秒内不再入选，
        到期由 load/is_bad_node 口径自动释放。"""
        if not ip:
            return
        if ip == self.manual_ip:
            self.manual_ip = None  # 驻留节点被判坏：驻留自动解除
        self.bad[ip] = {"ts": time.time(), "reason": reason}
        save_bad_nodes(self.bad, BAD_NODES_PATH)
        retained = getattr(self, "retained_us", None)
        if retained is not None and ip in retained:
            # 判坏的节点同步清掉美国保留记录：冷却期内不许靠保留表复活
            del retained[ip]
            save_retained_us(retained, RETAINED_US_PATH)
        self.pool = [n for n in self.pool if n.get("ip") != ip]
        self.candidates = [n for n in self.candidates if n.get("ip") != ip]
        log("节点 %s 记入坏名单（冷却 %d 分钟）：%s"
            % (ip, BAD_NODE_COOLDOWN // 60, reason))

    def refresh_nodes(self):
        try:
            self.nodes = fetch_nodes()
            save_nodes_cache(self.nodes)
            log("节点列表已刷新：%d 个" % len(self.nodes))
        except Exception as e:
            if not self.nodes:
                self.nodes = load_nodes_cache()
            log("拉节点失败（HTTPS 验签口径，用缓存 %d 个）：%s" % (len(self.nodes), e))
        # 跨轮保留的美国节点并入本轮工作集：官方清单已返回同一节点
        # 时以官方数据为准（不并入、不重复出现两行），没返回才用保留
        # 记录补上（副本打 _from_retained 标记）；坏名单冷却中的不
        # 并入。类型查询覆盖工作集全部 IP（保留节点有类型缓存用缓存）。
        official_ips = {n.get("ip") for n in self.nodes}
        working = list(self.nodes)
        for ip, rec in self.retained_us.items():
            if ip in official_ips or is_bad_node(self.bad, ip):
                continue
            node = dict(rec)
            node["_from_retained"] = True
            working.append(node)
        ips = [n["ip"] for n in working if n.get("ip")]
        self.types = lookup_types(ips, self.type_cache)
        # 候选池（全部国家）：住宅硬过滤 -> 清洁度高风险档（<50）直接
        # 过滤（与假活同等对待）-> 坏名单冷却中剔除 -> 本地实测探活，
        # 探活失败（ping 10 次全无响应且 TCP 也不通）不进池。
        # 美国专属通道：US 候选纸面不合格（非住宅标记或清洁度 <50）
        # 不直接剔除，打 _us_needs_verify 标记随池走完探活与风险分，
        # 最后走独立实连验证、通过才入池（见下方验证段）。
        pre = []
        for n in working:
            if is_bad_node(self.bad, n.get("ip", "")):
                continue
            t = self.types.get(n.get("ip", ""))
            if is_residential(t) and clean_score(t) >= CLEAN_TIER_MEDIUM:
                n.pop("_us_needs_verify", None)
                pre.append(n)
            elif n.get("country_code", "") == "US":
                n["_us_needs_verify"] = True
                pre.append(n)
        probed = probe_latencies(pre)
        # proxycheck.io 外部风险分（配了 Key 才走这一段）：给探活通过
        # 的候选补查 ext 分（缓存优先、每轮新查有上限、失败 fail-open），
        # 新鲜 risk >= 阈值按高风险过滤（与本地高风险档同等对待，
        # 对 US 不豁免）；外部分不进排序键。没配 Key 时整段跳过，并
        # 剥掉节点上可能残留的 ext 键，保证关闭态与未接前逐字节一致。
        key = load_proxycheck_key()
        if key:
            nq = enrich_proxycheck(probed, key, self.pc_cache)
            kept = [n for n in probed if not ext_fraud_blocked(n)]
            if len(kept) != len(probed):
                log("proxycheck.io 风险分过滤：剔除 %d 个（risk >= %d）"
                    % (len(probed) - len(kept), PROXYCHECK_FRAUD_FILTER))
                probed = kept
            if nq:
                log("proxycheck.io 本轮新查 %d 个 IP（每轮上限 %d）"
                    % (nq, PROXYCHECK_MAX_NEW_PER_REFRESH))
        else:
            for n in probed:
                n.pop("ext_fraud", None)
                n.pop("ext_clean", None)
        # 美国实连验证段：纸面不合格者逐个用独立隧道验（复用
        # verify_us_tunnel 的建隧道 + 出口校验逻辑），出口验为 US
        # 且连通才入池；失败按假活口径记坏名单冷却。每轮上限
        # US_VERIFY_PER_REFRESH 个，超出的顺延下一轮（本轮不入池；
        # 已保留的顺延者保留记录不清，等下轮复验）。
        pool = []
        deferred_us = set()
        verify_left = US_VERIFY_PER_REFRESH
        for n in probed:
            if not n.get("_us_needs_verify"):
                pool.append(n)
                continue
            ip = n.get("ip", "")
            if verify_left <= 0:
                if n.get("_from_retained") or ip in self.retained_us:
                    deferred_us.add(ip)
                continue
            verify_left -= 1
            if verify_us_tunnel(n) is not None:
                n["_us_verified"] = True
                pool.append(n)
                log("美国节点 %s 纸面不合格但实连验证通过，专属通道入池" % ip)
            else:
                self.mark_bad(ip, "美国节点实连验证失败")
        self.pool = pool
        self._sync_retained_us(working, deferred_us)
        self.candidates = self._country_candidates()
        self.last_refresh = time.time()
        log("候选池：探活通过 %d 个（偏好国家 %s 内 %d 个）"
            % (len(self.pool), self.settings["country"] or "不限",
               len(self.candidates)))

    def _sync_retained_us(self, working, deferred_us):
        """刷新末尾同步美国保留表（us_retained.json）：
        - 本轮进池的 US 节点写入/刷新记录（参数取本轮节点全量字段）；
        - 上轮保留、本轮已进工作集复检却没进池的（探活死、risk>=50
          过滤、实连复验失败）删除记录；
        - 仅因验证上限顺延的（deferred_us）保留记录等下一轮；
        - 坏名单冷却中的记录一律清掉（mark_bad 已同步清，此处兜底）。
        保留记录必进工作集（并入逻辑），故不在工作集的记录只剩
        「官方又返回了同 IP」一种情况——那种记录由进池节点刷新。"""
        working_ips = {n.get("ip") for n in working}
        pool_us = {n.get("ip") for n in self.pool
                   if n.get("country_code") == "US"}
        new = {}
        for ip, rec in self.retained_us.items():
            if ip in deferred_us:
                new[ip] = rec
                continue
            if ip in working_ips and ip not in pool_us:
                continue  # 复检没过：移除并清记录
            if is_bad_node(self.bad, ip):
                continue
            new[ip] = rec
        for n in self.pool:
            if n.get("country_code") == "US" and n.get("ip"):
                new[n["ip"]] = retained_record(n)
        if new != self.retained_us:
            self.retained_us = new
            save_retained_us(new, RETAINED_US_PATH)

    def _country_candidates(self):
        """从已探活的池按当前偏好国家取候选（坏名单冷却中的再剔一次），
        按 candidate_order（实测延迟升序）排列——偏好国家内第一名即
        待选节点，与榜单该国顺序一致。"""
        pref = self.settings["country"]
        sel = [n for n in self.pool
               if not is_bad_node(self.bad, n.get("ip", ""))
               and (not pref or n.get("country_code", "") == pref)]
        return candidate_order(sel, self.types)

    def rebuild_candidates(self):
        self.candidates = self._country_candidates()

    def _try_node(self, n):
        """精验拉起单个节点：握手 + 出口校验（连查两次防 ip-api 瞬时
        抖动误杀）；隧道起来了却查不到出口 = 隧道级假活（不转发），
        记坏名单冷却并拆隧道。成功 True（exit_info/last_switch 已更新）。"""
        if not self.tunnel.start(n):
            return False
        self.last_switch = time.time()
        self.health_fails = 0
        info = check_exit(self.tunnel.dev)
        if info is None:
            info = check_exit(self.tunnel.dev)
        if info is None:
            self.mark_bad(n.get("ip", ""),
                          "隧道已建立但出口校验失败（假活）")
            self.tunnel.stop()
            return False
        self.exit_info = info
        return True

    def ensure_tunnel(self):
        """从候选里按顺序精验拉起第一条能通的隧道；全灭返回 False。"""
        cur_ip = self.tunnel.node.get("ip") if self.tunnel.node else None
        for n in self.candidates:
            if is_bad_node(self.bad, n.get("ip", "")):
                continue
            if cur_ip and n.get("ip") == cur_ip and self.tunnel.proc:
                return True
            if self._try_node(n):
                return True
        self.tunnel.stop()
        return False

    def publish_status(self):
        node = self.tunnel.node
        types = self.types
        if node and node.get("ip") and node.get("ip") not in types:
            # 当前节点已掉出候选池时本轮 types 没有它：用类型缓存里
            # 上次查到的信息兜底，仅供榜单补入行算清洁度/运营商。
            ent = self.type_cache.get(node.get("ip")) or {}
            info = ent.get("info")
            if isinstance(info, dict) and info:
                types = dict(types)
                types[node["ip"]] = info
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
            "pool_refreshed_at": int(self.last_refresh),
            "pool_next_refresh_at": (int(self.last_refresh + REFRESH_INTERVAL)
                                     if self.last_refresh else 0),
            "pool_ranking": pool_ranking(
                self.pool, types, node.get("ip") if node else None,
                self.settings["country"], node),
            "last_switch_at": int(self.last_switch),
        })

    def handle_refresh_request(self):
        """手动刷新信号：数据目录出现 refresh.request（控制台写的一次性
        信号文件）就立刻走定时刷新同一条路径（refresh_nodes），先删文件
        再刷新，避免刷新异常时每 tick 重复触发。返回是否触发了刷新。"""
        if not os.path.exists(REFRESH_REQUEST_PATH):
            return False
        try:
            os.remove(REFRESH_REQUEST_PATH)
        except OSError:
            pass
        log("手动刷新候选池（收到 refresh.request）")
        self.refresh_nodes()
        self.publish_status()
        return True

    def handle_switch_request(self):
        """手动切换信号：数据目录出现 switch.request（内容 = 目标节点
        IP）就切到该节点。先删文件再处理（防异常时每 tick 重复触发）。
        目标只认当前候选池（pool，与榜单同源）：不在池中记一条日志后
        忽略；连接/出口校验不过按假活口径记坏名单、回落自动最优候选。
        成功后该节点驻留（manual_ip）：不改 country_pref，池刷新不顶
        掉活隧道，健康检查对驻留节点豁免国家一条（见 health_once）。"""
        if not os.path.exists(SWITCH_REQUEST_PATH):
            return False
        ip = ""
        try:
            with open(SWITCH_REQUEST_PATH, encoding="utf-8") as f:
                ip = f.read().strip()
        except OSError:
            pass
        try:
            os.remove(SWITCH_REQUEST_PATH)
        except OSError:
            pass
        if not ip:
            return True
        if not self.settings["enabled"]:
            log("手动指定节点 %s：网关已停用，已忽略" % ip)
            return True
        node = None
        for n in self.pool:
            if n.get("ip") == ip:
                node = n
                break
        if node is None:
            log("手动指定节点 %s 不在当前候选池，已忽略" % ip)
            return True
        cur_ip = self.tunnel.node.get("ip") if self.tunnel.node else None
        if cur_ip == ip and self.tunnel.alive():
            self.manual_ip = ip
            log("手动指定节点 %s 已是当前节点，设为驻留" % ip)
            return True
        log("手动切换：指定节点 %s（%s，%s）"
            % (ip, node.get("hostname", "?"), node.get("country_code", "?")))
        self.state = "switching"
        self.publish_status()
        self.tunnel.stop()
        if self._try_node(node):
            self.manual_ip = ip
            self.state = "up"
            log("手动切换完成：隧道已建立，当前节点 %s" % ip)
        else:
            self.manual_ip = None
            log("手动指定节点 %s 连接失败，已回落自动选择" % ip)
            self.rebuild_candidates()
            self.state = "up" if self.ensure_tunnel() else "down"
        self.publish_status()
        return True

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
                # 进程活着、隧道在，却查不到出口 = 假活（不转发）：
                # 记坏名单冷却后再按确凿死亡漂移
                dead = True
                self.health_fails = HEALTH_FAIL_THRESHOLD
                cur = self.tunnel.node.get("ip") if self.tunnel.node else None
                if cur:
                    self.mark_bad(cur, "隧道在但出口校验失败（假活）")
            else:
                self.exit_info = info
                bad = False
                pref = self.settings["country"]
                # 手动驻留节点豁免「国家须等于偏好」一条：用户亲手选的
                # 节点可以跨偏好国家驻留；非住宅仍算失败（住宅是网关的命）
                pinned = (self.manual_ip and self.tunnel.node
                          and self.tunnel.node.get("ip") == self.manual_ip)
                if pref and info["country_code"] != pref and not pinned:
                    bad = True
                if not info["residential"]:
                    bad = True
                self.health_fails = self.health_fails + 1 if bad else 0
        if self.health_fails >= HEALTH_FAIL_THRESHOLD:
            if not dead and time.time() - self.last_switch < SWITCH_COOLDOWN and self.tunnel.proc:
                return  # 冷却期内先忍着，不抖（只对「活着但不对」）
            log("健康检查连续失败 %d 次，漂移换节点" % self.health_fails)
            self.manual_ip = None  # 健康漂移发生：手动驻留随之解除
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
            # 国家偏好变了：手动驻留解除（新偏好是更新的用户指令）；
            # 当前节点不在新国家就立刻漂移
            self.manual_ip = None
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
                self.handle_refresh_request()
                self.handle_switch_request()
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
