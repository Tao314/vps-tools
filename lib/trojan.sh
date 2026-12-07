#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/trojan.sh
# P1 Trojan：Trojan-GFW 1.16.0 官方预编译，默认 10443/TCP，回落 127.0.0.1:80
set -Eeuo pipefail

TROJAN_VERSION="1.16.0"
TROJAN_BIN="/usr/local/bin/trojan"
TROJAN_CONFIG="/etc/trojan/config.json"
TROJAN_SERVICE="/etc/systemd/system/trojan.service"
TROJAN_DEFAULT_PORT="10443"

trojan_installed() { [[ -x "$TROJAN_BIN" && -f "$TROJAN_CONFIG" ]]; }
trojan_running() { systemctl is-active --quiet trojan.service 2>/dev/null; }

trojan_install() { # trojan_install <域名> <密码> <端口>
  local domain="$1" password="$2" port="${3:-$TROJAN_DEFAULT_PORT}"
  step "安装 Trojan-GFW v${TROJAN_VERSION}"
  if port_listening "$port" tcp; then error "端口 $port 已被占用，不自动改、不杀进程，请换端口或先停掉占用进程。"; return 1; fi
  local arch="amd64"; [[ "$ARCH_LABEL" = "arm64" ]] && { error "Trojan-GFW 官方无 arm64 预编译包，暂不支持该架构。"; return 1; }
  local url="https://github.com/trojan-gfw/trojan/releases/download/v${TROJAN_VERSION}/trojan-${TROJAN_VERSION}-linux-${arch}.tar.xz"
  local workdir; workdir="$(mktemp -d /tmp/trojan-install.XXXXXX)"
  # 上游 release 页不提供稳定 SHA256 文件：下载后只做格式校验，见 README 说明
  download_verify "$url" "-" "$workdir/trojan.tar.xz" || { rm -rf "$workdir"; return 1; }
  if [[ "$DRY_RUN" != "1" ]]; then
    tar -xf "$workdir/trojan.tar.xz" -C "$workdir"
    install -m 755 "$workdir/trojan/trojan" "$TROJAN_BIN"
    mkdir -p /etc/trojan
    cat > /tmp/trojan-config.json <<EOF
{
  "run_type": "server",
  "local_addr": "0.0.0.0",
  "local_port": $port,
  "remote_addr": "127.0.0.1",
  "remote_port": 80,
  "password": ["$password"],
  "log_level": 1,
  "ssl": {
    "cert": "${VPS_TOOLS_CERTS}/${domain}.crt",
    "key": "${VPS_TOOLS_CERTS}/${domain}.key",
    "key_password": "",
    "cipher": "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384",
    "prefer_server_cipher": true,
    "alpn": ["http/1.1"],
    "reuse_session": true,
    "session_ticket": false,
    "session_timeout": 600,
    "plain": false,
    "curves": "",
    "dhparam": ""
  },
  "tcp": { "prefer_ipv4": false, "no_delay": true, "keep_alive": true, "reuse_port": false, "fast_open": false, "fast_open_qlen": 20 },
  "mysql": { "enabled": false, "server_addr": "127.0.0.1", "server_port": 3306, "database": "trojan", "username": "trojan", "password": "" }
}
EOF
    validate_json /tmp/trojan-config.json || { error "配置校验失败，未写入。"; rm -rf "$workdir"; return 1; }
    atomic_write "$TROJAN_CONFIG" /tmp/trojan-config.json
    cat > "$TROJAN_SERVICE" <<EOF
[Unit]
Description=Trojan-GFW Server
After=network.target
[Service]
Type=simple
ExecStart=$TROJAN_BIN -c $TROJAN_CONFIG
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable --now trojan.service
  fi
  set_state trojan_installed 1; set_state trojan_port "$port"; set_state trojan_password "$password"; set_state trojan_domain "$domain"
  trojan_client_config "$domain" "$password" "$port"
  rm -rf "$workdir"; info "Trojan 安装完成：$domain:$port"
}

trojan_client_config() { # trojan_client_config <域名> <密码> <端口>
  local domain="$1" password="$2" port="$3" name uri png
  name="$(node_name Trojan "$domain")"
  uri="trojan://${password}@${domain}:${port}?sni=${domain}#${name}"
  png="${VPS_TOOLS_CLIENTS}/trojan-${domain}.png"
  printf '%s\n' "$uri" > "${VPS_TOOLS_CLIENTS}/trojan-${domain}.txt"; chmod 600 "${VPS_TOOLS_CLIENTS}/trojan-${domain}.txt"
  set_state trojan_uri "$uri"
  echo "Trojan 客户端名称：$name"; echo "分享链接：$uri"
  show_qr "$uri" "$png"
}

trojan_uninstall() {
  step "卸载 Trojan（只删 Trojan 自己的服务/配置/二进制，不删共享证书与 /opt/vps-tools/）"
  backup_file "$TROJAN_CONFIG" "uninstall-trojan"
  echo "将删：$TROJAN_BIN、$TROJAN_CONFIG、$TROJAN_SERVICE"; echo "保留：${VPS_TOOLS_CERTS}/ 下证书、/opt/vps-tools/ 公共目录、其他协议"
  confirm "确认卸载 Trojan 吗？" || return 1
  if [[ "$DRY_RUN" != "1" ]]; then systemctl disable --now trojan.service 2>/dev/null || true; rm -f "$TROJAN_BIN" "$TROJAN_CONFIG" "$TROJAN_SERVICE"; systemctl daemon-reload; fi
  set_state trojan_installed 0; info "Trojan 已卸载。"
}

trojan_manage_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 管理 Trojan =="; echo "已安装：$(trojan_installed && echo 是 || echo 否)  运行：$(trojan_running && echo 运行中 || echo 未运行)  端口：$(get_state trojan_port)"
    echo "1) 查看状态"
    echo "2) 启动"
    echo "3) 停止"
    echo "4) 重启"
    echo "5) 改密码"
    echo "6) 改域名"
    echo "7) 改端口"
    echo "8) 改回落"
    echo "9) 客户端配置（URI/二维码）"
    echo "10) 检查修复"
    echo "11) 卸载"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) systemctl status trojan.service --no-pager 2>/dev/null || echo "未安装或无 systemd 状态。"; echo "端口：$(port_status_line "$(get_state trojan_port)" tcp) / $(firewall_check "$(get_state trojan_port)")"; pause;;
      2) systemctl start trojan.service;; 3) systemctl stop trojan.service;; 4) systemctl restart trojan.service;;
      5) pw="$(password_prompt Trojan)"; set_state trojan_password "$pw"; trojan_client_config "$(get_state domain)" "$pw" "$(get_state trojan_port)"; pause;;
      6) read -rp "新域名： " d; set_state domain "$d"; regenerate_all_clients; pause;;
      7) read -rp "新端口： " p; valid_port "$p" && set_state trojan_port "$p" && info "端口已改，请重启 Trojan 生效。" || error "端口无效。"; pause;;
      8) echo "回落默认 127.0.0.1:80，改回落请编辑 $TROJAN_CONFIG 后重启。"; pause;;
      9) trojan_client_config "$(get_state domain)" "$(get_state trojan_password)" "$(get_state trojan_port)"; pause;;
      10) trojan_installed && validate_json "$TROJAN_CONFIG" && info "配置校验通过。" || error "配置或安装有问题，见诊断菜单。"; pause;;
      11) trojan_uninstall; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
