#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/takeover.sh
# 接管已安装工具：先检测列出，能认出的直接接管，认不出的先报再选，坏了的进诊断。
# 先备份再动手；密码读不到重输，不自动生成；端口被占不自动杀进程。
set -Eeuo pipefail

takeover_detect() {
  echo "--- 检测已安装工具 ---"
  echo "Trojan：二进制 $( [[ -x /usr/local/bin/trojan ]] && echo 有 || echo 无 )  配置 $( [[ -f /etc/trojan/config.json ]] && echo 有 || echo 无 )  服务 $( systemctl cat trojan.service >/dev/null 2>&1 && echo 有 || echo 无 )  运行 $( systemctl is-active --quiet trojan.service 2>/dev/null && echo 是 || echo 否 )"
  echo "Xray：二进制 $( [[ -x /usr/local/bin/xray ]] && echo 有 || echo 无 )  配置 $( [[ -f /usr/local/etc/xray/config.json ]] && echo 有 || echo 无 )  服务 $( systemctl cat xray.service >/dev/null 2>&1 && echo 有 || echo 无 )  运行 $( systemctl is-active --quiet xray.service 2>/dev/null && echo 是 || echo 否 )"
  echo "Hysteria2：二进制 $( [[ -x /usr/local/bin/hysteria ]] && echo 有 || echo 无 )  配置 $( [[ -f /etc/hysteria/config.yaml ]] && echo 有 || echo 无 )  服务 $( systemctl cat hysteria-server.service >/dev/null 2>&1 && echo 有 || echo 无 )  运行 $( systemctl is-active --quiet hysteria-server.service 2>/dev/null && echo 是 || echo 否 )"
  echo "旧脚本特征：/usr/local/bin/trojan、/usr/local/bin/hysteria、/etc/trojan/config.json、/etc/hysteria/config.yaml、systemd 服务。"
}

takeover_trojan() {
  step "接管 Trojan"
  [[ -f /etc/trojan/config.json ]] || { error "没找到 /etc/trojan/config.json，接管不了。"; return 1; }
  backup_file /etc/trojan/config.json "takeover"
  local port domain pw
  port="$(python3 -c "import json; print(json.load(open('/etc/trojan/config.json')).get('local_port',''))" 2>/dev/null || echo "")"
  pw="$(python3 -c "import json; p=json.load(open('/etc/trojan/config.json')).get('password',[]); print(p[0] if p else '')" 2>/dev/null || echo "")"
  domain="$(get_state domain)"
  [[ -n "$port" ]] && set_state trojan_port "$port"
  if [[ -n "$pw" ]]; then set_state trojan_password "$pw"; else warn "旧配置读不到密码，请重输（不自动生成）。"; pw="$(password_prompt Trojan)"; set_state trojan_password "$pw"; fi
  [[ -n "$domain" ]] || { read -rp "域名： " domain; set_state domain "$domain"; }
  set_state trojan_installed 1; set_state trojan_domain "$domain"
  info "Trojan 已接管：端口 $port，服务保持原样运行，客户端配置不变（密码沿用旧配置）。"
}

takeover_hy2() {
  step "接管 Hysteria2"
  [[ -f /etc/hysteria/config.yaml ]] || { error "没找到 /etc/hysteria/config.yaml，接管不了。"; return 1; }
  backup_file /etc/hysteria/config.yaml "takeover"
  local port pw domain
  port="$(grep -E '^listen:' /etc/hysteria/config.yaml 2>/dev/null | grep -oE '[0-9]+' | tail -1)"
  pw="$(grep -A2 -E 'password:' /etc/hysteria/config.yaml 2>/dev/null | grep -oE '[0-9A-Za-z]+' | tail -1)"
  domain="$(get_state domain)"
  [[ -n "$port" ]] && set_state hy2_port "$port"
  if [[ -n "$pw" ]]; then set_state hy2_password "$pw"; else warn "旧配置读不到密码，请重输。"; pw="$(password_prompt Hysteria2)"; set_state hy2_password "$pw"; fi
  [[ -n "$domain" ]] || { read -rp "域名： " domain; set_state domain "$domain"; }
  set_state hy2_installed 1; set_state hy2_domain "$domain"
  info "Hysteria2 已接管：端口 $port，服务保持原样运行。"
}

takeover_xray() {
  step "接管 Xray"
  [[ -f /usr/local/etc/xray/config.json ]] || { error "没找到 Xray 配置，接管不了。"; return 1; }
  backup_file /usr/local/etc/xray/config.json "takeover"
  local port uuid domain
  port="$(python3 -c "import json; print(json.load(open('/usr/local/etc/xray/config.json'))['inbounds'][0].get('port',''))" 2>/dev/null || echo "")"
  uuid="$(python3 -c "import json; print(json.load(open('/usr/local/etc/xray/config.json'))['inbounds'][0]['settings']['clients'][0].get('id',''))" 2>/dev/null || echo "")"
  domain="$(get_state domain)"; [[ -n "$domain" ]] || { read -rp "域名： " domain; set_state domain "$domain"; }
  [[ -n "$port" ]] && set_state xray_port "$port"; [[ -n "$uuid" ]] && set_state xray_uuid "$uuid"
  set_state xray_installed 1; set_state xray_domain "$domain"
  info "Xray 已接管：端口 $port，服务保持原样运行。"
}

takeover_diagnose() {
  echo "--- 诊断损坏的安装 ---"
  for b in trojan xray hysteria; do
    if [[ -x "/usr/local/bin/$b" ]] && ! systemctl cat "${b}.service" >/dev/null 2>&1 && ! systemctl cat "hysteria-server.service" >/dev/null 2>&1; then echo "$b：二进制在、服务不在——可能装了一半。"; fi
  done
  trojan_installed && validate_json "$TROJAN_CONFIG" && echo "Trojan 配置校验通过。" || echo "Trojan 配置校验不过或未安装。"
  xray_installed && validate_json "$XRAY_CONFIG" && echo "Xray 配置校验通过。" || echo "Xray 配置校验不过或未安装。"
  hy2_installed && validate_yaml "$HY2_CONFIG" && echo "Hysteria2 配置校验通过。" || echo "Hysteria2 配置校验不过或未安装。"
  echo "修复还是干净重装？重装前先备份（菜单里选对应协议的重装/卸载再装）。"
}

takeover_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 接管已安装工具 =="
    takeover_detect
    echo "1) 检测并列出已安装的工具"
    echo "2) 接管 Trojan"
    echo "3) 接管 Hysteria2"
    echo "4) 接管 Xray"
    echo "5) 诊断损坏的安装"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) takeover_detect; pause;;
      2) takeover_trojan; pause;;
      3) takeover_hy2; pause;;
      4) takeover_xray; pause;;
      5) takeover_diagnose; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
