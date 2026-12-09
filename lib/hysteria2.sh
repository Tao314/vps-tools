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
HY2_HOP_SERVICE="hy2-porthop"
HY2_HOP_UNIT="/etc/systemd/system/${HY2_HOP_SERVICE}.service"
HY2_HOP_DEFAULT_RANGE="30000-39999"
HY2_MASQUERADE_DEFAULT_URL="https://www.microsoft.com"
# 本文件所在目录：端口跳跃的 systemd 单元要回调本文件里的 hy2_hop_rules 函数
HY2_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo /usr/local/share/vps-tools/lib)"

hy2_installed() { [[ -x "$HY2_BIN" && -f "$HY2_CONFIG" ]]; }
hy2_running() { systemctl is-active --quiet "$HY2_SERVICE" 2>/dev/null; }

# --- 监听地址根治：Hy2 一律绑主网卡 IPv4，不用通配 ---
# 机器上有 WARP 策略路由时，通配 listen: :端口 的回包源地址会被选成 WARP 接口地址、从 WARP 出口走，
# 公网客户端不认这个源地址，握手永远超时（sj1 实锤）；绑到主网卡地址后回包走正常网卡。TCP 的 Xray 无此问题。
hy2_listen_addr() { # -> 主网卡 IPv4 打到 stdout（会被 $() 捕获，本函数不打任何提示）：优先 ip route get 的 src，其次 hostname -I 第一个 IPv4；都拿不到就输出空，调用方回退通配，绝不让安装失败
  local addr=""
  if command -v ip >/dev/null 2>&1; then
    addr="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oE 'src [0-9.]+' | head -1 | awk '{print $2}' || true)"
  fi
  if [[ ! "$addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    addr="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
  fi
  [[ "$addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && echo "$addr" || echo ""
}

hy2_bind_listen() { # hy2_bind_listen <文件>：把文件里的通配 listen: :端口 原地改成 listen: <主网卡IP>:端口，只改这一行、其余逐字不变（cat 回写保留原文件权限）；已是绑定形式、文件不存在、或检测不到主网卡 IP 时什么都不做。改了返回 0，没改返回 1
  local f="$1" addr port tmp
  [[ -f "$f" ]] || return 1
  grep -qE '^listen:[[:space:]]*:[0-9]+[[:space:]]*$' "$f" || return 1
  addr="$(hy2_listen_addr)"
  [[ -n "$addr" ]] || return 1
  port="$(grep -E '^listen:' "$f" | head -1 | grep -oE '[0-9]+[[:space:]]*$' | tr -d ' ')"
  [[ -n "$port" ]] || return 1
  tmp="$(mktemp)"
  if LISTEN_ADDR="$addr" LISTEN_PORT="$port" awk '
    /^listen:[[:space:]]*:[0-9]+[[:space:]]*$/ && !done {print "listen: " ENVIRON["LISTEN_ADDR"] ":" ENVIRON["LISTEN_PORT"]; done=1; next}
    {print}
  ' "$f" > "$tmp"; then
    cat "$tmp" > "$f"; rm -f "$tmp"; return 0
  fi
  rm -f "$tmp"; return 1
}

# --- 老装补 QUIC 保活段：新装模板里有，老装的 config 没有，进管理菜单时自动补（只补段，不重启）---
hy2_ensure_quic() { # 已有顶层 quic 段就什么都不做；没有就备份 -> 追加标准段（与安装模板完全一致）-> 校验 -> 原子写
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 检查 $HY2_CONFIG 有没有 quic 保活段，没有就备份后追加（maxIdleTimeout: 60s、keepAlivePeriod: 10s），不重启"
    return 0
  fi
  [[ -f "$HY2_CONFIG" ]] || return 0
  grep -q '^quic:' "$HY2_CONFIG" && return 0
  local bak tmp
  bak="$(backup_file "$HY2_CONFIG" "hy2-quic")"; [[ -n "$bak" ]] && info "补 QUIC 保活段前已备份原配置：$bak"
  tmp="$(mktemp)"
  cat "$HY2_CONFIG" > "$tmp"
  { echo; cat <<'EOF'
quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 8388608
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 20971520
  maxIdleTimeout: 60s
  keepAlivePeriod: 10s
EOF
  } >> "$tmp"
  hy2_bind_listen "$tmp" || true # 顺带把通配 listen 改绑主网卡地址（同文件重写一并处理，生效时机同 quic：下次重启）
  if validate_yaml "$tmp"; then
    atomic_write "$HY2_CONFIG" "$tmp"
    info "已自动补上 QUIC 保活段（maxIdleTimeout: 60s、keepAlivePeriod: 10s），重启 Hysteria2 后生效：可用菜单 4) 重启，或等下次因其他操作重启时一并生效。"
  else
    error "补 QUIC 保活段后的配置校验没过，原配置没动。"
  fi
  rm -f "$tmp"
}

# --- 状态自愈：老装/状态丢失时从 config 回读真实值，只填状态里的空缺，已有值不覆盖 ---
hy2_heal_state() {
  [[ -f "$HY2_CONFIG" ]] || return 0
  local port pw cert domain
  if [[ -z "$(get_state hy2_port)" ]]; then
    port="$(grep -E '^[[:space:]]*listen:' "$HY2_CONFIG" 2>/dev/null | head -1 | grep -oE '[0-9]+[[:space:]]*$' | tr -d ' ' || true)"
    if [[ -n "$port" ]]; then set_state hy2_port "$port"; info "状态里的 Hy2 端口是空的，已从配置回读：$port"; fi
  fi
  if [[ -z "$(get_state hy2_password)" ]]; then
    pw="$(sed -n '/^auth:/,/^[A-Za-z]/p' "$HY2_CONFIG" 2>/dev/null | grep -E '^[[:space:]]*password:' | head -1 | sed -E 's/^[[:space:]]*password:[[:space:]]*//; s/[[:space:]]+$//' | tr -d "\"'" || true)"
    if [[ -n "$pw" ]]; then set_state hy2_password "$pw"; info "状态里的 Hy2 密码是空的，已从配置回读并保存。"; fi
  fi
  if [[ -z "$(get_state hy2_domain)" ]]; then
    cert="$(grep -E '^[[:space:]]*cert:' "$HY2_CONFIG" 2>/dev/null | head -1 | sed -E 's/^[[:space:]]*cert:[[:space:]]*//; s/[[:space:]]+$//' | tr -d "\"'" || true)"
    # 证书路径形如 /opt/vps-tools/certs/<域名>.crt，文件名去掉 .crt 就是域名
    if [[ "$cert" = *.crt ]]; then
      domain="$(basename "$cert" .crt)"
      if [[ -n "$domain" ]]; then set_state hy2_domain "$domain"; info "状态里的 Hy2 域名是空的，已从证书路径回读：$domain"; fi
    fi
  fi
  # 存量自愈：listen 还是通配 :端口 就改绑主网卡 IP（WARP 分流下通配监听公网连不上，见 hy2_listen_addr 注释）；只改 listen 一行，备份->改写->校验->原子写，服务在跑就重启生效；检测不到网卡地址或配置校验不过就跳过不改
  if [[ "$DRY_RUN" != "1" ]] && grep -qE '^listen:[[:space:]]*:[0-9]+[[:space:]]*$' "$HY2_CONFIG"; then
    local ltmp lbak
    ltmp="$(mktemp)"; cat "$HY2_CONFIG" > "$ltmp"
    if hy2_bind_listen "$ltmp"; then
      if validate_yaml "$ltmp" && hy2_config_structure_ok "$ltmp" 0; then
        lbak="$(backup_file "$HY2_CONFIG" "hy2-listen")"; [[ -n "$lbak" ]] && info "改 Hy2 监听地址前已备份原配置：$lbak"
        atomic_write "$HY2_CONFIG" "$ltmp"
        info "已把 Hy2 监听从通配改绑主网卡地址：$(grep -E '^listen:' "$HY2_CONFIG" | head -1 | tr -d ' ')"
        if hy2_running; then
          systemctl restart "$HY2_SERVICE" 2>/dev/null && info "Hysteria2 已重启，新监听地址生效。" || warn "Hysteria2 重启失败，请手动重启使新监听地址生效。"
        fi
      else
        error "改 Hy2 监听地址后的配置校验没过，原配置没动。"
      fi
    fi
    rm -f "$ltmp"
  fi
  return 0
}

hy2_install() { # hy2_install <域名> <密码> <端口> [混淆开关 0/1] [伪装站地址] [端口跳跃开关 0/1]（后三项缺省 = 关/默认微软/关，老调用方不传就是旧行为）
  local domain="$1" password="$2" port="${3:-$HY2_DEFAULT_PORT}"
  local obfs_on="${4:-0}" masq_url="${5:-$HY2_MASQUERADE_DEFAULT_URL}" hop_on="${6:-0}"
  step "安装 Hysteria2 v${HY2_VERSION}"
  if port_listening "$port" udp; then error "UDP 端口 $port 已被占用，不自动改、不杀进程。"; return 1; fi
  local bin="hysteria-linux-${ARCH_LABEL}"
  local url="https://github.com/apernet/hysteria/releases/download/app/v${HY2_VERSION}/${bin}"
  local workdir; workdir="$(mktemp -d /tmp/hy2-install.XXXXXX)"
  download_verify "$url" "-" "$workdir/hysteria" || { rm -rf "$workdir"; return 1; }
  # 混淆密码在生成配置前备好（state 复用/随机生成，与管理菜单开启混淆是同一套规矩）
  local obfs_pw=""
  if [[ "$obfs_on" = "1" ]]; then obfs_pw="$(hy2_obfs_resolve_password)"; fi
  # 监听绑主网卡 IPv4（WARP 分流下通配监听公网连不上，见 hy2_listen_addr 注释）；检测不到地址才回退通配，绝不让安装失败
  local listen_addr listen_bind
  listen_addr="$(hy2_listen_addr)"
  if [[ -n "$listen_addr" ]]; then listen_bind="${listen_addr}:${port}"; else listen_bind=":${port}"; warn "没检测到主网卡 IPv4，Hy2 监听先用通配地址；若本机装了 WARP 分流，公网客户端可能连不上。"; fi
  # 服务端配置先在临时目录里整份生成并校验（干跑也生成、只打印不落盘），校验不过不写入
  local cfg="$workdir/config.yaml"
  cat > "$cfg" <<EOF
listen: ${listen_bind}
tls:
  cert: ${VPS_TOOLS_CERTS}/${domain}.crt
  key: ${VPS_TOOLS_CERTS}/${domain}.key
auth:
  type: password
  password: $(hy2_yaml_sq "$password")
quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 8388608
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 20971520
  maxIdleTimeout: 60s
  keepAlivePeriod: 10s
masquerade:
  type: proxy
  proxy:
    # 伪装站默认微软：不跳转、打开就是完整 200 内容、长期稳定；163 等国内大站会 301 跳到自己域名，伪装就失效了
    url: ${masq_url}
    rewriteHost: true
EOF
  # 混淆段的写法与 hy2_obfs_apply 追加的完全一致（顶层 obfs 段放最后），装完后菜单开关能接着管
  if [[ "$obfs_on" = "1" ]]; then
    { echo "obfs:"; echo "  type: salamander"; echo "  salamander:"; echo "    password: $(hy2_yaml_sq "$obfs_pw")"; } >> "$cfg"
  fi
  validate_yaml "$cfg" || { error "配置校验失败，未写入。"; rm -rf "$workdir"; return 1; }
  hy2_config_structure_ok "$cfg" "$obfs_on" || { error "配置结构自检没过（auth/obfs 密码层级不对），未写入。"; rm -rf "$workdir"; return 1; }
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 将写入 $HY2_CONFIG 的服务端配置如下："
    cat "$cfg"
  else
    install -m 755 "$workdir/hysteria" "$HY2_BIN"
    mkdir -p /etc/hysteria
    atomic_write "$HY2_CONFIG" "$cfg"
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
  set_state hy2_installed 1; set_state hy2_port "$port"; set_state hy2_password "$password"; set_state hy2_domain "$domain"; set_state hy2_masquerade_url "$masq_url"; set_state hy2_obfs_enabled "$obfs_on"
  # 端口跳跃：选开就走现成的开启实现（规则+持久化单元+状态）；之前开着、这次没选就顺手关掉，保证规则与链接里的 mport 一致
  if [[ "$hop_on" = "1" ]]; then
    hy2_hop_enable "$HY2_HOP_DEFAULT_RANGE"
  elif [[ "$(get_state hy2_hop_enabled)" = "1" ]]; then
    hy2_hop_disable
  fi
  hy2_client_config "$domain" "$password" "$port"
  rm -rf "$workdir"; info "Hysteria2 安装完成：$domain:$port（UDP）"
}

hy2_client_config() { # hy2_client_config <域名> <密码> <端口>
  local domain="${1:-}" password="${2:-}" port="${3:-}" name uri png hop obfspw missing=""
  # 先自愈状态：老装/状态丢失时从 config 回读，参数传空就用回读到的值兜底
  hy2_heal_state
  [[ -n "$domain" ]] || domain="$(get_state hy2_domain)"
  [[ -n "$password" ]] || password="$(get_state hy2_password)"
  [[ -n "$port" ]] || port="$(get_state hy2_port)"
  # 域名/密码/端口缺任何一项都拒绝生成：空链接拼出来是 hysteria2://@:/?sni=&… 的废链接，二维码扫了也连不上
  [[ -n "$domain" ]] || missing="${missing}域名 "
  [[ -n "$password" ]] || missing="${missing}密码 "
  [[ -n "$port" ]] || missing="${missing}端口 "
  if [[ -n "$missing" ]]; then
    error "客户端配置缺关键项：${missing}——已拒绝生成分享链接和二维码。"
    error "请先用管理菜单 5) 改密码 / 6) 改域名 / 7) 改端口 补齐，或检查 $HY2_CONFIG 是否完整。"
    return 1
  fi
  name="$(node_name Hysteria2 "$domain")"
  uri="hysteria2://${password}@${domain}:${port}/?sni=${domain}&insecure=0"
  # 端口跳跃开启时带上 mport，客户端才会按范围跳端口
  if [[ "$(get_state hy2_hop_enabled)" = "1" ]]; then
    hop="$(get_state hy2_hop_range)"
    [[ -n "$hop" ]] && uri="${uri}&mport=${hop}"
  fi
  # 混淆开启时带上 obfs 参数，和 mport 可同时存在；服务端开了混淆，客户端不带就连不上
  if [[ "$(get_state hy2_obfs_enabled)" = "1" ]]; then
    obfspw="$(get_state hy2_obfs_password)"
    [[ -n "$obfspw" ]] && uri="${uri}&obfs=salamander&obfs-password=${obfspw}"
  fi
  uri="${uri}#${name}"
  png="${VPS_TOOLS_CLIENTS}/hy2-${domain}.png"
  printf '%s\n' "$uri" > "${VPS_TOOLS_CLIENTS}/hy2-${domain}.txt"; chmod 600 "${VPS_TOOLS_CLIENTS}/hy2-${domain}.txt"
  set_state hy2_uri "$uri"
  echo "Hysteria2 客户端名称：$name"; echo "分享链接：$uri"
  show_qr "$uri" "$png"
}

# --- 端口跳跃：UDP 一段端口 REDIRECT 到 Hy2 监听端口，绕开单端口被限速/阻断 ---
hy2_hop_port() { local p; p="$(get_state hy2_port)"; echo "${p:-$HY2_DEFAULT_PORT}"; }

hy2_hop_range_valid() { # hy2_hop_range_valid <起始-结束>：数字、1-65535、起始<结束
  local range="$1" start end
  [[ "$range" =~ ^[0-9]+-[0-9]+$ ]] || return 1
  start="${range%-*}"; end="${range#*-}"
  (( 10#$start >= 1 && 10#$end <= 65535 && 10#$start < 10#$end ))
}

hy2_hop_rules() { # hy2_hop_rules <add|del> <范围> <目标端口>：加/删 REDIRECT 规则的唯一实现，systemd 单元也回调它
  local action="$1" range="$2" port="$3" tool dport
  dport="${range/-/:}" # iptables 的端口范围用冒号
  for tool in iptables ip6tables; do
    command -v "$tool" >/dev/null 2>&1 || continue
    if [[ "$DRY_RUN" = "1" ]]; then
      if [[ "$action" = "add" ]]; then info "[干跑] $tool -t nat -A PREROUTING -p udp --dport $dport -j REDIRECT --to-ports $port"
      else info "[干跑] $tool -t nat -D PREROUTING -p udp --dport $dport -j REDIRECT --to-ports $port"; fi
      continue
    fi
    if [[ "$action" = "add" ]]; then
      # 先 -C 查存在就不重复加；ip6tables 失败（无 IPv6 等）不中断
      "$tool" -t nat -C PREROUTING -p udp --dport "$dport" -j REDIRECT --to-ports "$port" 2>/dev/null \
        || "$tool" -t nat -A PREROUTING -p udp --dport "$dport" -j REDIRECT --to-ports "$port" 2>/dev/null \
        || { [[ "$tool" = "iptables" ]] && error "iptables 加端口跳跃规则失败。"; true; }
    else
      while "$tool" -t nat -C PREROUTING -p udp --dport "$dport" -j REDIRECT --to-ports "$port" 2>/dev/null; do
        "$tool" -t nat -D PREROUTING -p udp --dport "$dport" -j REDIRECT --to-ports "$port" 2>/dev/null || break
      done
    fi
  done
  return 0
}

hy2_hop_write_unit() { # hy2_hop_write_unit <范围> <目标端口>：开机自动恢复规则，stop 时删规则
  local range="$1" port="$2"
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 写入 $HY2_HOP_UNIT（ExecStart/ExecStop 回调 hy2_hop_rules add/del $range $port）"
    info "[干跑] systemctl daemon-reload; systemctl enable $HY2_HOP_SERVICE"
    return 0
  fi
  cat > "$HY2_HOP_UNIT" <<EOF
[Unit]
Description=Hysteria2 端口跳跃规则（UDP $range -> $port）
After=network.target
Before=${HY2_SERVICE}.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'source "${HY2_LIB_DIR}/core.sh"; source "${HY2_LIB_DIR}/hysteria2.sh"; hy2_hop_rules add $range $port'
ExecStop=/bin/bash -c 'source "${HY2_LIB_DIR}/core.sh"; source "${HY2_LIB_DIR}/hysteria2.sh"; hy2_hop_rules del $range $port'
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload || true
  systemctl enable "$HY2_HOP_SERVICE" 2>/dev/null || true
}

hy2_hop_ufw() { # hy2_hop_ufw <allow|delete> <范围>：ufw 没装或没启用就跳过
  local action="$1" range="$2" dport
  dport="${range/-/:}" # ufw 的端口范围也用冒号
  command -v ufw >/dev/null 2>&1 || return 0
  ufw status 2>/dev/null | grep -q "Status: active" || return 0
  if [[ "$DRY_RUN" = "1" ]]; then
    if [[ "$action" = "allow" ]]; then info "[干跑] ufw allow ${dport}/udp"; else info "[干跑] ufw delete allow ${dport}/udp"; fi
    return 0
  fi
  if [[ "$action" = "allow" ]]; then ufw allow "${dport}/udp" >/dev/null 2>&1 || true
  else ufw delete allow "${dport}/udp" >/dev/null 2>&1 || true; fi
}

hy2_hop_enable() { # hy2_hop_enable <范围>
  local range="$1" port old
  port="$(hy2_hop_port)"
  step "开启 Hysteria2 端口跳跃：UDP $range 转发到 $port"
  # 之前开的是另一个范围，先删旧规则再上新规则
  old="$(get_state hy2_hop_range)"
  if [[ "$(get_state hy2_hop_enabled)" = "1" && -n "$old" && "$old" != "$range" ]]; then hy2_hop_rules del "$old" "$port"; fi
  hy2_hop_rules add "$range" "$port"
  hy2_hop_write_unit "$range" "$port"
  hy2_hop_ufw allow "$range"
  set_state hy2_hop_enabled 1; set_state hy2_hop_range "$range"
  info "端口跳跃已开启：UDP $range -> $port，已设开机自动恢复。"
  warn "云厂商安全组还要另外放行 UDP $range，本机规则管不到云端。"
}

hy2_hop_disable() {
  local range port
  range="$(get_state hy2_hop_range)"; range="${range:-$HY2_HOP_DEFAULT_RANGE}"
  port="$(hy2_hop_port)"
  step "关闭 Hysteria2 端口跳跃"
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] systemctl disable --now $HY2_HOP_SERVICE; rm -f $HY2_HOP_UNIT; systemctl daemon-reload"
  else
    systemctl disable --now "$HY2_HOP_SERVICE" 2>/dev/null || true # stop 会先经 ExecStop 删一次规则
    rm -f "$HY2_HOP_UNIT"; systemctl daemon-reload || true
  fi
  hy2_hop_rules del "$range" "$port"
  hy2_hop_ufw delete "$range"
  set_state hy2_hop_enabled 0; set_state hy2_hop_range ""
  info "端口跳跃已关闭。"
}

hy2_hop_toggle() { # 管理菜单项：开/关端口跳跃，完后重出客户端配置（URI 的 mport 跟着变）
  local range
  if [[ "$(get_state hy2_hop_enabled)" = "1" ]]; then
    echo "端口跳跃当前：已开启，范围 $(get_state hy2_hop_range)"
    if confirm "要关闭端口跳跃吗？"; then
      hy2_hop_disable
      hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(hy2_hop_port)" || true
    fi
    return 0
  fi
  echo "端口跳跃当前：未开启。开启后 UDP 一段端口都会转发到 Hy2 的 $(hy2_hop_port) 端口。"
  read -rp "端口范围（回车用默认 $HY2_HOP_DEFAULT_RANGE）： " range
  range="${range:-$HY2_HOP_DEFAULT_RANGE}"
  hy2_hop_range_valid "$range" || { error "范围格式不对：应为 起始-结束（如 30000-39999），数字在 1-65535 内且起始小于结束。"; return 0; }
  hy2_hop_enable "$range"
  hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(hy2_hop_port)" || true
  return 0
}

# --- 混淆（Salamander）：只改 config.yaml 的 obfs 段，其他段原样保留 ---
hy2_obfs_strip() { # hy2_obfs_strip <文件>：去掉顶层 obfs 段，结果打到 stdout
  awk '/^obfs:/ {skip=1; next} skip && /^[A-Za-z]/ {skip=0} !skip {print}' "$1"
}

hy2_yaml_sq() { # hy2_yaml_sq <值> -> YAML 单引号字符串：密码必须带引号写进 config，否则纯数字密码（如默认 16 个 0）会被 YAML 当成数字解析，类型就错了；值里的单引号按 YAML 规矩双写转义
  local v="$1"; v="${v//\'/\'\'}"; printf "'%s'" "$v"
}

hy2_config_structure_ok() { # hy2_config_structure_ok <文件> [期望混淆 0/1]：YAML 结构自检——auth.password 必须嵌在 auth 段下、顶层不许有裸 password 键、期望混淆时 obfs.salamander.password 必须存在。validate_yaml 只验语法验不出层级错位（密码跑到顶层照样是合法 YAML、服务照样能启动，但实际没密码），所以写配置后多这一道结构闸。python3/yaml 不可用时跳过（返回 0），不拦正常安装。
  local f="$1" want_obfs="${2:-0}"
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$f" "$want_obfs" <<'HY2PYEOF'
import sys
try:
    import yaml
except Exception:
    sys.exit(0)
try:
    c = yaml.safe_load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
if not isinstance(c, dict):
    sys.exit(1)
if 'password' in c:
    sys.exit(1)
auth = c.get('auth') or {}
if not auth.get('password'):
    sys.exit(1)
if sys.argv[2] == '1':
    ob = (c.get('obfs') or {}).get('salamander') or {}
    if not ob.get('password'):
        sys.exit(1)
sys.exit(0)
HY2PYEOF
}

hy2_obfs_apply() { # hy2_obfs_apply <on|off> [混淆密码]：备份 -> 改 obfs 段 -> 校验 -> 原子写 -> 重启
  local mode="$1" pw="${2:-}" tmp bak want_obfs=0
  [[ "$mode" = "on" ]] && want_obfs=1
  if [[ "$DRY_RUN" = "1" ]]; then
    if [[ "$mode" = "on" ]]; then info "[干跑] 备份 $HY2_CONFIG，写入 obfs 段（type: salamander），校验后 systemctl restart $HY2_SERVICE"
    else info "[干跑] 备份 $HY2_CONFIG，删除 obfs 段，校验后 systemctl restart $HY2_SERVICE"; fi
    return 0
  fi
  [[ -f "$HY2_CONFIG" ]] || { error "没找到 $HY2_CONFIG，Hysteria2 可能还没安装。"; return 1; }
  bak="$(backup_file "$HY2_CONFIG" "hy2-obfs")"; [[ -n "$bak" ]] && info "原配置已备份：$bak"
  tmp="$(mktemp)"
  hy2_obfs_strip "$HY2_CONFIG" > "$tmp"
  if [[ "$mode" = "on" ]]; then
    { echo "obfs:"; echo "  type: salamander"; echo "  salamander:"; echo "    password: $(hy2_yaml_sq "$pw")"; } >> "$tmp"
  fi
  hy2_bind_listen "$tmp" || true # 整份重写顺带把通配 listen 改绑主网卡地址（与安装模板口径一致）
  validate_yaml "$tmp" || { error "改完的配置校验没过，原配置没动。"; rm -f "$tmp"; return 1; }
  hy2_config_structure_ok "$tmp" "$want_obfs" || { error "改完的配置结构自检没过（auth/obfs 密码层级不对），原配置没动。"; rm -f "$tmp"; return 1; }
  atomic_write "$HY2_CONFIG" "$tmp"; rm -f "$tmp"
  if systemctl restart "$HY2_SERVICE" 2>/dev/null && systemctl is-active --quiet "$HY2_SERVICE"; then
    info "Hysteria2 已重启，新配置生效。"
  else
    error "Hysteria2 重启失败：配置已写入但可能没生效，请查 systemctl status $HY2_SERVICE。"
    return 1
  fi
}

hy2_obfs_resolve_password() { # -> 只把混淆密码打到 stdout（会被 $() 捕获，提示一律走 stderr）：state 有就复用，没有就随机生成并存 state
  local pw
  pw="$(get_state hy2_obfs_password)"
  if [[ -z "$pw" ]]; then
    # 混淆密码独立于登录密码：首次开启随机生成并存状态，之后复用，不重新生成
    pw="$(openssl rand -hex 16 2>/dev/null || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    set_state hy2_obfs_password "$pw"
    info "已生成独立的混淆密码并保存（与登录密码不同）。" >&2
  else
    info "复用之前保存的混淆密码。" >&2
  fi
  echo "$pw"
}

hy2_obfs_enable() {
  local pw
  step "开启 Hysteria2 混淆（Salamander）"
  pw="$(hy2_obfs_resolve_password)"
  hy2_obfs_apply on "$pw" || return 1
  set_state hy2_obfs_enabled 1
  info "混淆已开启。注意：客户端必须换用新配置（带 obfs 参数），旧配置会连不上。"
}

hy2_obfs_disable() {
  step "关闭 Hysteria2 混淆"
  hy2_obfs_apply off || return 1
  set_state hy2_obfs_enabled 0 # 混淆密码保留，下次开启继续复用
  info "混淆已关闭。"
}

hy2_obfs_toggle() { # 管理菜单项：开/关混淆，完后重出客户端配置（URI 的 obfs 参数跟着变）
  if [[ "$(get_state hy2_obfs_enabled)" = "1" ]]; then
    echo "混淆当前：已开启（Salamander）"
    if confirm "要关闭混淆吗？"; then
      hy2_obfs_disable && hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(hy2_hop_port)" || true
    fi
    return 0
  fi
  echo "混淆当前：未开启。开启后服务端 config 加 obfs 段并重启，客户端配置会带 obfs 参数。"
  if confirm "要开启混淆吗？"; then
    hy2_obfs_enable && hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(hy2_hop_port)" || true
  fi
  return 0
}

# --- 伪装站地址校验：安装向导和管理菜单 13) 共用同一套 ---
hy2_masquerade_host() { # hy2_masquerade_host <地址> -> 主机名（小写、去端口和路径）
  local h="${1#*://}"; h="${h%%/*}"; h="${h%%:*}"; echo "${h,,}"
}

hy2_masquerade_check() { # hy2_masquerade_check <地址> -> 0=可用：必须 https，且不能跳转到另一个域名（原因打 stderr）；网络查不到时不拦
  local url="$1" out code redir
  [[ "$url" == https://* ]] || { error "伪装站地址必须以 https:// 开头。"; return 1; }
  command -v curl >/dev/null 2>&1 || return 0
  out="$(curl -s -o /dev/null --max-time 8 -w '%{http_code} %{redirect_url}' "$url" 2>/dev/null || true)"
  code="${out%% *}"; redir="${out#* }"; [[ "$redir" = "$out" ]] && redir=""
  if [[ "$code" = 3* && -n "$redir" ]] && [[ "$(hy2_masquerade_host "$url")" != "$(hy2_masquerade_host "$redir")" ]]; then
    error "伪装站 $url 会跳转到另一个域名（$redir），探测者会被带去真站，伪装失效，请换一个不跳转的站。"
    return 1
  fi
  return 0
}

# --- 改伪装站：只改 config.yaml 里 masquerade.proxy.url 一行，其他段原样保留 ---
hy2_masquerade_apply() { # hy2_masquerade_apply <伪装站地址>：备份 -> 替换 url 行 -> 校验 -> 原子写 -> 重启
  local newurl="$1" tmp bak
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 备份 $HY2_CONFIG，把 masquerade 伪装站改为 $newurl，校验后 systemctl restart $HY2_SERVICE"
    return 0
  fi
  [[ -f "$HY2_CONFIG" ]] || { error "没找到 $HY2_CONFIG，Hysteria2 可能还没安装。"; return 1; }
  bak="$(backup_file "$HY2_CONFIG" "hy2-masquerade")"; [[ -n "$bak" ]] && info "原配置已备份：$bak"
  tmp="$(mktemp)"
  # 只换 masquerade 段里的第一条 url 行：靠顶层段名定位，其他段的 url 不动；地址走环境变量传进 awk，避免转义问题
  MASQ_URL="$newurl" awk '
    /^[A-Za-z]/ {inm = ($0 ~ /^masquerade:/)}
    inm && !done && /^[[:space:]]+url[[:space:]]*:/ {match($0, /^[[:space:]]*/); printf "%surl: %s\n", substr($0, 1, RLENGTH), ENVIRON["MASQ_URL"]; done=1; next}
    {print}
  ' "$HY2_CONFIG" > "$tmp"
  hy2_bind_listen "$tmp" || true # 整份重写顺带把通配 listen 改绑主网卡地址（与安装模板口径一致）
  grep -qF "url: $newurl" "$tmp" || { error "没在配置的 masquerade 段里找到 url 行，原配置没动。"; rm -f "$tmp"; return 1; }
  validate_yaml "$tmp" || { error "改完的配置校验没过，原配置没动。"; rm -f "$tmp"; return 1; }
  hy2_config_structure_ok "$tmp" 0 || { error "改完的配置结构自检没过（auth 密码层级不对），原配置没动。"; rm -f "$tmp"; return 1; }
  atomic_write "$HY2_CONFIG" "$tmp"; rm -f "$tmp"
  if systemctl restart "$HY2_SERVICE" 2>/dev/null && systemctl is-active --quiet "$HY2_SERVICE"; then
    info "Hysteria2 已重启，新配置生效。"
  else
    error "Hysteria2 重启失败：配置已写入但可能没生效，请查 systemctl status $HY2_SERVICE。"
    return 1
  fi
}

hy2_masquerade_change() { # 管理菜单项：改伪装站地址
  local url cur
  cur="$(get_state hy2_masquerade_url)"
  echo "伪装站当前：${cur:-（未记录，安装默认 $HY2_MASQUERADE_DEFAULT_URL）}"
  echo "要选不跳转、打开就是完整内容的站；163 这类会 301 跳到自己域名的站会让伪装失效。"
  read -rp "新伪装站地址（回车用默认 $HY2_MASQUERADE_DEFAULT_URL）： " url
  url="${url:-$HY2_MASQUERADE_DEFAULT_URL}"
  hy2_masquerade_check "$url" || return 0
  hy2_masquerade_apply "$url" || return 0
  set_state hy2_masquerade_url "$url"
  info "伪装站已改为：$url"
}

# --- VPNGate 网关接线（第二步）：只改 config.yaml 的 outbounds + acl 两段，其余段（listen/tls/auth/quic/masquerade/obfs）逐字保留 ---
# 总开关 route_all 在 lib/vpngate.sh（state 的 vpngate_route_all），本节只按 vpngate_apply 传进来的
# <on|off> <端口> 把接线写进/撤出 config.yaml。on 的写法按官方 2.14.0 结构取最稳的一种：
# outbounds 列表只放 vpngate 一个 socks5 出站（未命中 ACL 时默认就走列表第一个出站），
# acl 兜底规则（无 match、指向 vpngate；ACL 自 2.14.0 起用 acl.rules 表达式语法，无 match = 匹配一切）之前
# 加一条本机公网 IP 直连豁免：outbound 用内置 direct、match 用 cidr("本机公网IP/32") 表达式（官方文档口径：
# 域名请求先解析再按 IP 规则匹配，控制台域名解析到本机公网 IP 即命中）——管理面不走被管理的住宅隧道，
# 网关切换节点时控制台不跟着断（用户 2026-12-09 定案）。豁免只认这一个目标 IP，不是直连兜底：
# 其余流量隧道断了仍宁可失败也不回落直连（用户定案口径）。
# off 时整段撤掉；配置里没有这两段且 mode=off 时一个字节都不动（回归红线）。
hy2_vpngate_strip() { # hy2_vpngate_strip <文件>：去掉顶层 outbounds/acl 段与接线标记注释，结果打到 stdout
  awk '/^# vps-tools vpngate/ {next} /^(outbounds|acl):/ {skip=1; next} skip && /^[A-Za-z]/ {skip=0} !skip {print}' "$1"
}

hy2_vpngate_block() { # hy2_vpngate_block <端口> [本机公网IP]：生成 outbounds + acl 段打到 stdout；带 IP 时兜底前加一条 direct 豁免（match cidr 表达式）
  local port="$1" self_ip="${2:-}"
  echo "# vps-tools vpngate 接线（自动生成，请勿手改；开关在网页控制台的「全部流量走住宅出口」）"
  echo "outbounds:"
  echo "  - name: vpngate"
  echo "    type: socks5"
  echo "    socks5:"
  echo "      addr: 127.0.0.1:${port}"
  echo "acl:"
  echo "  rules:"
  if [[ -n "$self_ip" ]]; then
    echo "    - outbound: direct"
    echo "      match: cidr(\"${self_ip}/32\")"
  fi
  echo "    - outbound: vpngate"
}

hy2_vpngate_structure_ok() { # hy2_vpngate_structure_ok <文件> <on|off> <端口> <本机公网IP>：on 时 vpngate 出站唯一且地址/端口对、acl 恰两条（本机公网 IP direct 豁免在前、无 match 兜底指向 vpngate 在后）；off 时不许残留接线出站/规则。python3/yaml 不可用时跳过（返回 0）
  local f="$1" mode="$2" port="$3" self_ip="$4"
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$f" "$mode" "$port" "$self_ip" <<'HY2PYEOF'
import sys
try:
    import yaml
except Exception:
    sys.exit(0)
try:
    c = yaml.safe_load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
if not isinstance(c, dict):
    sys.exit(1)
mode, port, self_ip = sys.argv[2], sys.argv[3], sys.argv[4]
obs = c.get("outbounds") or []
vg = [o for o in obs if isinstance(o, dict) and o.get("name") == "vpngate"]
rules = ((c.get("acl") or {}).get("rules")) or []
if mode == "on":
    if len(vg) != 1 or vg[0].get("type") != "socks5":
        sys.exit(1)
    if str((vg[0].get("socks5") or {}).get("addr")) != "127.0.0.1:" + port:
        sys.exit(1)
    if len(rules) != 2:
        sys.exit(1)
    if rules[0].get("outbound") != "direct":
        sys.exit(1)
    if str(rules[0].get("match")) != 'cidr("%s/32")' % self_ip:
        sys.exit(1)
    if rules[1].get("outbound") != "vpngate" or rules[1].get("match"):
        sys.exit(1)
else:
    if vg or rules:
        sys.exit(1)
sys.exit(0)
HY2PYEOF
}

hy2_vpngate_probe_ok() { # hy2_vpngate_probe_ok <变换后配置>：原生冒烟校验——hysteria v2.13.0 根本没有 acl 校验子命令（cc2 真机 --help 实证），原生校验只能靠真启动：把配置的 listen 换到探针口（只绑回环、避开在用端口）实起一次 server，观察期内不退出才算过；二进制不在场跳过（返回 0）。探针只改自己的临时副本，绝不动真配置与 hy2_bind_listen 的绑定行为；进程与临时文件都清理干净
  local src="$1" probe pid port i alive
  [[ -x "$HY2_BIN" ]] || return 0
  probe="$(mktemp --suffix=.yaml)" # 必须带 .yaml 后缀：hysteria 靠扩展名判配置格式，无后缀临时文件启动即报 Unsupported Config Type 秒退、探针必判死（cc2 真机复测实证，与 xray run -test 同一类坑）
  port=$(( 49152 + RANDOM % 2000 ))
  for i in 1 2 3 4 5; do # ss 查得到占用就往后挪，查不到/没 ss 就直接用
    ss -lun 2>/dev/null | grep -q ":$port[[:space:]]" || break
    port=$(( port + 1 ))
  done
  awk -v p="$port" '
    /^listen:/ && !done {print "listen: 127.0.0.1:" p; done=1; next}
    {print}
    END {if (!done) print "listen: 127.0.0.1:" p}
  ' "$src" > "$probe"
  "$HY2_BIN" server -c "$probe" >/dev/null 2>&1 &
  pid=$!
  alive=1
  for i in 1 2 3 4 5 6 7 8 9 10; do # 约 3 秒：配置坏/绑不上口都会在这期间退出
    kill -0 "$pid" 2>/dev/null || { alive=0; break; }
    sleep 0.3
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$probe"
  [[ "$alive" = "1" ]]
}

hy2_vpngate_apply() { # hy2_vpngate_apply <on|off> <端口> [本机公网IP]（由 lib/vpngate.sh 的 vpngate_apply 调用）：变换 -> 校验 -> 结构自检 -> 备份 -> 原子写 -> 重启；没接过线且 mode=off 时直接返回、不动文件；mode=on 必须带合法公网 IP（生成管理面直连豁免），缺了中止不动文件
  local mode="$1" port="$2" self_ip="${3:-}" tmp bak
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] Hysteria2 接线：mode=$mode，SOCKS 127.0.0.1:$port（route_all 全量）；备份 $HY2_CONFIG 后写入 outbounds/acl 两段、校验通过才重启 $HY2_SERVICE"
    return 0
  fi
  [[ -f "$HY2_CONFIG" ]] || { error "没找到 $HY2_CONFIG，Hysteria2 可能还没安装。"; return 1; }
  if [[ "$mode" = "on" ]] && ! valid_ipv4 "$self_ip"; then
    error "开接线需要本机公网 IP 生成管理面直连豁免规则，没拿到合法 IP，已中止（配置没动）。"; return 1
  fi
  if [[ "$mode" != "on" ]] && ! grep -qE '^(outbounds|acl):' "$HY2_CONFIG"; then
    info "Hysteria2 未接 VPNGate 线，无需变更。"; return 0
  fi
  tmp="$(mktemp)"
  hy2_vpngate_strip "$HY2_CONFIG" > "$tmp"
  if [[ "$mode" = "on" ]]; then hy2_vpngate_block "$port" "$self_ip" >> "$tmp"; fi
  hy2_bind_listen "$tmp" || true # 整份重写顺带把通配 listen 改绑主网卡地址（与安装模板口径一致）
  if cmp -s "$tmp" "$HY2_CONFIG"; then info "Hysteria2 配置已是最新接线状态，未改动。"; rm -f "$tmp"; return 0; fi
  validate_yaml "$tmp" || { error "接线后的 Hysteria2 配置校验没过，原配置没动。"; rm -f "$tmp"; return 1; }
  hy2_config_structure_ok "$tmp" "$(get_state hy2_obfs_enabled)" || { error "接线后的 Hysteria2 配置结构自检没过（auth/obfs 密码层级不对），原配置没动。"; rm -f "$tmp"; return 1; }
  hy2_vpngate_structure_ok "$tmp" "$mode" "$port" "$self_ip" || { error "接线后的 Hysteria2 配置结构自检没过（outbounds/acl 落点不对），原配置没动。"; rm -f "$tmp"; return 1; }
  if [[ "$mode" = "on" ]] && ! hy2_vpngate_probe_ok "$tmp"; then
    error "Hysteria2 原生冒烟校验（探针口实起 server）没过，原配置没动。"; rm -f "$tmp"; return 1
  fi
  bak="$(backup_file "$HY2_CONFIG" "hy2-vpngate")"; [[ -n "$bak" ]] && info "改 Hysteria2 接线前已备份原配置：$bak"
  atomic_write "$HY2_CONFIG" "$tmp"; rm -f "$tmp"
  if systemctl restart "$HY2_SERVICE" 2>/dev/null && systemctl is-active --quiet "$HY2_SERVICE"; then
    info "Hysteria2 已重启，VPNGate 接线生效。"
  else
    error "Hysteria2 重启失败：配置已写入但可能没生效，请查 systemctl status $HY2_SERVICE。"
    return 1
  fi
}

hy2_uninstall() {
  step "卸载 Hysteria2（只删 Hy2 自己的服务/配置/二进制）"
  # 顺带清理端口跳跃：开过或单元文件还在才清，没开过跳过
  if [[ "$(get_state hy2_hop_enabled)" = "1" || -f "$HY2_HOP_UNIT" ]]; then
    info "顺带清理端口跳跃规则和 ${HY2_HOP_SERVICE} 单元。"
    hy2_hop_disable
  fi
  backup_file "$HY2_CONFIG" "uninstall-hy2"
  echo "将删：$HY2_BIN、$HY2_CONFIG、${HY2_SERVICE}.service"; echo "保留：证书、/opt/vps-tools/、其他协议"
  confirm "确认卸载 Hysteria2 吗？" || return 1
  if [[ "$DRY_RUN" != "1" ]]; then systemctl disable --now "$HY2_SERVICE" 2>/dev/null || true; rm -f "$HY2_BIN" "$HY2_CONFIG" "/etc/systemd/system/${HY2_SERVICE}.service"; systemctl daemon-reload; fi
  set_state hy2_installed 0; set_state hy2_obfs_enabled 0; info "Hysteria2 已卸载。"
}

hy2_manage_menu() {
  # 老装进菜单先补两样：config 缺的 QUIC 保活段（只补不重启）、状态里丢的域名/密码/端口（从 config 回读）
  if hy2_installed; then hy2_ensure_quic; fi
  while true; do
    hy2_heal_state
    clear 2>/dev/null || true
    echo "== 管理 Hysteria2 =="; echo "已安装：$(hy2_installed && echo 是 || echo 否)  运行：$(hy2_running && echo 运行中 || echo 未运行)  端口：$(get_state hy2_port)  端口跳跃：$([[ "$(get_state hy2_hop_enabled)" = "1" ]] && echo "开($(get_state hy2_hop_range))" || echo 关)  混淆：$([[ "$(get_state hy2_obfs_enabled)" = "1" ]] && echo 开 || echo 关)"
    echo "1) 查看状态"
    echo "2) 启动"
    echo "3) 停止"
    echo "4) 重启"
    echo "5) 改密码"
    echo "6) 改域名"
    echo "7) 改端口"
    echo "8) 客户端配置（URI/二维码）"
    echo "9) 检查修复"
    echo "10) 卸载"
    echo "11) 端口跳跃开关"
    echo "12) 混淆开关"
    echo "13) 改伪装站"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) systemctl status "$HY2_SERVICE" --no-pager 2>/dev/null || echo "未安装或无 systemd 状态。"; echo "端口：$(port_status_line "$(get_state hy2_port)" udp) / $(firewall_check "$(get_state hy2_port)")"; pause;;
      2) systemctl start "$HY2_SERVICE";; 3) systemctl stop "$HY2_SERVICE";; 4) systemctl restart "$HY2_SERVICE";;
      5) pw="$(password_prompt Hysteria2)"; set_state hy2_password "$pw"; hy2_client_config "$(get_state domain)" "$pw" "$(get_state hy2_port)" || true; pause;;
      6) read -rp "新域名： " d; set_state domain "$d"; regenerate_all_clients; pause;;
      7) read -rp "新端口： " p; valid_port "$p" && set_state hy2_port "$p" && info "端口已改，请重启 Hysteria2 生效。" || error "端口无效。"; pause;;
      8) hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(get_state hy2_port)" || true; pause;;
      9) hy2_installed && validate_yaml "$HY2_CONFIG" && info "配置校验通过。" || error "配置或安装有问题，见诊断菜单。"; pause;;
      10) hy2_uninstall; pause;;
      11) hy2_hop_toggle; pause;;
      12) hy2_obfs_toggle; pause;;
      13) hy2_masquerade_change; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
