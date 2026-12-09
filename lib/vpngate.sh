#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/vpngate.sh
# VPNGate 住宅网关：守护进程本体在 lib/vpngate.py（纯标准库），本文件只管
# 安装/卸载/systemd 单元/设置与状态——守护进程读 settings.json 干活，
# 本文件改设置统一走「set_state -> 重写 settings.json -> 重启服务」一条链，
# state.conf 是脚本侧的唯一事实源，settings.json 只是它的投影，不双向同步。
set -Eeuo pipefail

VPNGATE_SERVICE="vpngate-gw"
VPNGATE_UNIT="/etc/systemd/system/${VPNGATE_SERVICE}.service"
VPNGATE_HOME="${VPS_TOOLS_DIR}/vpngate"
VPNGATE_SETTINGS="${VPNGATE_HOME}/settings.json"
VPNGATE_STATUS="${VPNGATE_HOME}/status.json"
VPNGATE_DEFAULT_COUNTRY="JP"
VPNGATE_DEFAULT_PORT="17928"
# 本文件所在目录：systemd 单元的 ExecStart 要指向整包里的守护进程文件
VPNGATE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo /usr/local/share/vps-tools/lib)"
VPNGATE_DAEMON="${VPNGATE_LIB_DIR}/vpngate.py"

vpngate_installed() { [[ "$(get_state vpngate_installed)" = "1" || -f "$VPNGATE_UNIT" ]]; }
vpngate_running() { systemctl is-active --quiet "$VPNGATE_SERVICE" 2>/dev/null; }

vpngate_write_settings() { # vpngate_write_settings <国家码|""> <端口> <enabled 0|1> [route_all 0|1]：从零生成/覆盖 settings.json（保留未知键），格式与守护进程 load_settings 严格一致；route_all 缺省 = 保持现值（settings 优先、默认关），守护进程不读这个键、只供接线与控制台看
  local country="$1" port="$2" enabled="$3" route_all="${4:-$(vpngate_setting route_all)}"
  mkdir -p "$VPNGATE_HOME"
  VPNGATE_SETTINGS_FILE="$VPNGATE_SETTINGS" VPNGATE_W_COUNTRY="$country" VPNGATE_W_PORT="$port" VPNGATE_W_ENABLED="$enabled" VPNGATE_W_ROUTE_ALL="$route_all" python3 - <<'PYEOF'
import json, os
path = os.environ["VPNGATE_SETTINGS_FILE"]
data = {}
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        data = {}
except Exception:
    data = {}
data["country"] = os.environ.get("VPNGATE_W_COUNTRY", "JP")
data["port"] = int(os.environ.get("VPNGATE_W_PORT", "17928"))
data["enabled"] = os.environ.get("VPNGATE_W_ENABLED", "1") == "1"
data["route_all"] = os.environ.get("VPNGATE_W_ROUTE_ALL", "0") == "1"
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
os.replace(tmp, path)
PYEOF
  chmod 600 "$VPNGATE_SETTINGS" 2>/dev/null || true
}

vpngate_setting() { # vpngate_setting <country|port|enabled|route_all> -> 有效设置（settings.json 优先，缺失/非法回退默认，与守护进程同一口径；route_all 默认关）
  VPNGATE_SETTINGS_FILE="$VPNGATE_SETTINGS" VPNGATE_KEY="$1" python3 - <<'PYEOF'
import json, os, sys
s = {"country": "JP", "port": 17928, "enabled": True, "route_all": False}
try:
    with open(os.environ["VPNGATE_SETTINGS_FILE"], encoding="utf-8") as f:
        raw = json.load(f)
    if isinstance(raw, dict):
        c = raw.get("country", s["country"])
        if isinstance(c, str) and (c.strip() == "" or (len(c.strip()) == 2 and c.strip().isalpha())):
            s["country"] = c.strip().upper()
        p = raw.get("port", s["port"])
        if isinstance(p, int) and not isinstance(p, bool) and 1 <= p <= 65535:
            s["port"] = p
        if isinstance(raw.get("enabled"), bool):
            s["enabled"] = raw["enabled"]
        if isinstance(raw.get("route_all"), bool):
            s["route_all"] = raw["route_all"]
except Exception:
    pass
v = s[os.environ["VPNGATE_KEY"]]
print(("1" if v else "0") if isinstance(v, bool) else v)
PYEOF
}

