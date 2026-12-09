#!/usr/bin/env python3
# vps-tools v3.0.0 - lib/vpngate_console.py
# VPNGate 住宅网关网页控制台（第三步，纯 Python3 标准库，零新依赖）。
#
# 定位：单用户运维面板，只做三件事——看网关状态、拨 route_all 总开关、
# 选出口国家/启停网关。设计与口径以 docs/vpngate-console-spec.md 定稿为准。
#
# 数据纪律（不许放宽）：
#   1. 只读写数据目录（VPNGATE_DIR，默认 /opt/vps-tools/vpngate）下的
#      status.json（只读）、settings.json（只读展示，写走脚本侧）、
#      vpngate.log / events.log（只读展示）、console-auth.json（本文件管）、
#      console-security.log（只追加，不上屏）、scamalytics.key（凭据文件，
#      本文件与脚本侧 vpngate_set_scamalytics 共同管，格式完全一致）。
#   2. 一切写操作只许经脚本侧既有入口（subprocess 调 lib 函数）：
#      总开关 -> vpngate_route_all_set（唯一入口，不许直改 route_all 键）；
#      国家 -> vpngate_set_country；启停 -> vpngate_set_enabled
#      （三者都是 state -> settings.json 的同一条投影链）。
#      例外一：候选池手动刷新写 refresh.request 空文件、手动切换节点写
#      switch.request（内容 = 目标 IP）——都是给守护进程的一次性信号
#      （它主循环每 tick 检查、处理后删除），不是 settings/state 的
#      状态键，不走脚本侧投影链。switch 的目标 IP 受理前必须校验在
#      当前 pool_ranking 里（守护进程侧只认候选池，双保险）。
#      例外二：Scamalytics 凭据写 scamalytics.key——那是凭据文件、不是
#      settings/state 状态键，文件本身是唯一事实源（守护进程每轮热读）；
#      网页表单与脚本侧 vpngate_set_scamalytics 是同一文件的两个写入口，
#      格式必须完全一致（两行纯文本：用户名 / API Key，0600）。Key 永不
#      回显、不进日志、不进任何响应体与 events；页面只显已设置/未设置、
#      用户名首尾掩码与设置时间。
#   3. 只绑 127.0.0.1，对外靠任意域名 + nginx 反代（部署环节处理），
#      SOCKS 口与守护进程不经本面板暴露。控制台与域名无关：页面链接、
#      表单与跳转全用相对路径，从不拼绝对 URL、Cookie 不绑 Domain；
#      反代场景认 X-Forwarded-Proto（决定会话 Cookie 是否带 Secure）
#      与 X-Forwarded-For（登录限速按其首个 IP 记账）。
#   4. 密码只存哈希（pbkdf2 带盐）；节点密码 / .ovpn 内容 / state 凭据
#      绝不出现在任何页面与接口里。
#
# 环境变量：
#   VPNGATE_DIR          数据目录（默认 /opt/vps-tools/vpngate）
#   VPNGATE_CONSOLE_PORT 监听端口（默认 17930，只绑 127.0.0.1）
#   VPNGATE_TOOLS_DIR    vps-tools 整包目录（默认本文件上两级）
#   VPNGATE_SHELL_CMD    测试桩：设了就用 "$VPNGATE_SHELL_CMD <函数名> <参数>"
#                        代替真脚本调用（生产环境不许设）
import calendar
import hashlib
import hmac
import json
import os
import re
import secrets
import subprocess
import threading
import time
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

DATA_DIR = os.environ.get("VPNGATE_DIR", "/opt/vps-tools/vpngate")
HOST = "127.0.0.1"
PORT = int(os.environ.get("VPNGATE_CONSOLE_PORT", "17930"))
TOOLS_DIR = os.environ.get(
    "VPNGATE_TOOLS_DIR",
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SETTINGS_PATH = os.path.join(DATA_DIR, "settings.json")
STATUS_PATH = os.path.join(DATA_DIR, "status.json")
REFRESH_REQUEST_PATH = os.path.join(DATA_DIR, "refresh.request")
SWITCH_REQUEST_PATH = os.path.join(DATA_DIR, "switch.request")
DAEMON_LOG_PATH = os.path.join(DATA_DIR, "vpngate.log")
EVENTS_PATH = os.path.join(DATA_DIR, "events.log")
AUTH_PATH = os.path.join(DATA_DIR, "console-auth.json")
SECURITY_LOG_PATH = os.path.join(DATA_DIR, "console-security.log")
SCAMALYTICS_KEY_PATH = os.path.join(DATA_DIR, "scamalytics.key")

USERNAME = "allen314"
INITIAL_PASSWORD = "allen314"
PBKDF2_ITER = 200000
SESSION_IDLE = 24 * 3600          # 空闲超时 24 小时（已定）
SESSION_COOKIE_MAX_AGE = 7 * 24 * 3600  # Cookie 持久 7 天（604800）：iOS 关浏览器/被杀不丢 Cookie；服务端会话仍按 SESSION_IDLE 过期，过期后前端凭 401 跳登录页
LOGIN_FAIL_LIMIT = 5              # 同 IP 连续失败 5 次
LOGIN_LOCK_SECONDS = 600          # 锁定 10 分钟
STATUS_STALE_SECONDS = 60         # status.json 超过 60 秒未更新 = 守护进程无响应
LOG_PAGE_LIMIT = 200              # 日志页一次拉最近 200 条（已定）
CHIP_LIMIT = 12                   # 节点页国家 Chip 默认最多显示个数，超出折叠

# 国家/地区中文名对照：ISO 3166-1 alpha-2 全量（249 个代码，通行中文译名）。
# 全站凡显示国家名的地方一律走 country_name()，不许再直用代码或守护进程
# 给的英文名；表里没有的代码才回落显示代码本身。"" = 不限（控制台口径）；
# UK 是 ip-api 等数据源偶用的英国非标代码，留作别名。
COUNTRY_NAMES = {
    "": "不限", "UK": "英国",
    "AD": "安道尔", "AE": "阿联酋", "AF": "阿富汗", "AG": "安提瓜和巴布达",
    "AI": "安圭拉", "AL": "阿尔巴尼亚", "AM": "亚美尼亚", "AO": "安哥拉",
    "AQ": "南极洲", "AR": "阿根廷", "AS": "美属萨摩亚", "AT": "奥地利",
    "AU": "澳大利亚", "AW": "阿鲁巴", "AX": "奥兰群岛", "AZ": "阿塞拜疆",
    "BA": "波黑", "BB": "巴巴多斯", "BD": "孟加拉国", "BE": "比利时",
    "BF": "布基纳法索", "BG": "保加利亚", "BH": "巴林", "BI": "布隆迪",
    "BJ": "贝宁", "BL": "圣巴泰勒米", "BM": "百慕大", "BN": "文莱",
    "BO": "玻利维亚", "BQ": "博奈尔", "BR": "巴西", "BS": "巴哈马",
    "BT": "不丹", "BV": "布韦岛", "BW": "博茨瓦纳", "BY": "白俄罗斯",
    "BZ": "伯利兹", "CA": "加拿大", "CC": "科科斯（基林）群岛",
    "CD": "刚果（金）", "CF": "中非", "CG": "刚果（布）", "CH": "瑞士",
    "CI": "科特迪瓦", "CK": "库克群岛", "CL": "智利", "CM": "喀麦隆",
    "CN": "中国", "CO": "哥伦比亚", "CR": "哥斯达黎加", "CU": "古巴",
    "CV": "佛得角", "CW": "库拉索", "CX": "圣诞岛", "CY": "塞浦路斯",
    "CZ": "捷克", "DE": "德国", "DJ": "吉布提", "DK": "丹麦",
    "DM": "多米尼克", "DO": "多米尼加", "DZ": "阿尔及利亚", "EC": "厄瓜多尔",
    "EE": "爱沙尼亚", "EG": "埃及", "EH": "西撒哈拉", "ER": "厄立特里亚",
    "ES": "西班牙", "ET": "埃塞俄比亚", "FI": "芬兰", "FJ": "斐济",
    "FK": "福克兰群岛", "FM": "密克罗尼西亚", "FO": "法罗群岛", "FR": "法国",
    "GA": "加蓬", "GB": "英国", "GD": "格林纳达", "GE": "格鲁吉亚",
    "GF": "法属圭亚那", "GG": "根西", "GH": "加纳", "GI": "直布罗陀",
    "GL": "格陵兰", "GM": "冈比亚", "GN": "几内亚", "GP": "瓜德罗普",
    "GQ": "赤道几内亚", "GR": "希腊", "GS": "南乔治亚和南桑威奇群岛",
    "GT": "危地马拉", "GU": "关岛", "GW": "几内亚比绍", "GY": "圭亚那",
    "HK": "香港", "HM": "赫德岛和麦克唐纳群岛", "HN": "洪都拉斯",
    "HR": "克罗地亚", "HT": "海地", "HU": "匈牙利", "ID": "印度尼西亚",
    "IE": "爱尔兰", "IL": "以色列", "IM": "马恩岛", "IN": "印度",
    "IO": "英属印度洋领地", "IQ": "伊拉克", "IR": "伊朗", "IS": "冰岛",
    "IT": "意大利", "JE": "泽西", "JM": "牙买加", "JO": "约旦",
    "JP": "日本", "KE": "肯尼亚", "KG": "吉尔吉斯斯坦", "KH": "柬埔寨",
    "KI": "基里巴斯", "KM": "科摩罗", "KN": "圣基茨和尼维斯", "KP": "朝鲜",
    "KR": "韩国", "KW": "科威特", "KY": "开曼群岛", "KZ": "哈萨克斯坦",
    "LA": "老挝", "LB": "黎巴嫩", "LC": "圣卢西亚", "LI": "列支敦士登",
    "LK": "斯里兰卡", "LR": "利比里亚", "LS": "莱索托", "LT": "立陶宛",
    "LU": "卢森堡", "LV": "拉脱维亚", "LY": "利比亚", "MA": "摩洛哥",
    "MC": "摩纳哥", "MD": "摩尔多瓦", "ME": "黑山", "MF": "法属圣马丁",
    "MG": "马达加斯加", "MH": "马绍尔群岛", "MK": "北马其顿", "ML": "马里",
    "MM": "缅甸", "MN": "蒙古", "MO": "澳门", "MP": "北马里亚纳群岛",
    "MQ": "马提尼克", "MR": "毛里塔尼亚", "MS": "蒙特塞拉特", "MT": "马耳他",
    "MU": "毛里求斯", "MV": "马尔代夫", "MW": "马拉维", "MX": "墨西哥",
    "MY": "马来西亚", "MZ": "莫桑比克", "NA": "纳米比亚", "NC": "新喀里多尼亚",
    "NE": "尼日尔", "NF": "诺福克岛", "NG": "尼日利亚", "NI": "尼加拉瓜",
    "NL": "荷兰", "NO": "挪威", "NP": "尼泊尔", "NR": "瑙鲁",
    "NU": "纽埃", "NZ": "新西兰", "OM": "阿曼", "PA": "巴拿马",
    "PE": "秘鲁", "PF": "法属波利尼西亚", "PG": "巴布亚新几内亚",
    "PH": "菲律宾", "PK": "巴基斯坦", "PL": "波兰", "PM": "圣皮埃尔和密克隆",
    "PN": "皮特凯恩群岛", "PR": "波多黎各", "PS": "巴勒斯坦", "PT": "葡萄牙",
    "PW": "帕劳", "PY": "巴拉圭", "QA": "卡塔尔", "RE": "留尼汪",
    "RO": "罗马尼亚", "RS": "塞尔维亚", "RU": "俄罗斯", "RW": "卢旺达",
    "SA": "沙特阿拉伯", "SB": "所罗门群岛", "SC": "塞舌尔", "SD": "苏丹",
    "SE": "瑞典", "SG": "新加坡", "SH": "圣赫勒拿", "SI": "斯洛文尼亚",
    "SJ": "斯瓦尔巴和扬马延", "SK": "斯洛伐克", "SL": "塞拉利昂",
    "SM": "圣马力诺", "SN": "塞内加尔", "SO": "索马里", "SR": "苏里南",
    "SS": "南苏丹", "ST": "圣多美和普林西比", "SV": "萨尔瓦多",
    "SX": "荷属圣马丁", "SY": "叙利亚", "SZ": "斯威士兰",
    "TC": "特克斯和凯科斯群岛", "TD": "乍得", "TF": "法属南部领地",
    "TG": "多哥", "TH": "泰国", "TJ": "塔吉克斯坦", "TK": "托克劳",
    "TL": "东帝汶", "TM": "土库曼斯坦", "TN": "突尼斯", "TO": "汤加",
    "TR": "土耳其", "TT": "特立尼达和多巴哥", "TV": "图瓦卢", "TW": "台湾",
    "TZ": "坦桑尼亚", "UA": "乌克兰", "UG": "乌干达", "UM": "美国本土外小岛屿",
    "US": "美国", "UY": "乌拉圭", "UZ": "乌兹别克斯坦", "VA": "梵蒂冈",
    "VC": "圣文森特和格林纳丁斯", "VE": "委内瑞拉", "VG": "英属维尔京群岛",
    "VI": "美属维尔京群岛", "VN": "越南", "VU": "瓦努阿图", "WF": "瓦利斯和富图纳",
    "WS": "萨摩亚", "YE": "也门", "YT": "马约特", "ZA": "南非",
    "ZM": "赞比亚", "ZW": "津巴布韦",
}


def country_name(code):
    return COUNTRY_NAMES.get((code or "").upper(), code or "不限")


def fmt_official_speed(bps):
    """VPNGate 官方标称带宽（bps）-> Mbps 展示。这是官方标称值、
    不是本地实测速度，列名与口径都按「官方速度」标注。"""
    if not isinstance(bps, (int, float)) or isinstance(bps, bool) or bps <= 0:
        return "—"
    mbps = bps / 1000000.0
    return "%d Mbps" % round(mbps) if mbps >= 10 else "%.1f Mbps" % mbps


def _sort_val(v):
    """排名表前端排序用的原始数值（写进行 data-s-* 属性）：非数值
    （未测/未查到）一律空串，排序时空值无条件沉底。"""
    if not isinstance(v, (int, float)) or isinstance(v, bool):
        return ""
    return "%g" % v


def fmt_latency(lat, loss):
    """本地实测延迟展示：毫秒整数；有丢包时顺带标注丢包率。"""
    if not isinstance(lat, (int, float)) or isinstance(lat, bool):
        return "—"
    s = "%d ms" % round(lat)
    if isinstance(loss, (int, float)) and not isinstance(loss, bool) and loss > 0:
        s += " · 丢包 %s%%" % ("%g" % loss)
    return s


def fmt_ext_clean(v):
    """Scamalytics 权威清洁分（ext_clean = 100 - 欺诈分）展示：整数原样，
    缺失/null（未配 Key、未查到、老守护进程无此字段）显「—」。"""
    if not isinstance(v, int) or isinstance(v, bool):
        return "—"
    return str(v)


def esc(s):
    return (str(s).replace("&", "&amp;").replace("<", "&lt;")
            .replace(">", "&gt;").replace('"', "&quot;"))


def now_str(ts=None):
    # 只许用于写日志文件（events.log / console-security.log 的行首时间戳，
    # 与守护进程、脚本侧共用的文件格式）；页面展示时间一律走 epoch +
    # 前端浏览器时区渲染（data-ts），不许拿本函数预格式化上屏。
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(ts or time.time()))


