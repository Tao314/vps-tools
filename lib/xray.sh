#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/xray.sh
# P2 Xray：v26.11.9，VLESS + Reality + Vision（默认最安全也最省 CPU）
# 注意：Reality 不用用户自己的证书——它借用真实站点的 TLS 握手/SNI，
# 所以“SSL 由我们匹配/生成/续期”只适用于 Trojan / VLESS+TLS，不适用于 Xray-Reality。
set -Eeuo pipefail

XRAY_VERSION="26.11.9"
XRAY_BIN="/usr/local/bin/xray"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_SERVICE="/etc/systemd/system/xray.service"
XRAY_DEFAULT_PORT="20443"
XRAY_DEFAULT_SNI="www.microsoft.com"

xray_installed() { [[ -x "$XRAY_BIN" && -f "$XRAY_CONFIG" ]]; }
xray_running() { systemctl is-active --quiet xray.service 2>/dev/null; }

xray_install() { # xray_install <域名> <端口>
  local domain="$1" port="${2:-$XRAY_DEFAULT_PORT}" uuid sni="$XRAY_DEFAULT_SNI"
  step "安装 Xray v${XRAY_VERSION}（VLESS + Reality + Vision）"
  if port_listening "$port" tcp; then error "端口 $port 已被占用，不自动改、不杀进程。"; return 1; fi
  uuid="$(cat /proc/sys/kernel/random/uuid)"
  local zip="Xray-linux-${ARCH_LABEL}.zip"
  local url="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${zip}"
  local workdir; workdir="$(mktemp -d /tmp/xray-install.XXXXXX)"
  download_verify "$url" "-" "$workdir/$zip" || { rm -rf "$workdir"; return 1; }
  local priv pub
  if [[ "$DRY_RUN" != "1" ]]; then
    command -v unzip >/dev/null 2>&1 || apt-get install -y unzip
    unzip -o -q "$workdir/$zip" -d "$workdir" && install -m 755 "$workdir/xray" "$XRAY_BIN"
    read -r priv pub <<< "$("$XRAY_BIN" x25519 2>/dev/null | awk '/Private/{p=$NF} /Password/{print p" "$NF}' || echo "dryrun-priv dryrun-pub")"
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    cat > /tmp/xray-config.json <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "port": $port, "protocol": "vless",
    "settings": { "clients": [{ "id": "$uuid", "flow": "xtls-rprx-vision" }], "decryption": "none" },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "show": false, "dest": "${sni}:443", "xver": 0,
        "serverNames": ["$domain", "$sni"],
        "privateKey": "$priv", "shortIds": ["", "0123456789abcdef"]
      }
    }
  }],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ]
}
EOF
    validate_json /tmp/xray-config.json || { error "配置校验失败，未写入。"; rm -rf "$workdir"; return 1; }
    atomic_write "$XRAY_CONFIG" /tmp/xray-config.json
    cat > "$XRAY_SERVICE" <<EOF
[Unit]
Description=Xray Service
After=network.target
[Service]
Type=simple
ExecStart=$XRAY_BIN run -config $XRAY_CONFIG
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable --now xray.service
  else priv="dryrun-priv"; pub="dryrun-pub"; fi
  set_state xray_installed 1; set_state xray_port "$port"; set_state xray_uuid "$uuid"
  set_state xray_private_key "$priv"; set_state xray_public_key "$pub"; set_state xray_sni "$sni"; set_state xray_domain "$domain"
  xray_client_config "$domain" "$port"
  rm -rf "$workdir"; info "Xray 安装完成：$domain:$port（Reality，SNI $sni）"
}

xray_client_config() { # xray_client_config <域名> <端口>
  local domain="$1" port="$2" name uri png
  name="$(node_name VLESS-Reality "$domain")"
  uri="vless://$(get_state xray_uuid)@${domain}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(get_state xray_sni)&fp=chrome&pbk=$(get_state xray_public_key)&sid=0123456789abcdef&type=tcp#${name}"
  png="${VPS_TOOLS_CLIENTS}/xray-${domain}.png"
  printf '%s\n' "$uri" > "${VPS_TOOLS_CLIENTS}/xray-${domain}.txt"; chmod 600 "${VPS_TOOLS_CLIENTS}/xray-${domain}.txt"
  set_state xray_uri "$uri"
  echo "Xray 客户端名称：$name"; echo "分享链接：$uri"; echo "注意：连接地址是 $domain，握手 SNI 是 $(get_state xray_sni)（Reality 借用真站握手，不用自己的证书）。"
  show_qr "$uri" "$png"
}

# WARP 联动：Xray 原生出站路由，指定域名走 WARP（见 warp.sh 的 warp_xray_link）
xray_add_warp_outbound() { # xray_add_warp_outbound <域名列表，逗号分隔>
  warn "Xray 原生出站路由联动：需在 config.json 加 warp 出站 + routing 规则，改前先备份配置。"
  backup_file "$XRAY_CONFIG" "xray-warp"
  echo "目标域名：$1（实现见 warp.sh：warp_xray_link，改完校验 JSON 再重启 xray）"
}

xray_uninstall() {
  step "卸载 Xray（只删 Xray 自己的服务/配置/二进制）"
  backup_file "$XRAY_CONFIG" "uninstall-xray"
  echo "将删：$XRAY_BIN、$XRAY_CONFIG、$XRAY_SERVICE"; echo "保留：证书、/opt/vps-tools/、其他协议"
  confirm "确认卸载 Xray 吗？" || return 1
  if [[ "$DRY_RUN" != "1" ]]; then systemctl disable --now xray.service 2>/dev/null || true; rm -f "$XRAY_BIN" "$XRAY_CONFIG" "$XRAY_SERVICE"; systemctl daemon-reload; fi
  set_state xray_installed 0; info "Xray 已卸载。"
}

xray_manage_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 管理 Xray =="; echo "已安装：$(xray_installed && echo 是 || echo 否)  运行：$(xray_running && echo 运行中 || echo 未运行)  端口：$(get_state xray_port)"
    echo "1) 查看状态  2) 启动  3) 停止  4) 重启  5) 改域名  6) 改端口  7) 客户端配置（URI/二维码）  8) 检查修复  9) 卸载  0) 返回"
    read -rp "选： " c
    case "$c" in
      1) systemctl status xray.service --no-pager 2>/dev/null || echo "未安装或无 systemd 状态。"; echo "端口：$(port_status_line "$(get_state xray_port)" tcp)"; pause;;
      2) systemctl start xray.service;; 3) systemctl stop xray.service;; 4) systemctl restart xray.service;;
      5) read -rp "新域名： " d; set_state domain "$d"; regenerate_all_clients; pause;;
      6) read -rp "新端口： " p; valid_port "$p" && set_state xray_port "$p" && info "端口已改，请重启 Xray 生效。" || error "端口无效。"; pause;;
      7) xray_client_config "$(get_state domain)" "$(get_state xray_port)"; pause;;
      8) xray_installed && validate_json "$XRAY_CONFIG" && info "配置校验通过。" || error "配置或安装有问题，见诊断菜单。"; pause;;
      9) xray_uninstall; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