vpngate_restart_if_running() {
  if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] 若 $VPNGATE_SERVICE 在跑则 systemctl restart $VPNGATE_SERVICE"; return 0; fi
  if vpngate_running; then
    systemctl restart "$VPNGATE_SERVICE" 2>/dev/null && info "VPNGate 网关已重启，新设置生效。" || warn "VPNGate 网关重启失败，请手动重启。"
  fi
}

vpngate_install() {
  step "安装 VPNGate 住宅网关（守护进程 + systemd 单元 $VPNGATE_SERVICE）"
  local country port
  country="$(get_state vpngate_country)"; [[ -n "$country" ]] || country="$VPNGATE_DEFAULT_COUNTRY"
  port="$(get_state vpngate_port)"; [[ -n "$port" ]] || port="$VPNGATE_DEFAULT_PORT"
  valid_port "$port" || { error "state 里的 vpngate_port 不是合法端口：$port"; return 1; }
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 检查依赖 openvpn / python3（缺 openvpn 时 apt-get install -y openvpn）"
  else
    command -v python3 >/dev/null 2>&1 || { error "未装 python3，守护进程跑不了，请先装依赖。"; return 1; }
    if ! command -v openvpn >/dev/null 2>&1; then
      info "未装 openvpn，开始安装…"
      export DEBIAN_FRONTEND=noninteractive
      apt-get update && apt-get install -y openvpn || { error "openvpn 安装失败。"; return 1; }
    fi
  fi
  mkdir -p "$VPNGATE_HOME"
  vpngate_write_settings "$country" "$port" 1
  info "设置已写入 $VPNGATE_SETTINGS（国家 ${country}、SOCKS 127.0.0.1:${port}、已启用）"
  local unit_content
  unit_content="[Unit]
Description=VPNGate 住宅网关（本地 SOCKS 住宅出口）
After=network.target
[Service]
Type=simple
Environment=VPNGATE_DIR=${VPNGATE_HOME}
ExecStart=/usr/bin/python3 ${VPNGATE_DAEMON}
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target"
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 将写入 $VPNGATE_UNIT 并 systemctl daemon-reload; systemctl enable --now $VPNGATE_SERVICE，单元内容："
    printf '%s\n' "$unit_content"
  else
    printf '%s\n' "$unit_content" > "$VPNGATE_UNIT"
    systemctl daemon-reload; systemctl enable --now "$VPNGATE_SERVICE"
  fi
  set_state vpngate_installed 1; set_state vpngate_enabled 1; set_state vpngate_country "$country"; set_state vpngate_port "$port"; set_state vpngate_route_all "$(vpngate_setting route_all)"
  info "VPNGate 网关安装完成：SOCKS 127.0.0.1:${port}（只绑本机，上层核心把命中规则的流量递过来即可）"
}

vpngate_uninstall() {
  step "卸载 VPNGate 网关（只删 systemd 单元与服务，保留 $VPNGATE_HOME 设置与缓存）"
  backup_file "$VPNGATE_SETTINGS" "uninstall-vpngate"
  echo "将删：$VPNGATE_UNIT（服务 $VPNGATE_SERVICE）"; echo "保留：$VPNGATE_HOME/（settings/缓存/状态）、其他协议、/opt/vps-tools/"
  confirm "确认卸载 VPNGate 网关吗？" || return 1
  if [[ "$DRY_RUN" != "1" ]]; then systemctl disable --now "$VPNGATE_SERVICE" 2>/dev/null || true; rm -f "$VPNGATE_UNIT"; systemctl daemon-reload; fi
  set_state vpngate_installed 0; set_state vpngate_enabled 0; info "VPNGate 网关已卸载。"
}