def log_time_to_epoch(s):
    """日志行首字符串时间 -> epoch。口径（2026-12-09 用户定）：文本日志
    （vpngate.log / events.log）的字符串时间戳一律按 UTC 解释——三个写
    入方（守护进程 log()、控制台 append_event、脚本侧 date）写的都是
    部署机本地时间、部署机时区为 UTC。解析失败返回 None（展示侧回落
    原字符串，不炸）。"""
    try:
        return calendar.timegm(time.strptime(s, "%Y-%m-%d %H:%M:%S"))
    except (ValueError, OverflowError):
        return None


# --- 账号（密码只存哈希，带盐；must_change 首次登录强制改密） ---
def _hash_password(password, salt=None, iters=PBKDF2_ITER):
    if salt is None:
        salt = secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iters)
    return salt, iters, dk


def load_auth():
    """读 console-auth.json；不存在就按出厂账号生成（allen314/allen314，must_change）。"""
    try:
        with open(AUTH_PATH, encoding="utf-8") as f:
            a = json.load(f)
        if isinstance(a, dict) and a.get("hash") and a.get("salt"):
            return a
    except (OSError, ValueError):
        pass
    salt, iters, dk = _hash_password(INITIAL_PASSWORD)
    a = {"username": USERNAME, "algo": "pbkdf2_sha256", "iter": iters,
         "salt": salt.hex(), "hash": dk.hex(), "must_change": True}
    save_auth(a)
    return a


def save_auth(a):
    os.makedirs(DATA_DIR, exist_ok=True)
    tmp = AUTH_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(a, f, ensure_ascii=False, indent=2)
    os.replace(tmp, AUTH_PATH)
    try:
        os.chmod(AUTH_PATH, 0o600)
    except OSError:
        pass


def check_password(a, password):
    try:
        salt = bytes.fromhex(a["salt"])
        iters = int(a.get("iter", PBKDF2_ITER))
        dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iters)
        return hmac.compare_digest(dk.hex(), a["hash"])
    except Exception:
        return False


def set_password(a, password):
    salt, iters, dk = _hash_password(password)
    a.update({"salt": salt.hex(), "iter": iters, "hash": dk.hex(),
              "must_change": False})
    save_auth(a)


# --- 数据文件读取（口径与 lib/vpngate.sh 的 vpngate_setting 一致） ---
def read_settings():
    s = {"country": "JP", "port": 17928, "enabled": True, "route_all": False}
    try:
        with open(SETTINGS_PATH, encoding="utf-8") as f:
            raw = json.load(f)
    except (OSError, ValueError):
        return s
    if not isinstance(raw, dict):
        return s
    c = raw.get("country", s["country"])
    if isinstance(c, str) and (c.strip() == "" or
                               (len(c.strip()) == 2 and c.strip().isalpha())):
        s["country"] = c.strip().upper()
    p = raw.get("port", s["port"])
    if isinstance(p, int) and not isinstance(p, bool) and 1 <= p <= 65535:
        s["port"] = p
    if isinstance(raw.get("enabled"), bool):
        s["enabled"] = raw["enabled"]
    if isinstance(raw.get("route_all"), bool):
        s["route_all"] = raw["route_all"]
    return s


def read_status():
    """返回 (status dict 或 None, 无响应标志)。"""
    try:
        with open(STATUS_PATH, encoding="utf-8") as f:
            st = json.load(f)
        if not isinstance(st, dict):
            return None, True
    except (OSError, ValueError):
        return None, True
    upd = st.get("updated_at")
    stale = not isinstance(upd, (int, float)) or (time.time() - upd) > STATUS_STALE_SECONDS
    return st, stale


def ranking_by_country(status):
    """按 pool_ranking 实际行数统计各国节点数 -> {CC: n}。

    排名表就是经探活/清洁度过滤后的可切换名单，节点页 Chip、概览
    「可用 N 个 · M 个国家」与控制页国家选项的计数一律以它为准
    （用户 2026-12-09 截图实报后定）：不再用原始候选口径的
    pool_residential_by_country——那是过滤前的数，会出现 Chip
    标 1 个、点开表格 0 行的对不上。守护进程补入的当前节点行
    也在 ranking 里，同样计入（它就是真实一行）。"""
    counts = {}
    ranking = (status or {}).get("pool_ranking")
    if isinstance(ranking, list):
        for e in ranking:
            if isinstance(e, dict):
                cc = e.get("country_code") or ""
                counts[cc] = counts.get(cc, 0) + 1
    return counts


# --- 事件（日志页与总览共用同一数据源） ---
# 来源一：守护进程日志 vpngate.log，行首 "YYYY-MM-DD HH:MM:SS "，按关键词分三类：
#   含 漂移/隧道已建立 -> 切换；含 失败/异常/错误/未过/淘汰 -> 错误；其余 -> 信息（仅「全部」里显示）。
# 来源二：配置应用事件 events.log（格式见 append_event），类别固定「配置应用」。
_TS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) (.*)$")


def classify_daemon(msg):
    if "漂移" in msg or "隧道已建立" in msg:
        return "switch"
    if any(k in msg for k in ("失败", "异常", "错误", "未过", "淘汰")):
        return "error"
    return "info"


def _read_tail_lines(path, max_bytes=262144):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - max_bytes))
            data = f.read().decode("utf-8", "replace")
    except OSError:
        return None
    return data.splitlines()


def read_events():
    """合并两处来源 -> [{time, cls, text}]，时间倒序（最新在前）。读不到日志返回 None。"""
    events = []
    lines = _read_tail_lines(DAEMON_LOG_PATH)
    if lines is None:
        return None
    for line in lines[-2000:]:
        m = _TS_RE.match(line)
        if m:
            events.append({"time": m.group(1), "ts": log_time_to_epoch(m.group(1)),
                           "cls": classify_daemon(m.group(2)),
                           "text": m.group(2)})
    elines = _read_tail_lines(EVENTS_PATH, 65536) or []
    for line in elines[-500:]:
        m = _TS_RE.match(line)
        if m:
            events.append({"time": m.group(1), "ts": log_time_to_epoch(m.group(1)),
                           "cls": "apply", "text": m.group(2)})
    events.sort(key=lambda e: e["time"], reverse=True)
    return events


