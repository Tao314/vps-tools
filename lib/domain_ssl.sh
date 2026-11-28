#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/domain_ssl.sh
# 域名与 SSL：域名校验、证书搜索/申请/续期、端口三层检查
# Reality 不用自己的证书（见 xray.sh 注释）。
set -Eeuo pipefail

CERT_SEARCH_DIRS=("/www/server/panel/vhost/cert" "/etc/letsencrypt/live" "/root/.acme.sh" "/etc/ssl")

find_certificate() { # find_certificate <域名> -> 输出 "cert key" 或失败
  local domain="$1" dir cert key cand_domain
  for dir in "${CERT_SEARCH_DIRS[@]}"; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r -d '' cert; do
      case "$(basename "$cert")" in fullchain.pem|cert.pem|certificate.pem) ;; *) continue ;; esac
      cand_domain="$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | grep -oE 'DNS:[^, ]+' | sed 's/^DNS://' | grep -Fx "$domain" || true)"
      [[ -n "$cand_domain" ]] || continue
      for key in "$(dirname "$cert")/privkey.pem" "$(dirname "$cert")/private.key" "$(dirname "$cert")/key.pem"; do
        [[ -f "$key" ]] || continue
        openssl x509 -in "$cert" -noout -modulus 2>/dev/null | openssl md5 >/dev/null 2>&1 || true
        echo "$cert $key"; return 0
      done
    done < <(find "$dir" -name '*.pem' -print0 2>/dev/null)
  done
  return 1
}

cert_expiry() { # cert_expiry <cert> -> 到期日
  openssl x509 -in "$1" -noout -enddate 2>/dev/null | cut -d= -f2- || echo "未知"
}

install_cert_for_domain() { # install_cert_for_domain <域名>：先找现成，找不到再申请
  local domain="$1" found cert key
  step "SSL：先找现成证书"
  if found="$(find_certificate "$domain")"; then
    cert="${found%% *}"; key="${found##* }"
    info "找到现成证书：$cert（到期 $(cert_expiry "$cert")）"
    cp "$cert" "${VPS_TOOLS_CERTS}/${domain}.crt"; cp "$key" "${VPS_TOOLS_CERTS}/${domain}.key"
    chmod 600 "${VPS_TOOLS_CERTS}/${domain}.crt" "${VPS_TOOLS_CERTS}/${domain}.key"
    set_state "cert_${domain}" "${VPS_TOOLS_CERTS}/${domain}.crt"
    return 0
  fi
  warn "没找到现成证书，准备用 acme.sh / certbot HTTP-01 申请（需 80 端口通）。"
  if ! port_listening 80 tcp; then
    echo "先查 80 端口：$(firewall_check 80)"; security_group_hint "$domain"
    confirm "80 端口已放行、继续申请证书吗？" || { error "已取消申请证书。"; return 1; }
  fi
  if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] 申请证书 $domain"; return 0; fi
  if command -v acme.sh >/dev/null 2>&1; then
    acme.sh --issue -d "$domain" --standalone && acme.sh --install-cert -d "$domain" \
      --fullchain-file "${VPS_TOOLS_CERTS}/${domain}.crt" --key-file "${VPS_TOOLS_CERTS}/${domain}.key" \
      --reloadcmd "systemctl reload trojan.service hysteria-server.service 2>/dev/null || true"
  elif command -v certbot >/dev/null 2>&1; then
    certbot certonly --standalone -d "$domain" --non-interactive --agree-tos -m "admin@${domain}" || return 1
    cp "/etc/letsencrypt/live/${domain}/fullchain.pem" "${VPS_TOOLS_CERTS}/${domain}.crt"
    cp "/etc/letsencrypt/live/${domain}/privkey.pem" "${VPS_TOOLS_CERTS}/${domain}.key"
    chmod 600 "${VPS_TOOLS_CERTS}/${domain}.crt" "${VPS_TOOLS_CERTS}/${domain}.key"
  else error "未装 acme.sh / certbot，请先装一个再申请证书。"; return 1; fi
  set_state "cert_${domain}" "${VPS_TOOLS_CERTS}/${domain}.crt"
  info "证书已放到 ${VPS_TOOLS_CERTS}/${domain}.crt，续期由 systemd timer 负责，只重载受影响服务。"
}

domain_ssl_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 域名与 SSL =="
    echo "当前域名：$(get_state domain || echo 未设置)"
    echo "1) 设置 / 更换域名（三个协议的客户端配置一起重新生成）"
    echo "2) 校验域名解析（A/AAAA 须含本机 IP）"
    echo "3) 查找 / 申请证书"
    echo "4) 查看证书到期日"
    echo "5) 端口三层检查（监听 / 防火墙 / 安全组提示）"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) read -rp "新域名： " d; valid_domain "$d" || { error "域名格式不对。"; pause; continue; }
         domain_resolves_to_local "$d" || { pause; continue; }
         old="$(get_state domain)"; [[ -n "$old" ]] && backup_file "$VPS_TOOLS_STATE" "domain"
         set_state domain "$d"; info "域名已改为 $d，客户端配置将重新生成。"; regenerate_all_clients; pause;;
      2) read -rp "域名（留空用当前）： " d; d="${d:-$(get_state domain)}"; domain_resolves_to_local "$d"; pause;;
      3) read -rp "域名（留空用当前）： " d; d="${d:-$(get_state domain)}"; install_cert_for_domain "$d"; pause;;
      4) for f in "${VPS_TOOLS_CERTS}"/*.crt; do [[ -f "$f" ]] && echo "$(basename "$f")：到期 $(cert_expiry "$f")"; done; pause;;
      5) for p in 80 10443 20443 30443; do echo "$p：监听 $(port_status_line "$p" tcp) / $(firewall_check "$p")"; done; security_group_hint "$(get_state domain)"; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
