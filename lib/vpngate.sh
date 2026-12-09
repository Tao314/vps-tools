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

vpngate_write_settings() { # vpngate_write_settings <国家码|""> <端口> <enabled 0|1>：从零生成/覆盖 settings.json（保留未知键），格式与守护进程 load_settings 严格一致
  local country="$1" port="$2" enabled="$3"
  mkdir -p "$VPNGATE_HOME"
  VPNGATE_SETTINGS_FILE="$VPNGATE_SETTINGS" VPNGATE_W_COUNTRY="$country" VPNGATE_W_PORT="$port" VPNGATE_W_ENABLED="$enabled" python3 - <<'PYEOF'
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
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
os.replace(tmp, path)
PYEOF
  chmod 600 "$VPNGATE_SETTINGS" 2>/dev/null || true
}

vpngate_setting() { # vpngate_setting <country|port|enabled> -> 有效设置（settings.json 优先，缺失/非法回退默认，与守护进程同一口径）
  VPNGATE_SETTINGS_FILE="$VPNGATE_SETTINGS" VPNGATE_KEY="$1" python3 - <<'PYEOF'
import json, os, sys
s = {"country": "JP", "port": 17928, "enabled": True}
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
  set_state vpngate_installed 1; set_state vpngate_enabled 1; set_state vpngate_country "$country"; set_state vpngate_port "$port"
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
  echo "设置：出口国家 $(vpngate_setting country | sed 's/^$/不限/')  SOCKS 127.0.0.1:$(vpngate_setting port)  启用：$(vpngate_setting enabled)"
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

vpngate_manage_menu() {
  if ! vpngate_installed; then
    echo "VPNGate 网关还没安装。"
    if confirm "现在安装 VPNGate 网关吗？"; then vpngate_install; fi
    return 0
  fi
  while true; do
    clear 2>/dev/null || true
    echo "== 管理 VPNGate 网关 =="; echo "运行：$(vpngate_running && echo 运行中 || echo 未运行)  国家：$(vpngate_setting country | sed 's/^$/不限/')  SOCKS：127.0.0.1:$(vpngate_setting port)"
    echo "1) 查看状态"
    echo "2) 启动"
    echo "3) 停止"
    echo "4) 重启"
    echo "5) 改出口国家"
    echo "6) 改 SOCKS 端口"
    echo "7) 卸载"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) vpngate_status_view; pause;;
      2) systemctl start "$VPNGATE_SERVICE";; 3) systemctl stop "$VPNGATE_SERVICE";; 4) systemctl restart "$VPNGATE_SERVICE";;
      5) vpngate_set_country; pause;;
      6) vpngate_set_port; pause;;
      7) vpngate_uninstall; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