def append_event(text):
    """配置应用事件一行：YYYY-MM-DD HH:MM:SS <一句话>，追加到 events.log。
    脚本侧 vpngate_route_all_set 也按同一格式往同一文件写（route_all 的事件归它写，
    本文件只写控制台发起的国家/启停事件，避免同一动作记两遍）。"""
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(EVENTS_PATH, "a", encoding="utf-8") as f:
            f.write("%s %s\n" % (now_str(), text))
    except OSError:
        pass


def security_log(ip, event, detail=""):
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(SECURITY_LOG_PATH, "a", encoding="utf-8") as f:
            f.write("%s %s %s %s\n" % (now_str(), ip, event, detail))
    except OSError:
        pass


def request_pool_refresh():
    """候选池手动刷新：往数据目录写 refresh.request 信号文件（见文件头
    数据纪律第 2 条的例外说明）。守护进程约 5 秒内拾取并刷新，控制台
    侧靠轮询 status.pool_refreshed_at 变化确认完成。"""
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(REFRESH_REQUEST_PATH, "a"):
            pass
        return True
    except OSError:
        return False


def request_switch_node(ip):
    """手动切换节点：往数据目录写 switch.request 信号文件（内容 = 目标
    节点 IP 一行，与 refresh.request 同一信号模式）。受理前由 handler
    校验目标必须在当前 pool_ranking 里；守护进程拾取后在候选池里找该
    节点连接，找不到/连不上都会写进守护日志，控制台靠轮询
    status.current_node.ip 收敛确认结果。"""
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(SWITCH_REQUEST_PATH, "w", encoding="utf-8") as f:
            f.write(ip + "\n")
        return True
    except OSError:
        return False


# --- Scamalytics 凭据（scamalytics.key：网页填 Key 的落点） ---
def mask_username(u):
    """用户名首尾掩码：头尾各露 2 字（短名酌减），中间 ***。
    只用于页面展示，用户名全文与 Key 永不回显。"""
    u = (u or "").strip()
    if not u:
        return ""
    if len(u) <= 2:
        return u[0] + "***"
    if len(u) <= 4:
        return u[0] + "***" + u[-1]
    return u[:2] + "***" + u[-2:]


def scamalytics_state():
    """凭据状态：stat 文件存在性与 mtime（设置时间），另只读第一行用户名
    做掩码展示（Key 所在第二行永不读、永不回显）。未设置返回 None。"""
    try:
        st = os.stat(SCAMALYTICS_KEY_PATH)
    except OSError:
        return None
    if st.st_size <= 0:
        return None
    masked = ""
    try:
        with open(SCAMALYTICS_KEY_PATH, encoding="utf-8") as f:
            masked = mask_username(f.readline())
    except OSError:
        pass
    return {"masked_user": masked, "mtime": st.st_mtime}


def save_scamalytics_key(user, key):
    """写 scamalytics.key：与脚本侧 vpngate_set_scamalytics 完全一致的
    格式（两行纯文本 + 末尾换行）原子写（临时文件 0600 建、replace 落位、
    再 chmod 0600 兜底）。入参须已通过非空/无换行校验。"""
    os.makedirs(DATA_DIR, exist_ok=True)
    tmp = SCAMALYTICS_KEY_PATH + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write("%s\n%s\n" % (user, key))
    os.replace(tmp, SCAMALYTICS_KEY_PATH)
    try:
        os.chmod(SCAMALYTICS_KEY_PATH, 0o600)
    except OSError:
        pass
    return True


def clear_scamalytics_key():
    """删 scamalytics.key（功能回到休眠）；本来就没有也算成功。"""
    try:
        os.unlink(SCAMALYTICS_KEY_PATH)
    except FileNotFoundError:
        pass
    except OSError:
        return False
    return True


# --- 脚本侧写入口（唯一通道） ---
def run_shell(func, arg):
    """调 lib 既有函数（白名单三个），返回 (rc, 输出尾部)。"""
    if func not in ("vpngate_route_all_set", "vpngate_set_country",
                    "vpngate_set_enabled"):
        return 2, "不在白名单"
    stub = os.environ.get("VPNGATE_SHELL_CMD")
    try:
        if stub:
            cmd = [stub, func, str(arg)]
        else:
            script = ('cd "$1" && source lib/core.sh && source lib/xray.sh && '
                      'source lib/hysteria2.sh && source lib/vpngate.sh && "$2" "$3"')
            cmd = ["bash", "-c", script, "vpngate-console", TOOLS_DIR, func, str(arg)]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
        out = (r.stdout or "") + (r.stderr or "")
        return r.returncode, out.strip()[-300:]
    except Exception as e:  # 超时/起不来都算失败，旧状态不冒充已生效
        return 1, "调用脚本失败：%r" % e


# --- 页面（单文件内嵌，无任何外部资源；Token 按规范 §4） ---
CSS = """
:root{--primary:#2563EB;--primary-bg:#DBEAFE;--text-primary:#344054;--text-secondary:#667085;
--text-muted:#98A2B3;--bg-page:#F5F6F8;--bg-card:#FFFFFF;--bg-secondary:#F3F4F6;--border:#EAECF0;
--success:#07845B;--success-bg:#ECFDF3;--warning:#B45309;--warning-bg:#FFFBEB;
--danger:#DC2626;--danger-bg:#FEF2F2;--info:#1D4ED8}
*{box-sizing:border-box}html,body{overflow-x:hidden;overflow-x:clip}
body{margin:0;background:var(--bg-page);color:var(--text-primary);
font:13px/1.55 -apple-system,"PingFang SC","Microsoft YaHei",sans-serif}
a{color:var(--primary);text-decoration:none}
.topbar{position:sticky;top:0;background:var(--bg-card);border-bottom:1px solid var(--border);
padding:10px 12px;display:flex;align-items:center;gap:8px;z-index:5}
.topbar .name{font-size:16px;font-weight:600;margin-right:auto}
.tabs{display:flex;gap:4px;background:var(--bg-card);border-bottom:1px solid var(--border);
padding:6px 12px;overflow-x:auto}
.tabs a{padding:6px 14px;border-radius:8px;color:var(--text-secondary);font-size:14px;white-space:nowrap}
.tabs a.on{background:var(--primary-bg);color:var(--primary);font-weight:600}
.wrap{max-width:1080px;margin:0 auto;padding:12px}
.card{background:var(--bg-card);border:1px solid var(--border);border-radius:12px;padding:12px;margin-bottom:12px;overflow:hidden}
.card h2{font-size:14px;font-weight:600;margin:0 0 8px}
.card h2 .badge{margin-left:6px}
.badge{display:inline-block;min-height:24px;padding:4px 8px;border-radius:6px;font-size:12px;
font-weight:500;background:var(--bg-secondary);color:var(--text-secondary)}
.badge.ok{background:var(--success-bg);color:var(--success)}
.badge.warn{background:var(--warning-bg);color:var(--warning)}
.badge.err{background:var(--danger-bg);color:var(--danger)}
.badge.info{background:var(--primary-bg);color:var(--info)}
.big{font-size:20px;font-weight:600;font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
.mut{color:var(--text-muted)} .sec{color:var(--text-secondary)} .small{font-size:12px}
.btn{display:inline-flex;align-items:center;justify-content:center;border:0;cursor:pointer;
border-radius:8px;font-size:14px;font-weight:600;height:44px;padding:0 18px;background:var(--primary);color:#fff}
.btn:disabled{background:var(--bg-secondary);color:var(--text-muted);cursor:default}
.btn.lv2{background:var(--bg-secondary);color:var(--text-primary);font-weight:500}
.btn.lv3{background:transparent;color:var(--text-secondary);font-weight:500;font-size:13px;height:32px;padding:0 8px}
.btn.danger{background:var(--danger);color:#fff}
input[type=text],input[type=password],select{width:100%;height:44px;border:1px solid var(--border);
border-radius:8px;padding:0 12px;font-size:14px;background:#fff;color:var(--text-primary)}
input.err-b{border-color:var(--danger)}
.fld{margin-bottom:12px}.fld label{display:block;font-size:12px;color:var(--text-secondary);margin-bottom:4px}
.ferr{color:var(--danger);font-size:12px;margin-top:4px;min-height:16px}
.banner{background:var(--danger-bg);color:var(--danger);border-radius:8px;padding:10px 12px;font-size:12px;margin-bottom:12px}
.switch{display:inline-flex;align-items:center;gap:8px;cursor:pointer;background:none;border:0;padding:0}
.sw-track{width:46px;height:26px;border-radius:13px;background:var(--bg-secondary);position:relative;transition:background .15s;flex:none}
.sw-track::after{content:"";position:absolute;top:3px;left:3px;width:20px;height:20px;border-radius:50%;background:#fff;transition:left .15s}
.switch[aria-checked="true"] .sw-track{background:var(--primary)}
.switch[aria-checked="true"] .sw-track::after{left:23px}
.rowline{display:flex;align-items:center;gap:8px;padding:8px 0;border-bottom:1px solid var(--border)}
.rowline:last-child{border-bottom:0}
.nw{white-space:nowrap}
.ref-line{display:block;white-space:nowrap}
.ref-lab{display:inline-block;width:3em}
.rank-wrap{overflow-x:auto;-webkit-overflow-scrolling:touch;max-width:100%}
table.rank{width:100%;min-width:660px;border-collapse:collapse;font-size:12px}
table.rank th{color:var(--text-secondary);font-weight:500;text-align:left;
padding:6px 4px;border-bottom:1px solid var(--border)}
table.rank td{padding:6px 4px;border-bottom:1px solid var(--border)}
table.rank tr:last-child td{border-bottom:0}
table.rank tr.cur td{background:var(--success-bg)}
table.rank th.sortable{cursor:pointer;white-space:nowrap}
table.rank th .arr{color:var(--primary);font-size:10px;margin-left:2px}
table.rank tbody tr[data-ip]{cursor:pointer}
table.rank tr.switching td{opacity:.5}
.chip-row{display:flex;flex-wrap:wrap;gap:6px;padding:8px 0}
.cchip{display:inline-flex;align-items:center;gap:5px;border:1px solid var(--border);cursor:pointer;
border-radius:999px;font-size:13px;font-weight:500;height:32px;padding:0 12px;
background:var(--bg-secondary);color:var(--text-primary)}
.cchip.on{background:var(--primary);border-color:var(--primary);color:#fff}
.cchip-cur{font-size:11px;line-height:1.4;background:var(--success-bg);color:var(--success);
border-radius:4px;padding:1px 4px}
.cchip.on .cchip-cur{background:rgba(255,255,255,.28);color:#fff}
.cchip-act{background:transparent;color:var(--text-secondary)}
ul.ev{list-style:none;margin:0;padding:0}
ul.ev li{padding:8px 0;border-bottom:1px solid var(--border);display:flex;gap:8px;align-items:baseline}
ul.ev li:last-child{border-bottom:0}
ul.ev li>span:last-child{min-width:0;overflow-wrap:anywhere}
.empty{color:var(--text-muted);font-size:12px;padding:24px 12px;text-align:center}
#toast{position:fixed;left:50%;bottom:28px;transform:translateX(-50%);background:#344054;color:#fff;
font-size:12px;border-radius:8px;padding:10px 12px;display:none;z-index:50;max-width:90vw}
.modal-mask{position:fixed;inset:0;background:rgba(0,0,0,.35);display:none;z-index:40}
.modal{position:fixed;left:50%;top:50%;transform:translate(-50%,-50%);background:var(--bg-card);
border-radius:12px;padding:16px;width:min(420px,92vw);display:none;z-index:41}
.modal h3{font-size:16px;font-weight:600;margin:0 0 8px}
.modal .acts{display:flex;gap:8px;justify-content:flex-end;margin-top:16px}
.login-wrap{min-height:100vh;display:flex;align-items:center;justify-content:center;padding:12px}
.login-card{width:360px;max-width:100%}
.grid{display:grid;grid-template-columns:2fr 1fr;gap:12px}
.grid .card{margin-bottom:0}
.grid-col{display:flex;flex-direction:column;gap:12px}
@media (max-width:768px){.grid{grid-template-columns:1fr}}
:focus-visible{outline:2px solid var(--primary);outline-offset:1px}
"""