vpngate_set_country() { # vpngate_set_country [国家码]：无参时询问；空 = 不限国家；改完重写 settings 并重启
  local cc="${1:-}"
  if [[ -z "${1+x}" ]]; then
    read -rp "出口国家（两位码如 JP/KR，留空 = 不限国家）： " cc
  fi
  cc="$(printf '%s' "$cc" | tr 'a-z' 'A-Z')"
  if [[ -n "$cc" ]] && ! [[ "$cc" =~ ^[A-Z]{2}$ ]]; then error "国家码格式不对：应为两位字母（如 JP）或留空不限。"; return 1; fi
  set_state vpngate_country "$cc"
  vpngate_write_settings "$cc" "$(vpngate_setting port)" "$(vpngate_setting enabled)"
  info "出口国家已设为：${cc:-不限}"
  vpngate_restart_if_running
}

vpngate_set_port() { # vpngate_set_port [端口]：无参时询问；SOCKS 只绑 127.0.0.1，改完重写 settings 并重启
  local p="${1:-}"
  if [[ -z "${1+x}" ]]; then
    read -rp "SOCKS 端口（默认 $VPNGATE_DEFAULT_PORT）： " p
    p="${p:-$VPNGATE_DEFAULT_PORT}"
  fi
  valid_port "$p" || { error "端口无效。"; return 1; }
  set_state vpngate_port "$p"
  vpngate_write_settings "$(vpngate_setting country)" "$p" "$(vpngate_setting enabled)"
  info "SOCKS 端口已设为：127.0.0.1:$p"
  vpngate_restart_if_running
}

vpngate_status_view() {
  echo "已安装：$(vpngate_installed && echo 是 || echo 否)  运行：$(vpngate_running && echo 运行中 || echo 未运行)"
  echo "设置：出口国家 $(vpngate_setting country | sed 's/^$/不限/')  SOCKS 127.0.0.1:$(vpngate_setting port)  启用：$(vpngate_setting enabled)  全部流量走住宅出口：$([[ "$(vpngate_route_all)" = "1" ]] && echo 开 || echo 关)"
  if [[ -f "$VPNGATE_STATUS" ]]; then
    VPNGATE_STATUS_FILE="$VPNGATE_STATUS" python3 - <<'PYEOF'
import json, os
try:
    s = json.load(open(os.environ["VPNGATE_STATUS_FILE"], encoding="utf-8"))
except Exception:
    print("状态：status.json 解析失败")
    raise SystemExit
node = s.get("current_node") or {}
exit_ = s.get("exit") or {}
pool = s.get("pool_residential_by_country") or {}
print("网关状态：%s" % s.get("state"))
if node:
    print("当前节点：%s（%s，%s）" % (node.get("hostname"), node.get("ip"), node.get("country_code")))
if exit_:
    print("当前出口：%s（%s，%s，住宅=%s）" % (exit_.get("ip"), exit_.get("country_code"), exit_.get("isp"), exit_.get("residential")))
print("节点池：共 %s 个，住宅分布 %s" % (s.get("pool_total"), pool))
PYEOF
  else
    echo "状态：守护进程还没上报（$VPNGATE_STATUS 不存在）"
  fi
}

# ================= 全量接线总开关（第二步：核心接线） =================
# route_all 是 v1 唯一的接线开关：开 = 客户端全部流量经网关 SOCKS 走住宅出口，关 = 全部不接。
# 逐条规则（按域名/IP/网段分流）是 v2 的事，设计保留在 docs/vpngate-console-spec.md，本步不实现。
# 开关的事实源是 state 的 vpngate_route_all，vpngate_write_settings 时投影进 settings.json 的 route_all 键；
# 守护进程不读这个键（隧道照旧按 enabled 保持热备），拨动开关只重写核心接线、切换即时生效。
# 失败口径：开关开着而隧道断了，流量宁可失败也不许回落直连——接线生成时不给任何直连兜底。
vpngate_route_all() { # -> 1/0：state 的 vpngate_route_all（脚本侧事实源）
  [[ "$(get_state vpngate_route_all)" = "1" ]] && echo 1 || echo 0
}

vpngate_socks_port() { # -> 网关 SOCKS 端口（settings.json 投影，缺失回退默认 17928）
  vpngate_setting port
}

