#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/hysteria2.sh
# P3 Hysteria2：v2.14.0 官方预编译，默认 30443/UDP，弱网/丢包场景，带 UDP 优化和二维码
# BBR 只影响 TCP，Hy2 是 UDP 不受影响——安装 Hy2 时不提示开 BBR。
set -Eeuo pipefail

HY2_VERSION="2.14.0"
HY2_BIN="/usr/local/bin/hysteria"
HY2_CONFIG="/etc/hysteria/config.yaml"
HY2_SERVICE="hysteria-server"
HY2_DEFAULT_PORT="30443"

hy2_installed() { [[ -x "$HY2_BIN" && -f "$HY2_CONFIG" ]]; }
hy2_running() { systemctl is-active --quiet "$HY2_SERVICE" 2>/dev/null; }

hy2_install() { # hy2_install <域名> <密码> <端口>
  local domain="$1" password="$2" port="${3:-$HY2_DEFAULT_PORT}"
  step "安装 Hysteria2 v${HY2_VERSION}"
  if port_listening "$port" udp; then error "UDP 端口 $port 已被占用，不自动改、不杀进程。"; return 1; fi
  local bin="hysteria-linux-${ARCH_LABEL}"
  local url="https://github.com/apernet/hysteria/releases/download/app/v${HY2_VERSION}/${bin}"
  local workdir; workdir="$(mktemp -d /tmp/hy2-install.XXXXXX)"
  download_verify "$url" "-" "$workdir/hysteria" || { rm -rf "$workdir"; return 1; }
  if [[ "$DRY_RUN" != "1" ]]; then
    install -m 755 "$workdir/hysteria" "$HY2_BIN"
    mkdir -p /etc/hysteria
    cat > /tmp/hy2-config.yaml <<EOF
listen: :${port}
tls:
  cert: ${VPS_TOOLS_CERTS}/${domain}.crt
  key: ${VPS_TOOLS_CERTS}/${domain}.key
auth:
  type: password
  password: ${password}
masquerade:
  type: proxy
  proxy:
    url: https://127.0.0.1
    rewriteHost: true
EOF
    validate_yaml /tmp/hy2-config.yaml || { error "配置校验失败，未写入。"; rm -rf "$workdir"; return 1; }
    atomic_write "$HY2_CONFIG" /tmp/hy2-config.yaml
    cat > "/etc/systemd/system/${HY2_SERVICE}.service" <<EOF
[Unit]
Description=Hysteria2 Server
After=network.target
[Service]
Type=simple
ExecStart=$HY2_BIN server -c $HY2_CONFIG
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
    # UDP 优化（只做 Hy2 需要的接收缓冲，不做整套系统网络优化）
    printf 'net.core.rmem_max=26214400\nnet.core.wmem_max=26214400\n' > /etc/sysctl.d/99-hysteria-udp.conf
    sysctl -p /etc/sysctl.d/99-hysteria-udp.conf 2>/dev/null || true
    systemctl daemon-reload; systemctl enable --now "$HY2_SERVICE"
  fi
  set_state hy2_installed 1; set_state hy2_port "$port"; set_state hy2_password "$password"; set_state hy2_domain "$domain"
  hy2_client_config "$domain" "$password" "$port"
  rm -rf "$workdir"; info "Hysteria2 安装完成：$domain:$port（UDP）"
}

hy2_client_config() { # hy2_client_config <域名> <密码> <端口>
  local domain="$1" password="$2" port="$3" name uri png
  name="$(node_name Hysteria2 "$domain")"
  uri="hysteria2://${password}@${domain}:${port}/?sni=${domain}&insecure=0#${name}"
  png="${VPS_TOOLS_CLIENTS}/hy2-${domain}.png"
  printf '%s\n' "$uri" > "${VPS_TOOLS_CLIENTS}/hy2-${domain}.txt"; chmod 600 "${VPS_TOOLS_CLIENTS}/hy2-${domain}.txt"
  set_state hy2_uri "$uri"
  echo "Hysteria2 客户端名称：$name"; echo "分享链接：$uri"
  show_qr "$uri" "$png"
}

hy2_uninstall() {
  step "卸载 Hysteria2（只删 Hy2 自己的服务/配置/二进制）"
  backup_file "$HY2_CONFIG" "uninstall-hy2"
  echo "将删：$HY2_BIN、$HY2_CONFIG、${HY2_SERVICE}.service"; echo "保留：证书、/opt/vps-tools/、其他协议"
  confirm "确认卸载 Hysteria2 吗？" || return 1
  if [[ "$DRY_RUN" != "1" ]]; then systemctl disable --now "$HY2_SERVICE" 2>/dev/null || true; rm -f "$HY2_BIN" "$HY2_CONFIG" "/etc/systemd/system/${HY2_SERVICE}.service"; systemctl daemon-reload; fi
  set_state hy2_installed 0; info "Hysteria2 已卸载。"
}

hy2_manage_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 管理 Hysteria2 =="; echo "已安装：$(hy2_installed && echo 是 || echo 否)  运行：$(hy2_running && echo 运行中 || echo 未运行)  端口：$(get_state hy2_port)"
    echo "1) 查看状态  2) 启动  3) 停止  4) 重启  5) 改密码  6) 改域名  7) 改端口  8) 客户端配置（URI/二维码）  9) 检查修复  10) 卸载  0) 返回"
    read -rp "选： " c
    case "$c" in
      1) systemctl status "$HY2_SERVICE" --no-pager 2>/dev/null || echo "未安装或无 systemd 状态。"; echo "端口：$(port_status_line "$(get_state hy2_port)" udp) / $(firewall_check "$(get_state hy2_port)")"; pause;;
      2) systemctl start "$HY2_SERVICE";; 3) systemctl stop "$HY2_SERVICE";; 4) systemctl restart "$HY2_SERVICE";;
      5) pw="$(password_prompt Hysteria2)"; set_state hy2_password "$pw"; hy2_client_config "$(get_state domain)" "$pw" "$(get_state hy2_port)"; pause;;
      6) read -rp "新域名： " d; set_state domain "$d"; regenerate_all_clients; pause;;
      7) read -rp "新端口： " p; valid_port "$p" && set_state hy2_port "$p" && info "端口已改，请重启 Hysteria2 生效。" || error "端口无效。"; pause;;
      8) hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(get_state hy2_port)"; pause;;
      9) hy2_installed && validate_yaml "$HY2_CONFIG" && info "配置校验通过。" || error "配置或安装有问题，见诊断菜单。"; pause;;
      10) hy2_uninstall; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