JS_COMMON = """
function toast(msg){var t=document.getElementById('toast');if(!t){t=document.createElement('div');
t.id='toast';document.body.appendChild(t);}t.textContent=msg;t.style.display='block';
setTimeout(function(){t.style.display='none';},2600);}
function csrf(){var m=document.querySelector('meta[name=csrf]');return m?m.content:'';}
var _loginJumped=false;
function goLogin(){if(_loginJumped)return;_loginJumped=true;
if(location.pathname!=='/login'){location.replace('/login');}}
function postJSON(url,data,btn){if(btn){btn.disabled=true;}
return fetch(url,{method:'POST',headers:{'Content-Type':'application/json','X-CSRF-Token':csrf()},
body:JSON.stringify(data)}).then(function(r){if(r.status===401){goLogin();
return {st:401,j:{ok:false,error:'未登录'}};}
return r.json().then(function(j){return {st:r.status,j:j};});})
.then(function(x){if(btn){btn.disabled=false;}return x;})
.catch(function(e){if(btn){btn.disabled=false;}return {st:0,j:{ok:false,error:'网络错误'}};});}
var _modalCb=null,_modalCancelCb=null;
function showConfirm(title,text,okText,danger,cb,cancelCb){document.getElementById('m-title').textContent=title;
document.getElementById('m-text').textContent=text;var ok=document.getElementById('m-ok');
ok.textContent=okText;ok.className='btn'+(danger?' danger':'');_modalCb=cb;_modalCancelCb=cancelCb||null;
document.getElementById('m-mask').style.display='block';document.getElementById('m-box').style.display='block';
document.getElementById('m-cancel').focus();}
function hideConfirm(){document.getElementById('m-mask').style.display='none';
document.getElementById('m-box').style.display='none';_modalCb=null;_modalCancelCb=null;}
function cancelConfirm(){var c=_modalCancelCb;hideConfirm();if(c){c();}}
document.addEventListener('keydown',function(e){if(e.key==='Escape'){cancelConfirm();}});
function badgeHTML(state,cc){if(state==='up')return '<span class="badge ok">运行中'+(cc?' · '+cc:'')+'</span>';
if(state==='switching')return '<span class="badge warn">切换中</span>';
if(state==='down')return '<span class="badge err">已断开</span>';
if(state==='disabled')return '<span class="badge">已停用</span>';
return '<span class="badge err">无响应</span>';}
function clearErr(id){var e=document.getElementById(id);if(e){e.textContent='';}}
function clearAllErrs(){var es=document.querySelectorAll('.ferr');
for(var i=0;i<es.length;i++){es[i].textContent='';}}
function fmtTs(sec){if(!sec||sec<=0)return '—';var d=new Date(sec*1000);
function p(n){return (n<10?'0':'')+n;}
return d.getFullYear()+'-'+p(d.getMonth()+1)+'-'+p(d.getDate())+' '
+p(d.getHours())+':'+p(d.getMinutes())+':'+p(d.getSeconds());}
function fmtTsMd(sec){if(!sec||sec<=0)return '—';var d=new Date(sec*1000);
function p(n){return (n<10?'0':'')+n;}
return p(d.getMonth()+1)+'-'+p(d.getDate())+' '
+p(d.getHours())+':'+p(d.getMinutes())+':'+p(d.getSeconds());}
function hydrateTs(){var es=document.querySelectorAll('[data-ts]');
for(var i=0;i<es.length;i++){var sec=parseInt(es[i].getAttribute('data-ts'),10);
if(sec>0){es[i].textContent=(es[i].getAttribute('data-tsfmt')==='md')?fmtTsMd(sec):fmtTs(sec);}}}
document.addEventListener('DOMContentLoaded',hydrateTs);
function pollBadge(){fetch('/api/status').then(function(r){
if(r.status===401){goLogin();return null;}return r.json();}).then(function(j){
if(!j)return;
clearAllErrs();
var b=document.getElementById('top-badge');if(!b)return;
b.innerHTML=j.daemon_down?badgeHTML('none'):badgeHTML(j.state,j.exit_country_name);
if(window.onStatus){window.onStatus(j);}}).catch(function(){});}
setInterval(pollBadge,10000);
"""

MODAL_HTML = """
<div class="modal-mask" id="m-mask"></div>
<div class="modal" id="m-box" role="dialog" aria-modal="true">
<h3 id="m-title"></h3><div class="sec" id="m-text"></div>
<div class="acts"><button class="btn lv2" id="m-cancel" onclick="cancelConfirm()">取消</button>
<button class="btn" id="m-ok" onclick="if(_modalCb){var cb=_modalCb;hideConfirm();cb();}">确认</button></div></div>
<div id="toast"></div>
"""


def page_shell(title, active, csrf_token, body, badge_state="none", badge_cc=""):
    tabs = ""
    if active:
        items = [("/", "总览"), ("/nodes", "节点"), ("/control", "控制"), ("/logs", "日志")]
        links = "".join(
            '<a href="%s"%s>%s</a>' % (href, ' class="on"' if href == active else "", name)
            for href, name in items)
        tabs = '<nav class="tabs">%s</nav>' % links
    badge = ('<span id="top-badge">%s</span>' %
             _badge_html(badge_state, badge_cc))
    return """<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="csrf" content="%s"><title>%s · VPNGate 网关</title>
<style>%s</style></head><body>
<header class="topbar"><span class="name">VPNGate 网关</span>%s
<form method="post" action="/logout" style="margin:0">
<button class="btn lv3" type="submit">退出登录</button></form></header>
%s<div class="wrap">%s</div>%s<script>%s</script></body></html>""" % (
        esc(csrf_token), esc(title), CSS, badge, tabs, body, MODAL_HTML, JS_COMMON)


def _badge_html(state, cc=""):
    if state == "up":
        return '<span class="badge ok">运行中%s</span>' % (" · " + esc(cc) if cc else "")
    if state == "switching":
        return '<span class="badge warn">切换中</span>'
    if state == "down":
        return '<span class="badge err">已断开</span>'
    if state == "disabled":
        return '<span class="badge">已停用</span>'
    return '<span class="badge err">无响应</span>'


def login_page(error="", locked_min=0):
    if locked_min:
        err = "尝试过多，请 %d 分钟后再试" % locked_min
    else:
        err = error
    body = """
<div class="login-wrap"><div class="card login-card">
<h2 style="font-size:16px">VPNGate 网关</h2>
<form method="post" action="/login">
<div class="fld"><label for="u">用户名</label>
<input type="text" id="u" name="username" autocomplete="username"></div>
<div class="fld"><label for="p">密码</label>
<input type="password" id="p" name="password" autocomplete="current-password">
<div class="ferr">%s</div></div>
<button class="btn" type="submit" style="width:100%%">登录</button></form>
<p class="mut small" style="margin:12px 0 0">忘记密码请在服务器上重置（脚本侧处理），本页不提供找回。</p>
</div></div>""" % esc(err)
    return """<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>登录 · VPNGate 网关</title><style>%s</style></head>
<body>%s</body></html>""" % (CSS, body)


def change_password_page(error=""):
    body = """
<div class="card" style="max-width:480px;margin:24px auto">
<h2 style="font-size:16px">首次登录，请先改密码</h2>
<p class="sec">初始密码是公开口径的弱口令，改完才能用控制台。新密码至少 8 位。</p>
<form method="post" action="/change-password">
<div class="fld"><label for="cur">当前密码</label>
<input type="password" id="cur" name="current" autocomplete="current-password"></div>
<div class="fld"><label for="new">新密码</label>
<input type="password" id="new" name="new" autocomplete="new-password"></div>
<div class="fld"><label for="cf">再输一次新密码</label>
<input type="password" id="cf" name="confirm" autocomplete="new-password">
<div class="ferr">%s</div></div>
<button class="btn" type="submit" style="width:100%%">改密码并进入控制台</button></form></div>
""" % esc(error)
    return """<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>改密码 · VPNGate 网关</title><style>%s</style></head><body>
<header class="topbar"><span class="name">VPNGate 网关</span>
<form method="post" action="/logout" style="margin:0">
<button class="btn lv3" type="submit">退出登录</button></form></header>
%s</body></html>""" % (CSS, body)


EVENT_BADGE = {"switch": ("info", "切换"), "error": ("err", "错误"),
               "apply": ("info", "配置应用"), "info": ("", "信息")}


def _event_rows(events, limit):
    if not events:
        return '<div class="empty">还没有事件记录</div>'
    rows = []
    for e in events[:limit]:
        cls, label = EVENT_BADGE.get(e["cls"], ("", "信息"))
        if e.get("ts"):
            # 时间走 epoch 下发、前端按浏览器时区渲染（短格式，同旧版
            # 去年份的版式）；原字符串不再裸显上屏。
            tspan = ('<span class="mono small mut nw" data-ts="%d" '
                     'data-tsfmt="md">—</span>' % e["ts"])
        else:
            tspan = ('<span class="mono small mut nw">%s</span>'
                     % esc(e["time"][5:]))
        rows.append(
            '<li>%s<span class="badge %s">%s</span><span>%s</span></li>'
            % (tspan, cls, label, esc(e["text"])))
    return '<ul class="ev">%s</ul>' % "".join(rows)