vpngate_gateway_active() { # -> 0=网关在 state 里是启用状态且 SOCKS 端口合法（接线意义上的“开”）
  [[ "$(get_state vpngate_enabled)" = "1" ]] || return 1
  valid_port "$(vpngate_socks_port)"
}

vpngate_apply() { # vpngate_apply：按总开关把接线写进/撤出已装核心（Xray 走 xray_vpngate_apply、Hy2 走 hy2_vpngate_apply）；mode=on 当且仅当 网关启用 && route_all 开。守护进程只提供 SOCKS 口，不重启。开态先取本机公网 IP（public_ip 惯例：state 缓存 -> 云元数据 -> 公网回显）生成管理面直连豁免，取不到合法 IP 就整单中止、两边配置都不动（宁可不接线，也不接出一条会冻住控制台的线）。
  step "应用全量接线到 Xray / Hysteria2"
  local port mode="off" failed=0 did=0 self_ip=""
  port="$(vpngate_socks_port)"
  if vpngate_gateway_active && [[ "$(vpngate_route_all)" = "1" ]]; then mode="on"; fi
  if [[ "$mode" = "on" && "$DRY_RUN" != "1" ]]; then
    self_ip="$(public_ip || true)"
    if ! valid_ipv4 "$self_ip"; then
      error "取不到本机公网 IP，无法生成管理面直连豁免规则，接线未动（两边旧配置保留）；确认公网 IP 可获取后重试。"
      return 1
    fi
  fi
  if [[ -n "${XRAY_CONFIG:-}" && -f "$XRAY_CONFIG" ]] && declare -F xray_vpngate_apply >/dev/null 2>&1; then
    did=1; xray_vpngate_apply "$mode" "$port" "$self_ip" || failed=1
  fi
  if [[ -n "${HY2_CONFIG:-}" && -f "$HY2_CONFIG" ]] && declare -F hy2_vpngate_apply >/dev/null 2>&1; then
    did=1; hy2_vpngate_apply "$mode" "$port" "$self_ip" || failed=1
  fi
  if [[ "$did" = "0" ]]; then warn "没找到 Xray / Hysteria2 的配置文件，没有可接线的核心（先装协议再拨开关）。"; return 0; fi
  if [[ "$failed" != "0" ]]; then error "至少一个核心接线失败，失败的那边旧配置已保留、没有重启。"; return 1; fi
  info "接线处理完成（VPNGate 守护进程只提供 SOCKS 口，不用重启）。"
}

vpngate_set_enabled() { # vpngate_set_enabled <0|1>：网关启停的写入口——与改国家/改端口同一条投影链（set_state -> 重写 settings.json -> 在跑才重启）；控制台（第三步）也调这个函数，不许直接改 settings.json 的 enabled
  local v="$1"
  [[ "$v" = "1" || "$v" = "0" ]] || { error "enabled 只接受 0 或 1。"; return 1; }
  set_state vpngate_enabled "$v"
  vpngate_write_settings "$(vpngate_setting country)" "$(vpngate_setting port)" "$v"
  if [[ "$v" = "1" ]]; then info "VPNGate 网关已启用。"; else info "VPNGate 网关已停用（隧道将拆除）。"; fi
  vpngate_restart_if_running
}

vpngate_route_all_set() { # vpngate_route_all_set <0|1>：总开关的唯一写入口——写 state -> 投影 settings.json -> 立即 apply；控制台（第三步）也调这个函数，不许绕过它直接改键
  local v="$1"
  [[ "$v" = "1" || "$v" = "0" ]] || { error "route_all 只接受 0 或 1。"; return 1; }
  set_state vpngate_route_all "$v"
  vpngate_write_settings "$(vpngate_setting country)" "$(vpngate_setting port)" "$(vpngate_setting enabled)" "$v"
  if [[ "$v" = "1" ]]; then info "全部流量走住宅出口：已开（开关开着而隧道断了，流量会失败、不会回落直连）"; else info "全部流量走住宅出口：已关"; fi
  local rc=0
  vpngate_apply || rc=$?
  # 配置应用事件：与控制台共用同一份 events.log（格式 "YYYY-MM-DD HH:MM:SS <一句话>"，
  # 类别固定「配置应用」）；route_all 的事件只在这里写，控制台不重复记。
  printf '%s route_all 总开关：%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$([[ "$v" = "1" ]] && echo '开（全部流量走住宅出口）' || echo '关（全部直连）')" >> "${VPNGATE_HOME}/events.log" 2>/dev/null || true
  return $rc
}