def overview_body(status, stale, settings):
    # 总览只留网关状态 / 当前出口两卡；事件只在日志页展示一处，
    # 总览不再重复（用户 2026-12-09 定）。
    parts = []
    if stale:
        parts.append(
            '<div class="banner">守护进程无响应，状态可能已过期。'
            '排查提示：systemd 服务名 vpngate-gw。</div>')
    state = (status or {}).get("state", "none")
    node = (status or {}).get("current_node") or {}
    exit_ = (status or {}).get("exit") or {}
    upd = (status or {}).get("updated_at")
    # 状态更新时间走 epoch 下发（data-ts），前端按访问者浏览器时区渲染；
    # 不再由服务端按服务器时区预格式化（部署机 UTC 会让 +8 用户误读）。
    upd_html = ('<span class="mono small nw" id="ov-updated" data-ts="%d">—</span>'
                % int(upd)) if isinstance(upd, (int, float)) else \
        '<span class="mono small nw">—</span>'
    node_txt = "—"
    if node:
        node_txt = "%s（评分 %s）" % (node.get("hostname", "?"), node.get("score", "—"))
    state_card = """
<div class="card"><h2>网关状态 <span id="ov-state">%s</span></h2>
<div class="rowline"><span class="sec">当前节点</span><span class="mono" id="ov-node">%s</span></div>
<div class="rowline"><span class="sec">状态更新时间</span>%s</div>
%s</div>""" % (
        _badge_html(state, country_name(exit_.get("country_code")) if exit_ else ""),
        esc(node_txt), upd_html,
        '<a class="btn lv3" href="/control">去控制页启用</a>' if state == "disabled" else "")
    if exit_:
        res = ('<span class="badge ok">住宅 IP</span>' if exit_.get("residential")
               else '<span class="badge warn">非住宅</span>')
        exit_card = """
<div class="card"><h2>当前出口</h2>
<div class="big" id="ov-exit-ip">%s</div>
<div class="rowline"><span class="sec">国家</span><span>%s（%s）</span></div>
<div class="rowline"><span class="sec">运营商</span><span>%s</span></div>
<div class="rowline"><span class="sec">属性</span><span>%s</span></div></div>""" % (
            esc(exit_.get("ip", "—")), esc(country_name(exit_.get("country_code"))),
            esc(exit_.get("country_code", "")), esc(exit_.get("isp", "—")), res)
    else:
        exit_card = ('<div class="card"><h2>当前出口</h2>'
                     '<div class="empty">暂无出口（隧道未建立）</div></div>')
    parts.append('<div class="grid" style="grid-template-columns:1fr">'
                 '<div class="grid-col">%s%s</div></div>'
                 % (state_card, exit_card))
    parts.append("""<script>
window.onStatus=function(j){var s=document.getElementById('ov-state');
if(s){s.innerHTML=badgeHTML(j.daemon_down?'none':j.state,j.exit_country_name);}
var ip=document.getElementById('ov-exit-ip');
if(ip&&j.exit){ip.textContent=j.exit.ip;}
var ut=document.getElementById('ov-updated');
if(ut&&j.updated_at){ut.setAttribute('data-ts',j.updated_at);
ut.textContent=fmtTs(j.updated_at);}};
</script>""")
    return "".join(parts)


def nodes_body(status, stale, settings):
    # 节点页（/nodes）：节点池卡 = 刷新行（更新于/下次 + 立即刷新）→ 概览
    # 行（住宅总数 · 可用数 · 国家数）→ 国家 Chip 流（分布与过滤
    # 合一）→ 排名表；
    # 总览只留概览信息，同一信息只出现一次（用户 2026-12-09 IA 定案）。
    parts = []
    if stale:
        parts.append(
            '<div class="banner">守护进程无响应，状态可能已过期。'
            '排查提示：systemd 服务名 vpngate-gw。</div>')
    pool = ranking_by_country(status)
    pref = (status or {}).get("country_pref", settings["country"])
    # 国家 Chip 流（分布与过滤合一，用户 2026-12-09 方案一拍板）：Chip 按
    # 各国榜单行数降序（同数按代码），当前出口国家（无出口时回落偏好国家）
    # 带独立「当前」小标记；点击 Chip 即多选过滤排名表，语义同旧下拉过滤
    # （不选=全部、sessionStorage 保留、国家消失自动剔除），旧分布大列表
    # 与旧过滤下拉一并删除，同一信息只剩 Chip 一处表示。
    cur_cc = ((status or {}).get("exit") or {}).get("country_code") or pref
    chip_list = sorted(pool.items(), key=lambda kv: (-kv[1], kv[0]))
    chips = []
    for cc, n in chip_list:
        mark = (' <span class="cchip-cur">当前</span>' if cc == cur_cc else "")
        chips.append(
            '<button type="button" class="cchip" data-cc="%s">%s · %s%s</button>'
            % (esc(cc), esc(country_name(cc)), esc(n), mark))
    if len(chip_list) > CHIP_LIMIT:
        chips.append(
            '<button type="button" class="cchip cchip-act" id="cc-more">'
            '展开全部（+%d）</button>' % (len(chip_list) - CHIP_LIMIT))
    if chips:
        chips.append(
            '<button type="button" class="cchip cchip-act" id="cc-clear" '
            'style="display:none">清除筛选</button>')
    chips_html = ('<div class="chip-row" id="cc-chips">%s</div>'
                  % "".join(chips)) if chips else ""
    overview_row = """
<div class="rowline"><span class="sec">住宅节点总数（池 %s）</span>
<span style="margin-left:auto">可用 <b>%s</b> 个 · <b>%s</b> 个国家</span></div>""" % (
        esc((status or {}).get("pool_total", "—")),
        esc(sum(pool.values()) if pool else 0), esc(len(pool)))
    refreshed = (status or {}).get("pool_refreshed_at")
    next_ref = (status or {}).get("pool_next_refresh_at")
    ref_seed = (int(refreshed)
                if isinstance(refreshed, (int, float)) and refreshed > 0 else 0)
    # 更新于/下次同样走 epoch 下发（data-ts）+ 前端浏览器时区渲染，与
    # 轮询 fmtTs 同口径；服务端不再预格式化（旧版首屏 UTC、轮询后跳
    # 本地时间，前后不一致）。
    ref_span = ('<span class="mono" id="pool-refreshed" data-ts="%d">—</span>'
                % ref_seed) if ref_seed else \
        '<span class="mono" id="pool-refreshed">—</span>'
    next_span = ('<span class="mono" id="pool-next" data-ts="%d">—</span>'
                 % int(next_ref)) if isinstance(next_ref, (int, float)) \
        and next_ref > 0 else '<span class="mono" id="pool-next">—</span>'
    # 刷新行：更新于 / 下次 上下两行、标签固定宽（3em）、两个时间
    # 纵向对齐，不再前后串成一行（用户 2026-12-09 定）。
    refresh_row = """
<div class="rowline"><span class="sec"><span class="ref-line"><span class="ref-lab">更新于</span> %s</span>
<span class="ref-line"><span class="ref-lab">下次</span> %s</span></span>
<button class="btn lv2" id="pool-refresh-btn" type="button"
style="margin-left:auto;height:36px;padding:0 14px;font-size:13px">立即刷新</button>
<span class="ferr" id="pool-err" style="margin-top:0"></span></div>""" % (
        ref_span, next_span)
    ranking = (status or {}).get("pool_ranking")
    rank_html = ""
    if isinstance(ranking, list) and ranking:
        # 国家过滤由上方 Chip 流承担（分布与过滤合一），此处只出表。
        rows = []
        for e in ranking:
            cur = bool(e.get("current"))
            badge = ' <span class="badge ok">当前</span>' if cur else ""
            clean = e.get("clean")
            if isinstance(clean, int) and not isinstance(clean, bool):
                tcls = {"干净": "ok", "中等": "warn",
                        "高风险": "err"}.get(e.get("tier"), "")
                clean_html = ('<span class="mono">%s</span> '
                              '<span class="badge %s">%s</span>'
                              % (clean, tcls, esc(e.get("tier") or "")))
            else:
                clean_html = "—"
            ext_v = fmt_ext_clean(e.get("ext_clean"))
            ext_html = ("—" if ext_v == "—" else
                        '<span class="mono">%s</span> '
                        '<span class="mut small">Scamalytics</span>' % ext_v)
            lat = e.get("latency_ms")
            lat_txt = ("%d ms" % round(lat) if isinstance(lat, (int, float))
                       and not isinstance(lat, bool) else "—")
            loss = e.get("loss_pct")
            loss_txt = ("%g%%" % loss if isinstance(loss, (int, float))
                        and not isinstance(loss, bool) else "—")
            rows.append(
                '<tr data-cc="%s" data-ip="%s" data-s-rank="%s" data-s-cc="%s" '
                'data-s-isp="%s" data-s-clean="%s" data-s-ext="%s" '
                'data-s-lat="%s" data-s-loss="%s" data-s-speed="%s" '
                'data-s-score="%s"%s><td class="mono">%s</td>'
                '<td class="mono">%s%s</td><td>%s</td><td>%s</td><td>%s</td>'
                '<td>%s</td><td class="mono">%s</td><td class="mono">%s</td>'
                '<td class="mono">%s</td><td class="mono">%s</td></tr>'
                % (esc(e.get("country_code") or ""), esc(e.get("ip") or ""),
                   esc(e.get("rank", "")), esc(e.get("country_code") or ""),
                   esc(e.get("isp") or ""), _sort_val(e.get("clean")),
                   _sort_val(e.get("ext_clean")), _sort_val(lat),
                   _sort_val(loss), _sort_val(e.get("speed")),
                   _sort_val(e.get("score")),
                   ' class="cur"' if cur else "", esc(e.get("rank", "")),
                   esc(e.get("ip", "")), badge,
                   esc(country_name(e.get("country_code"))),
                   esc(e.get("isp") or "—"), clean_html, ext_html,
                   lat_txt, loss_txt,
                   esc(fmt_official_speed(e.get("speed"))),
                   esc(e.get("score", ""))))
        # 排名表必须包在 .rank-wrap 横滚容器里：横滑只发生在容器内，
        # 表格内容不许越出节点池卡片边界、更不许把整页拖横（用户
        # 2026-12-09 截图批示）；卡片层另有 overflow:hidden 收口。
        rank_html = ('<div class="mut small" style="margin:4px 0">'
                     '点列标题可切换排序 · 点节点行可手动切换到该节点'
                     ' · 排序仅影响显示，不影响选节点</div>'
                     '<div class="rank-wrap"><table class="rank"><thead><tr>'
                     '<th data-k="rank" class="sortable">排名<span class="arr"></span></th>'
                     '<th data-k="ip" class="sortable">IP<span class="arr"></span></th>'
                     '<th data-k="cc" class="sortable">国家<span class="arr"></span></th>'
                     '<th data-k="isp" class="sortable">运营商<span class="arr"></span></th>'
                     '<th data-k="clean" class="sortable">清洁度<span class="arr"></span></th>'
                     '<th data-k="ext" class="sortable">权威分<span class="arr"></span></th>'
                     '<th data-k="lat" class="sortable">实测延迟<span class="arr"></span></th>'
                     '<th data-k="loss" class="sortable">丢包率<span class="arr"></span></th>'
                     '<th data-k="speed" class="sortable">官方速度<span class="arr"></span></th>'
                     '<th data-k="score" class="sortable">官方分<span class="arr"></span></th>'
                     '</tr></thead><tbody>%s</tbody></table></div>' % "".join(rows))
    pool_card = """
<div class="card"><h2>节点池</h2>%s%s%s%s</div>""" % (
        refresh_row, overview_row, chips_html, rank_html)
    parts.append(pool_card)
    parts.append("""<script>
window.onStatus=function(j){
var rt=document.getElementById('pool-refreshed');
if(rt&&j.pool_refreshed_at){rt.setAttribute('data-ts',j.pool_refreshed_at);
rt.textContent=fmtTs(j.pool_refreshed_at);}
var nt=document.getElementById('pool-next');
if(nt&&j.pool_next_refresh_at){nt.setAttribute('data-ts',j.pool_next_refresh_at);
nt.textContent=fmtTs(j.pool_next_refresh_at);}};
var poolRefreshedAt=%d, poolWatch=null;
try{var doneTotal=sessionStorage.getItem('pool-refresh-done');
if(doneTotal!==null){sessionStorage.removeItem('pool-refresh-done');
toast('候选池已刷新，共 '+(doneTotal||'—')+' 个节点');}}catch(e){}
document.getElementById('pool-refresh-btn').addEventListener('click',function(){
var b=this; if(b.disabled)return;
b.disabled=true; b.textContent='刷新中…'; clearErr('pool-err');
postJSON('/api/pool-refresh',{},null).then(function(x){
if(!x.j.ok){b.disabled=false;b.textContent='立即刷新';
document.getElementById('pool-err').textContent=x.j.error||'刷新请求失败';return;}
var started=Date.now();
poolWatch=setInterval(function(){
if(Date.now()-started>40000){clearInterval(poolWatch);poolWatch=null;
b.disabled=false;b.textContent='立即刷新';
document.getElementById('pool-err').textContent='刷新超时，请稍后再看';return;}
fetch('/api/status').then(function(r){if(r.status===401){goLogin();return{};}
return r.json();}).then(function(j){
if(j.pool_refreshed_at&&j.pool_refreshed_at!==poolRefreshedAt){
clearInterval(poolWatch);poolWatch=null;poolRefreshedAt=j.pool_refreshed_at;
try{sessionStorage.setItem('pool-refresh-done',
String(j.pool_total==null?'':j.pool_total));}catch(e){}
setTimeout(function(){location.reload();},600);}}).catch(function(){});},2000);});});
var CC_LIMIT=12;
var ccChips=[].slice.call(document.querySelectorAll('.cchip[data-cc]'));
if(ccChips.length){
var ccSel=[];
try{ccSel=JSON.parse(sessionStorage.getItem('pool-cc-filter')||'[]');
if(!Array.isArray(ccSel)){ccSel=[];}}catch(e){ccSel=[];}
var ccMore=document.getElementById('cc-more'),
ccClear=document.getElementById('cc-clear'), ccOpen=false;
try{ccOpen=sessionStorage.getItem('pool-cc-expand')==='1';}catch(e){}
var ccAvail=ccChips.map(function(b){return b.getAttribute('data-cc');});
ccSel=ccSel.filter(function(cc){return ccAvail.indexOf(cc)>=0;});
if(!ccOpen){ccSel.forEach(function(cc){
if(ccAvail.indexOf(cc)>=CC_LIMIT){ccOpen=true;}});}
function ccShow(sel,total,cc){return sel.length===0||sel.length>=total||sel.indexOf(cc)>=0;}
function ccApply(){
var active=ccSel.length>0&&ccSel.length<ccAvail.length;
ccChips.forEach(function(b,i){
b.classList.toggle('on',ccSel.indexOf(b.getAttribute('data-cc'))>=0);
b.style.display=(ccOpen||i<CC_LIMIT)?'':'none';});
if(ccMore){ccMore.textContent=ccOpen?'收起':
('展开全部（+'+(ccChips.length-CC_LIMIT)+'）');}
if(ccClear){ccClear.style.display=active?'':'none';}
[].slice.call(document.querySelectorAll('table.rank tbody tr')).forEach(function(tr){
tr.style.display=ccShow(ccSel,ccAvail.length,tr.getAttribute('data-cc'))?'':'none';});
try{sessionStorage.setItem('pool-cc-filter',JSON.stringify(ccSel));}catch(e){}}
ccChips.forEach(function(b){b.addEventListener('click',function(){
var cc=b.getAttribute('data-cc'), i=ccSel.indexOf(cc);
if(i>=0){ccSel.splice(i,1);}else{ccSel.push(cc);}
ccApply();});});
if(ccMore){ccMore.addEventListener('click',function(){ccOpen=!ccOpen;
try{sessionStorage.setItem('pool-cc-expand',ccOpen?'1':'0');}catch(e){}
ccApply();});}
if(ccClear){ccClear.addEventListener('click',function(){ccSel=[];ccApply();});}
ccApply();}
var sortState=null;
try{sortState=JSON.parse(sessionStorage.getItem('pool-sort')||'null');
if(sortState&&typeof sortState.k!=='string'){sortState=null;}}catch(e){sortState=null;}
function rankRows(){var tb=document.querySelector('table.rank tbody');
return tb?[].slice.call(tb.querySelectorAll('tr')):[];}
function cmpIP(a,b){var x=a.split('.'),y=b.split('.');
for(var i=0;i<4;i++){var d=(parseInt(x[i],10)||0)-(parseInt(y[i],10)||0);
if(d){return d;}}return 0;}
function applySort(){
document.querySelectorAll('th.sortable').forEach(function(th){
var a=th.querySelector('.arr'); if(!a)return;
a.textContent=(sortState&&th.getAttribute('data-k')===sortState.k)
?(sortState.d<0?'▼':'▲'):'';});
var rows=rankRows(); if(!rows.length)return;
var k=sortState?sortState.k:'rank', d=sortState?sortState.d:1;
rows.sort(function(x,y){
var vx=x.getAttribute('data-s-'+k)||'', vy=y.getAttribute('data-s-'+k)||'';
if(vx===''||vy===''){return vx===vy?0:(vx===''?1:-1);}
var c;
if(k==='ip'){c=cmpIP(vx,vy);}
else if(k==='cc'||k==='isp'){c=vx<vy?-1:(vx>vy?1:0);}
else{c=(parseFloat(vx)||0)-(parseFloat(vy)||0);}
return c*d;});
var tb=rows[0].parentNode;
rows.forEach(function(tr){tb.appendChild(tr);});}
document.querySelectorAll('th.sortable').forEach(function(th){
th.addEventListener('click',function(){
var k=th.getAttribute('data-k');
if(k==='rank'){sortState=null;}
else if(sortState&&sortState.k===k){sortState={k:k,d:-sortState.d};}
else{sortState={k:k,d:1};}
try{sessionStorage.setItem('pool-sort',JSON.stringify(sortState));}catch(e){}
applySort();});});
applySort();
var switchWatch=null, switchTarget='';
rankRows().forEach(function(tr){
tr.addEventListener('click',function(){
if(switchWatch){return;}
var ip=tr.getAttribute('data-ip'); if(!ip||tr.classList.contains('cur')){return;}
var cc=tr.getAttribute('data-s-cc')||'', isp=tr.getAttribute('data-s-isp')||'—';
showConfirm('切换到这个节点',
'节点 '+ip+'（'+cc+' · '+isp+'）。确认后网关将断开当前出口、连接这个节点，期间经网关的流量短暂中断（不走直连）。',
'切换',false,function(){
postJSON('/api/switch-node',{ip:ip},null).then(function(x){
if(!x.j.ok){toast(x.j.error||'切换请求失败');return;}
switchTarget=ip; tr.classList.add('switching');
toast('已提交切换，正在连接 '+ip);
var started=Date.now();
switchWatch=setInterval(function(){
if(Date.now()-started>90000){clearInterval(switchWatch);switchWatch=null;
tr.classList.remove('switching');
toast('切换超时，可能已失败，请去日志页看原因');return;}
fetch('/api/status').then(function(r){if(r.status===401){goLogin();return{};}
return r.json();}).then(function(j){
if(j.current_node&&j.current_node.ip===switchTarget){
clearInterval(switchWatch);switchWatch=null;
toast('已切换到 '+switchTarget);
setTimeout(function(){location.reload();},600);}}).catch(function(){});},2000);});});});});
</script>""" % ref_seed)
    return "".join(parts)