vpngate_route_all_toggle() { # 拨动总开关（函数保留：运行期操作已收归网页控制台，本函数不再挂管理菜单）
  if [[ "$(vpngate_route_all)" = "1" ]]; then vpngate_route_all_set 0; else vpngate_route_all_set 1; fi
}

# ================= 网页控制台（第三步：lib/vpngate_console.py） =================
# 控制台是单文件 Python 标准库服务，只绑 127.0.0.1:17930，对外靠子域名反代（部署环节处理）。
# 它只读写 VPNGATE_HOME 下的数据文件，状态类写操作一律回调本文件的既有入口
# （vpngate_route_all_set / vpngate_set_country / vpngate_set_enabled），不在此另开写路径；
# 唯一例外是凭据文件 scamalytics.key：控制台直接写、与 vpngate_set_scamalytics 同格式同文件。
VPNGATE_CONSOLE_SERVICE="vpngate-console"
VPNGATE_CONSOLE_UNIT="/etc/systemd/system/${VPNGATE_CONSOLE_SERVICE}.service"
VPNGATE_CONSOLE_DEFAULT_PORT="17930"
VPNGATE_CONSOLE_PY="${VPNGATE_LIB_DIR}/vpngate_console.py"

vpngate_console_installed() { [[ "$(get_state vpngate_console_installed)" = "1" || -f "$VPNGATE_CONSOLE_UNIT" ]]; }
vpngate_console_running() { systemctl is-active --quiet "$VPNGATE_CONSOLE_SERVICE" 2>/dev/null; }
vpngate_console_port() { local p; p="$(get_state vpngate_console_port)"; [[ -n "$p" ]] && echo "$p" || echo "$VPNGATE_CONSOLE_DEFAULT_PORT"; }

vpngate_console_install() {
  step "安装 VPNGate 网页控制台（systemd 单元 $VPNGATE_CONSOLE_SERVICE，只绑 127.0.0.1）"
  local port; port="$(vpngate_console_port)"
  valid_port "$port" || { error "state 里的 vpngate_console_port 不是合法端口：$port"; return 1; }
  [[ -f "$VPNGATE_CONSOLE_PY" ]] || { error "找不到控制台程序 $VPNGATE_CONSOLE_PY，整包不完整。"; return 1; }
  if [[ "$DRY_RUN" != "1" ]]; then command -v python3 >/dev/null 2>&1 || { error "未装 python3，控制台跑不了，请先装依赖。"; return 1; }; fi
  local unit_content
  unit_content="[Unit]
Description=VPNGate 网关网页控制台（只绑回环，对外靠反代）
After=network.target
[Service]
Type=simple
Environment=VPNGATE_DIR=${VPNGATE_HOME}
Environment=VPNGATE_CONSOLE_PORT=${port}
ExecStart=/usr/bin/python3 ${VPNGATE_CONSOLE_PY}
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target"
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 将写入 $VPNGATE_CONSOLE_UNIT 并 systemctl daemon-reload; systemctl enable --now $VPNGATE_CONSOLE_SERVICE，单元内容："
    printf '%s\n' "$unit_content"
  else
    printf '%s\n' "$unit_content" > "$VPNGATE_CONSOLE_UNIT"
    systemctl daemon-reload; systemctl enable --now "$VPNGATE_CONSOLE_SERVICE"
  fi
  set_state vpngate_console_installed 1; set_state vpngate_console_port "$port"
  info "控制台已安装：本机 http://127.0.0.1:${port}（只绑回环，对外访问需配子域名反代；首次登录 allen314/allen314，登录后强制改密）"
}