def control_body(settings, status):
    # 国家选项的「N 个可用」与节点页同口径：按 pool_ranking 行数
    # 统计（见 ranking_by_country），不用原始候选池的住宅数。
    pool = ranking_by_country(status)
    cur_country = settings["country"]
    opts = []
    for cc, n in sorted(pool.items(), key=lambda kv: -kv[1]):
        sel = ' selected' if cc == cur_country else ""
        opts.append('<option value="%s"%s>%s（%s）· %s 个可用</option>'
                    % (esc(cc), sel, esc(cc), esc(country_name(cc)), esc(n)))
    if cur_country and cur_country not in pool:
        opts.insert(0, '<option value="%s" selected>%s（%s）· 当前无可用节点</option>'
                    % (esc(cur_country), esc(cur_country), esc(country_name(cur_country))))
    opts.append('<option value=""%s>不限 · 按节点质量自动选</option>'
                % (' selected' if cur_country == "" else ""))
    ra = settings["route_all"]
    en = settings["enabled"]
    scam = scamalytics_state()
    if scam:
        # 设置时间走 epoch 下发（data-ts）+ 前端浏览器时区渲染；本行
        # 因此改为拼 HTML（用户名单独 esc，不再整行 esc 后塞字符串）。
        scam_status = ('已设置（用户名 %s · 设置于 '
                       '<span data-ts="%d">—</span>）'
                       % (esc(scam["masked_user"] or "—"),
                          int(scam["mtime"])))
        scam_clear = ('<button class="btn lv2" id="scam-clear" '
                      'type="button">清除</button>')
    else:
        scam_status = "未设置"
        scam_clear = ""
    scam_card = """
<div class="card"><h2>Scamalytics 外部欺诈分</h2>
<div class="rowline"><span class="sec">状态</span><span>%s</span></div>
<div class="fld"><label for="scam-user">用户名</label>
<input type="text" id="scam-user" autocomplete="off"></div>
<div class="fld"><label for="scam-key">API Key</label>
<div style="display:flex;gap:8px;align-items:flex-start">
<input type="password" id="scam-key" autocomplete="off" style="flex:1">
<button class="btn lv3" id="scam-toggle" type="button" style="height:44px">显示</button></div></div>
<div style="display:flex;gap:8px;align-items:center">
<button class="btn" id="scam-save" type="button">保存</button>%s</div>
<div class="ferr" id="scam-err"></div>
<p class="sec" style="margin:8px 0 0">凭据只写进服务器数据目录的 scamalytics.key（0600），
与脚本侧写的是同一个文件；守护进程每轮刷新热读，保存后下一轮自动生效、无需重启。
清除后外部欺诈分功能回到休眠（本地清洁度与排名不受影响）。</p></div>
<script>
var scamToggle=document.getElementById('scam-toggle');
if(scamToggle){scamToggle.addEventListener('click',function(){
var k=document.getElementById('scam-key');
var show=k.type==='password'; k.type=show?'text':'password';
scamToggle.textContent=show?'隐藏':'显示';});}
var scamSave=document.getElementById('scam-save');
if(scamSave){scamSave.addEventListener('click',function(){
var u=document.getElementById('scam-user').value.trim();
var k=document.getElementById('scam-key').value.trim();
var err=document.getElementById('scam-err');
if(!u||!k){err.textContent='用户名和 API Key 都不能为空';return;}
err.textContent='';
postJSON('/api/scamalytics',{username:u,key:k},scamSave).then(function(x){
if(x.j.ok){toast('已保存，守护进程下一轮刷新自动生效，无需重启');
setTimeout(function(){location.reload();},600);}
else{err.textContent=x.j.error||'保存失败';}});});}
var scamClear=document.getElementById('scam-clear');
if(scamClear){scamClear.addEventListener('click',function(){
showConfirm('清除 Scamalytics 凭据','清除后外部欺诈分功能回到休眠，守护进程下一轮刷新起生效（本地清洁度与排名不受影响）。','清除',true,function(){
postJSON('/api/scamalytics-clear',{},scamClear).then(function(x){
if(x.j.ok){toast('已清除，功能回到休眠');
setTimeout(function(){location.reload();},600);}
else{document.getElementById('scam-err').textContent=x.j.error||'清除失败';}});});});}
</script>
""" % (scam_status, scam_clear)
    # 卡片顺序：出口国家第一（用户 2026-12-09 定），其余相对顺序不变。
    return """
<div class="card"><h2>出口国家</h2>
<div class="fld" style="margin:0"><select id="country-sel">%s</select></div>
<div class="ferr" id="country-err"></div>
<p class="sec" id="country-note" style="margin:8px 0 0">当前：%s。切换后网关断开当前出口、
重新连接所选国家的住宅节点，期间经网关的流量短暂中断（不走直连）。</p></div>

<div class="card"><h2>全量接线总开关</h2>
<div class="rowline"><button class="switch" role="switch" id="sw-route"
aria-checked="%s" aria-label="全部流量走住宅出口"><span class="sw-track"></span>
<span id="sw-route-txt">%s</span></button>
<div class="ferr" id="route-err" style="margin-top:0"></div></div>
<p class="sec" style="margin:8px 0 0">开：经 Xray / Hysteria2 进来的全部流量都走住宅出口；
关：全部直连。开着而隧道断了，流量会失败、不会回落直连。</p></div>

<div class="card"><h2>网关启停</h2>
<div class="rowline"><button class="switch" role="switch" id="sw-enabled"
aria-checked="%s" aria-label="网关启停"><span class="sw-track"></span>
<span id="sw-enabled-txt">%s</span></button>
<div class="ferr" id="enabled-err" style="margin-top:0"></div></div>
<p class="sec" style="margin:8px 0 0">停用后隧道拆除、SOCKS 口关闭；若总开关还开着，
客户端流量会连接失败（不会回落直连）。</p></div>

<div class="card"><h2>SOCKS 端口</h2>
<div class="rowline"><span class="mono">127.0.0.1:%s</span>
<span class="sec">只绑本机回环，改端口请用服务器脚本菜单</span></div></div>
%s
<script>
var curCountry=%s, watchUntil=0, watchTarget='';
function setSwitch(id,on){var b=document.getElementById(id);
b.setAttribute('aria-checked',on?'true':'false');
document.getElementById(id+'-txt').textContent=on?'已开':'已关';}
document.getElementById('sw-route').addEventListener('click',function(){
var b=this, next=b.getAttribute('aria-checked')!=='true';
postJSON('/api/route-all',{on:next},b).then(function(x){
if(x.j.ok){clearErr('route-err');setSwitch('sw-route',next);toast(next?'已开启：全部流量走住宅出口':'已关闭：全部直连');}
else{document.getElementById('route-err').textContent=x.j.error||'应用失败，已保留原配置';}});});
document.getElementById('sw-enabled').addEventListener('click',function(){
var b=this, next=b.getAttribute('aria-checked')!=='true';
function go(){postJSON('/api/enabled',{on:next},b).then(function(x){
if(x.j.ok){clearErr('enabled-err');setSwitch('sw-enabled',next);toast(next?'网关已启用':'网关已停用');}
else{document.getElementById('enabled-err').textContent=x.j.error||'操作失败';}});}
if(!next){showConfirm('停用网关','停用后隧道拆除、SOCKS 口关闭；若总开关还开着，客户端流量会连接失败（不会回落直连）。','停用',true,go);}
else{go();}});
document.getElementById('country-sel').addEventListener('change',function(){
var sel=this, target=sel.value, name=sel.options[sel.selectedIndex].text;
showConfirm('切换出口国家','切换后网关将断开当前出口，重新连接所选国家的住宅节点，期间经网关的流量短暂中断（不走直连，避免机房 IP 暴露）。','切换',false,function(){
postJSON('/api/country',{country:target},sel).then(function(x){
if(x.j.ok){clearErr('country-err');curCountry=target;watchTarget=target;watchUntil=Date.now()+30000;
document.getElementById('country-note').textContent='切换中…守护进程约 5 秒内开始漂移。';
toast('已提交国家切换');}
else{sel.value=curCountry;
document.getElementById('country-err').textContent=x.j.error||'切换失败';}});},
function(){sel.value=curCountry;});});
window.onStatus=function(j){
if(j.settings){
var rb=document.getElementById('sw-route');
if(rb&&!rb.disabled){setSwitch('sw-route',!!j.settings.route_all);}
var eb=document.getElementById('sw-enabled');
if(eb&&!eb.disabled){setSwitch('sw-enabled',!!j.settings.enabled);}
var sel=document.getElementById('country-sel');
if(sel&&!sel.disabled&&!watchUntil&&document.activeElement!==sel
&&document.getElementById('m-box').style.display!=='block'
&&typeof j.settings.country==='string'&&sel.value!==j.settings.country){
for(var i=0;i<sel.options.length;i++){
if(sel.options[i].value===j.settings.country){
sel.value=j.settings.country;curCountry=j.settings.country;break;}}}}
if(!watchUntil)return;
var note=document.getElementById('country-note');
if(j.exit&&((watchTarget==='' )||(j.exit.country_code===watchTarget))){
watchUntil=0;note.textContent='已切换到 '+(j.exit_country_name||watchTarget)+'。';toast('国家切换完成');}
else if(Date.now()>watchUntil){watchUntil=0;
note.textContent='切换超时，可去日志查看。';}};
</script>""" % (
        "".join(opts), esc(country_name(cur_country)),
        "true" if ra else "false", "已开" if ra else "已关",
        "true" if en else "false", "已开" if en else "已关",
        esc(settings["port"]), scam_card, json.dumps(cur_country))


def logs_body(events, cls_filter):
    tabs = [("all", "全部"), ("switch", "切换"), ("error", "错误"), ("apply", "配置应用")]
    links = "".join(
        '<a href="/logs?class=%s"%s>%s</a>'
        % (k, ' class="on"' if k == cls_filter else "", v) for k, v in tabs)
    if events is None:
        inner = ('<div class="empty">日志文件读不到<br>'
                 '<a class="btn lv2" href="/logs">重试</a></div>')
    else:
        shown = [e for e in events
                 if cls_filter == "all" or e["cls"] == cls_filter]
        inner = (_event_rows(shown, LOG_PAGE_LIMIT) if shown
                 else '<div class="empty">这一类还没有事件</div>')
    return ('<nav class="tabs" style="border:0;padding:0 0 12px">%s</nav>'
            '<div class="card"><h2>日志 / 事件</h2>%s</div>' % (links, inner))


# --- 会话与限速（内存态，进程重启即全员重新登录，可接受） ---
_sessions = {}
_sessions_lock = threading.Lock()
_login_fails = {}   # ip -> {"count": int, "locked_until": float}
_fails_lock = threading.Lock()


def _new_session(must_change):
    token = secrets.token_urlsafe(32)
    with _sessions_lock:
        _sessions[token] = {"last": time.time(), "csrf": secrets.token_urlsafe(24),
                            "must_change": must_change}
    return token


def _get_session(token):
    if not token:
        return None
    with _sessions_lock:
        s = _sessions.get(token)
        if not s:
            return None
        if time.time() - s["last"] > SESSION_IDLE:
            del _sessions[token]
            return None
        s["last"] = time.time()
        return s


def _drop_session(token):
    with _sessions_lock:
        _sessions.pop(token, None)


def _lock_remaining(ip):
    with _fails_lock:
        e = _login_fails.get(ip)
        if e and e["locked_until"] > time.time():
            return int(e["locked_until"] - time.time()) + 1
    return 0


def _login_failed(ip):
    with _fails_lock:
        e = _login_fails.setdefault(ip, {"count": 0, "locked_until": 0})
        e["count"] += 1
        if e["count"] >= LOGIN_FAIL_LIMIT:
            e["locked_until"] = time.time() + LOGIN_LOCK_SECONDS
            e["count"] = 0
            return True
    return False


def _login_succeeded(ip):
    with _fails_lock:
        _login_fails.pop(ip, None)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "vpngate-console"

    def log_message(self, *args):
        pass

    # -- 基础收发 --
    def _send(self, code, body, ctype="text/html; charset=utf-8", headers=None):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def _redirect(self, loc, headers=None):
        h = {"Location": loc}
        h.update(headers or {})
        self._send(302, "", headers=h)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj, ensure_ascii=False),
                   "application/json; charset=utf-8")

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n > 0 else b""

    def _form(self):
        return {k: v[0] for k, v in
                parse_qs(self._body().decode("utf-8", "replace")).items()}

    def _json_body(self):
        try:
            d = json.loads(self._body().decode("utf-8", "replace") or "{}")
            return d if isinstance(d, dict) else {}
        except ValueError:
            return {}

    def _token(self):
        c = SimpleCookie(self.headers.get("Cookie") or "")
        m = c.get("vpngate_session")
        return m.value if m else None

    def _session(self):
        return _get_session(self._token())

    # -- 反代适配（通用化：与域名无关，部署时任意域名反代过来即可） --
    # X-Forwarded-Host 无需使用：本服务从不生成绝对 URL，跳转全是相对路径。
    def _client_ip(self):
        """限速与安全日志的记账 IP：优先 X-Forwarded-For 首个 IP，
        无此头时用连接 IP（直连本机调试即 127.0.0.1，单用户口径不变）。"""
        first = (self.headers.get("X-Forwarded-For") or "").split(",")[0].strip()
        return first or self.client_address[0]

    def _is_https(self):
        """用户侧实际协议：本服务只在回环上跑明文，对外是否 https
        看反代给的 X-Forwarded-Proto（多级代理取首段）。"""
        proto = (self.headers.get("X-Forwarded-Proto") or "").split(",")[0]
        return proto.strip().lower() == "https"

    def _session_cookie(self, value, clear=False):
        """会话 Cookie：不绑 Domain、Path=/；实际协议为 https 时才带 Secure
        （明文直连调试时不带，否则浏览器不肯回送、登不进去）。非清除时带
        Max-Age 做持久 Cookie（无 Max-Age 的会话级 Cookie 在 iOS 上关掉
        浏览器就丢，标签页快照还在、Cookie 没了，只剩陈旧页面假活）。"""
        if clear:
            c = "vpngate_session=; HttpOnly; Path=/; Max-Age=0"
        else:
            c = ("vpngate_session=%s; HttpOnly; Path=/; SameSite=Strict"
                 "; Max-Age=%d" % (value, SESSION_COOKIE_MAX_AGE))
        if self._is_https():
            c += "; Secure"
        return c

    def _require_page(self):
        """页面鉴权：返回 session；未登录/须改密时已发响应并返回 None。"""
        s = self._session()
        if not s:
            self._redirect("/login")
            return None
        if s["must_change"]:
            self._redirect("/change-password")
            return None
        return s

    def _require_api(self):
        s = self._session()
        if not s:
            self._json(401, {"ok": False, "error": "未登录"})
            return None
        if s["must_change"]:
            self._json(403, {"ok": False, "error": "须先改密码",
                             "redirect": "/change-password"})
            return None
        return s

    def _check_csrf(self, s):
        got = self.headers.get("X-CSRF-Token") or ""
        if not hmac.compare_digest(got, s["csrf"]):
            self._json(403, {"ok": False, "error": "CSRF 校验失败，请刷新页面"})
            return False
        return True

    def _badge_args(self):
        status, stale = read_status()
        if stale or not status:
            return "none", ""
        ex = status.get("exit") or {}
        return status.get("state", "none"), country_name(ex.get("country_code"))

    # -- GET --
    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/login":
            if self._session():
                s = self._session()
                self._redirect("/change-password" if s["must_change"] else "/")
            else:
                self._send(200, login_page())
            return
        if path == "/change-password":
            s = self._session()
            if not s:
                self._redirect("/login")
            else:
                self._send(200, change_password_page())
            return
        if path == "/api/status":
            s = self._require_api()
            if s:
                status, stale = read_status()
                ex = (status or {}).get("exit") or {}
                self._json(200, {
                    "ok": True, "daemon_down": bool(stale),
                    "state": (status or {}).get("state"),
                    "exit": (status or {}).get("exit"),
                    "exit_country_name": country_name(ex.get("country_code")),
                    "current_node": (status or {}).get("current_node"),
                    "updated_at": (status or {}).get("updated_at"),
                    "pool_total": (status or {}).get("pool_total"),
                    "pool_refreshed_at": (status or {}).get("pool_refreshed_at"),
                    "pool_next_refresh_at":
                        (status or {}).get("pool_next_refresh_at"),
                    "settings": read_settings()})
            return
        if path in ("/", "/nodes", "/control", "/logs"):
            s = self._require_page()
            if not s:
                return
            status, stale = read_status()
            settings = read_settings()
            bs, bc = self._badge_args()
            if path == "/":
                body = overview_body(status, stale, settings)
                self._send(200, page_shell("总览", "/", s["csrf"], body, bs, bc))
            elif path == "/nodes":
                body = nodes_body(status, stale, settings)
                self._send(200, page_shell("节点", "/nodes", s["csrf"], body, bs, bc))
            elif path == "/control":
                body = control_body(settings, status)
                self._send(200, page_shell("控制", "/control", s["csrf"], body, bs, bc))
            else:
                q = parse_qs(urlparse(self.path).query)
                cls_filter = (q.get("class") or ["all"])[0]
                if cls_filter not in ("all", "switch", "error", "apply"):
                    cls_filter = "all"
                body = logs_body(read_events(), cls_filter)
                self._send(200, page_shell("日志", "/logs", s["csrf"], body, bs, bc))
            return
        self._send(404, "not found", "text/plain; charset=utf-8")

    # -- POST --
    def do_POST(self):
        path = urlparse(self.path).path
        ip = self._client_ip()
        if path == "/login":
            left = _lock_remaining(ip)
            if left:
                security_log(ip, "login_locked")
                self._send(200, login_page(locked_min=(left + 59) // 60))
                return
            form = self._form()
            auth = load_auth()
            if (form.get("username") == auth.get("username", USERNAME)
                    and check_password(auth, form.get("password", ""))):
                _login_succeeded(ip)
                security_log(ip, "login_ok")
                token = _new_session(bool(auth.get("must_change")))
                self._redirect("/change-password" if auth.get("must_change") else "/",
                               {"Set-Cookie": self._session_cookie(token)})
            else:
                locked = _login_failed(ip)
                security_log(ip, "login_fail", "locked" if locked else "")
                self._send(200, login_page(error="用户名或密码不正确"))
            return
        if path == "/logout":
            if self._token():
                _drop_session(self._token())
            security_log(ip, "logout")
            self._redirect("/login", {"Set-Cookie":
                                      self._session_cookie("", clear=True)})
            return
        if path == "/change-password":
            s = self._session()
            if not s:
                self._redirect("/login")
                return
            form = self._form()
            auth = load_auth()
            cur, new, cf = (form.get("current", ""), form.get("new", ""),
                            form.get("confirm", ""))
            err = ""
            if not check_password(auth, cur):
                err = "当前密码不正确"
            elif len(new) < 8:
                err = "新密码至少 8 位"
            elif new != cf:
                err = "两次输入的新密码不一致"
            elif new == cur:
                err = "新密码不能和当前密码相同"
            if err:
                self._send(200, change_password_page(error=err))
                return
            set_password(auth, new)
            s["must_change"] = False
            security_log(ip, "password_changed")
            self._redirect("/")
            return
        if path == "/api/pool-refresh":
            s = self._require_api()
            if not s or not self._check_csrf(s):
                return
            if request_pool_refresh():
                self._json(200, {"ok": True})
            else:
                self._json(200, {"ok": False, "error": "信号文件写入失败"})
            return
        if path == "/api/switch-node":
            s = self._require_api()
            if not s or not self._check_csrf(s):
                return
            data = self._json_body()
            ip = str(data.get("ip", "")).strip()
            status, _stale = read_status()
            ranking = (status or {}).get("pool_ranking") or []
            if not ip or not any(e.get("ip") == ip for e in ranking
                                 if isinstance(e, dict)):
                self._json(200, {"ok": False,
                                 "error": "目标节点不在当前榜单里，请刷新后重试"})
                return
            if request_switch_node(ip):
                self._json(200, {"ok": True})
            else:
                self._json(200, {"ok": False, "error": "信号文件写入失败"})
            return
        if path in ("/api/route-all", "/api/country", "/api/enabled"):
            s = self._require_api()
            if not s or not self._check_csrf(s):
                return
            data = self._json_body()
            if path == "/api/route-all":
                on = bool(data.get("on"))
                rc, out = run_shell("vpngate_route_all_set", "1" if on else "0")
                if rc == 0:
                    self._json(200, {"ok": True})
                else:
                    self._json(200, {"ok": False,
                                     "error": "应用失败，已保留原配置：%s" % out})
                return
            if path == "/api/country":
                cc = str(data.get("country", "")).strip().upper()
                if cc and not (len(cc) == 2 and cc.isalpha()):
                    self._json(200, {"ok": False, "error": "国家码格式不对"})
                    return
                rc, out = run_shell("vpngate_set_country", cc)
                if rc == 0:
                    append_event("出口国家已设为：%s" % country_name(cc))
                    self._json(200, {"ok": True})
                else:
                    self._json(200, {"ok": False, "error": "设置失败：%s" % out})
                return
            on = bool(data.get("on"))
            rc, out = run_shell("vpngate_set_enabled", "1" if on else "0")
            if rc == 0:
                append_event("网关已启用" if on else "网关已停用")
                self._json(200, {"ok": True})
            else:
                self._json(200, {"ok": False, "error": "操作失败：%s" % out})
            return
        if path == "/api/scamalytics":
            # 网页填 Key：凭据只落 scamalytics.key（格式与脚本侧写入口完全
            # 一致），响应只回状态——用户名/Key 不进响应体、不进日志/events。
            s = self._require_api()
            if not s or not self._check_csrf(s):
                return
            data = self._json_body()
            user = str(data.get("username", "")).strip()
            key = str(data.get("key", "")).strip()
            if not user or not key:
                self._json(200, {"ok": False,
                                 "error": "用户名和 API Key 都不能为空"})
                return
            if any(c in user or c in key for c in "\r\n"):
                self._json(200, {"ok": False,
                                 "error": "用户名和 Key 不能含换行"})
                return
            try:
                save_scamalytics_key(user, key)
            except OSError:
                self._json(200, {"ok": False, "error": "写入凭据文件失败"})
                return
            security_log(ip, "scamalytics_key_saved")
            self._json(200, {"ok": True})
            return
        if path == "/api/scamalytics-clear":
            s = self._require_api()
            if not s or not self._check_csrf(s):
                return
            if clear_scamalytics_key():
                security_log(ip, "scamalytics_key_cleared")
                self._json(200, {"ok": True})
            else:
                self._json(200, {"ok": False, "error": "删除凭据文件失败"})
            return
        self._send(404, "not found", "text/plain; charset=utf-8")


def main():
    os.makedirs(DATA_DIR, exist_ok=True)
    load_auth()  # 首次启动生成出厂账号（哈希 + must_change）
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    server.daemon_threads = True
    print("VPNGate 控制台已监听 %s:%d（数据目录 %s）" % (HOST, PORT, DATA_DIR),
          flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