vpngate_console_uninstall() {
  step "卸载 VPNGate 网页控制台（只删 systemd 单元与服务，保留 $VPNGATE_HOME 数据与账号）"
  echo "将删：$VPNGATE_CONSOLE_UNIT（服务 $VPNGATE_CONSOLE_SERVICE）"; echo "保留：$VPNGATE_HOME/（settings/状态/日志/控制台账号哈希）"
  confirm "确认卸载网页控制台吗？" || return 1
  if [[ "$DRY_RUN" != "1" ]]; then systemctl disable --now "$VPNGATE_CONSOLE_SERVICE" 2>/dev/null || true; rm -f "$VPNGATE_CONSOLE_UNIT"; systemctl daemon-reload; fi
  set_state vpngate_console_installed 0; info "网页控制台已卸载。"
}

vpngate_console_status_view() {
  echo "控制台：已安装：$(vpngate_console_installed && echo 是 || echo 否)  运行：$(vpngate_console_running && echo 运行中 || echo 未运行)  地址：http://127.0.0.1:$(vpngate_console_port)（只绑回环）"
}

vpngate_set_scamalytics() { # 脚本侧写入口（与网页控制台共写同一份 scamalytics.key，格式一致）：把 Scamalytics 用户名/Key 写进数据目录 scamalytics.key（两行纯文本、0600）；Key 用静默读入不回显、不进 state/settings.json、不进仓库；守护进程每轮刷新热读此文件，无文件/删文件 = 功能关闭。日常填 Key 走网页控制台，本函数保留作部署/应急入口，不再挂管理菜单
  local user key
  read -rp "Scamalytics 用户名： " user
  read -rsp "Scamalytics API Key（输入不回显）： " key; echo
  if [[ -z "$user" || -z "$key" ]]; then error "用户名和 Key 都不能为空，未写入。"; return 1; fi
  mkdir -p "$VPNGATE_HOME"
  printf '%s\n%s\n' "$user" "$key" > "${VPNGATE_HOME}/scamalytics.key"
  chmod 600 "${VPNGATE_HOME}/scamalytics.key"
  echo "已写入 ${VPNGATE_HOME}/scamalytics.key（权限 600）。守护进程下轮刷新起生效：榜单候选补查欺诈分（缓存 7 天、每轮新查上限 10），fraud >= 50 的节点按高风险过滤；删除该文件即关闭。"
}

vpngate_manage_menu() {
  if ! vpngate_installed; then
    echo "VPNGate 网关还没安装。"
    if confirm "现在安装 VPNGate 网关吗？"; then vpngate_install; fi
    return 0
  fi
  while true; do
    clear 2>/dev/null || true
    echo "== 管理 VPNGate 网关 =="; echo "运行：$(vpngate_running && echo 运行中 || echo 未运行)  国家：$(vpngate_setting country | sed 's/^$/不限/')  SOCKS：127.0.0.1:$(vpngate_setting port)  全部流量走住宅出口：$([[ "$(vpngate_route_all)" = "1" ]] && echo 开 || echo 关)  控制台：$(vpngate_console_installed && echo "已装 127.0.0.1:$(vpngate_console_port)" || echo 未装)"
    echo "（命令行只做部署：安装/卸载/服务/状态；运行期操作——总开关、出口国家、网关启停、Scamalytics 填 Key——请用网页控制台）"
    echo "1) 查看状态"
    echo "2) 启动"
    echo "3) 停止"
    echo "4) 重启"
    echo "5) 改 SOCKS 端口"
    echo "6) 卸载"
    echo "7) 安装网页控制台"
    echo "8) 卸载网页控制台"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) vpngate_status_view; vpngate_console_status_view; pause;;
      2) systemctl start "$VPNGATE_SERVICE";; 3) systemctl stop "$VPNGATE_SERVICE";; 4) systemctl restart "$VPNGATE_SERVICE";;
      5) vpngate_set_port; pause;;
      6) vpngate_uninstall; pause;;
      7) vpngate_console_install; pause;;
      8) vpngate_console_uninstall; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
