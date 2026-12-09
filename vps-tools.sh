#!/usr/bin/env bash
# vps-tools v3.0.0 - 集成版入口
# 一个入口 + 模块，统一管理 Trojan / Xray / Hysteria2，外加 BBR、WARP、接管、备份恢复。
# 用法：sudo bash vps-tools.sh        一键：bash <(curl -fsSL https://raw.githubusercontent.com/Tao314/vps-tools/main/vps-tools.sh)
# 干跑测试：VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test bash vps-tools.sh
set -Eeuo pipefail

# 自举：bash <(curl ...) 进程替换运行时，BASH_SOURCE 是 /dev/fd/63，
# 旁边没有 lib/，必须先把整包下到本机再转交执行，否则报 /dev/fd/lib/core.sh 不存在。
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || echo /dev/fd)"
if [[ ! -f "$SCRIPT_DIR/lib/core.sh" ]]; then
  SRC_DIR="${VPS_TOOLS_SRC_DIR:-/usr/local/share/vps-tools}"
  TARBALL_URL="${VPS_TOOLS_TARBALL_URL:-https://github.com/Tao314/vps-tools/archive/refs/heads/main.tar.gz}"
  # 自举必须每次都下载新整包比对，不能本机有旧包就直接跑旧包（旧逻辑会让一键命令永远跑旧版、新功能拉不到）。
  # 比较办法：整包递归比对（pkg_same）——只改 lib 的修复批次，版本号和入口文件都不变，
  # 只比 VERSION + 入口两个文件会漏检（实测踩过：修复推了、装机却报“已是最新”），整包逐文件比才兜得住。
  # 不同才替换：旧整包改名备份到 ${SRC_DIR}.bak-<日期>；状态在 /opt/vps-tools，不在这个目录里，替换不影响状态。
  # 已存整包若是开发 checkout（含 .git），跳过整包替换、直接用本机这份，别把人家的仓库冲掉。
  pkg_same() { # pkg_same <新包目录> <已装目录> -> 0=相同：整包递归比对，任一文件不同/缺失/多余都算有更新
    # 与 lib/backup.sh 的 pkg_same 是同一口径的两份实现（自举时 lib 还没加载，只能自带一份），改一处必须同步另一处。
    local new="$1" cur="$2"
    [[ -d "$new" && -d "$cur" ]] || return 1
    [[ -f "$new/lib/core.sh" && -f "$cur/lib/core.sh" ]] || return 1
    diff -rq --exclude=.git "$new" "$cur" >/dev/null 2>&1
  }
  if [[ "${VPS_TOOLS_DRY_RUN:-0}" = "1" ]]; then
    echo "[干跑] 一键自举：下载 $TARBALL_URL，解压后与 $SRC_DIR 的已存整包做整包比较（逐文件递归比对），不同才替换（旧整包改名备份）；下载失败回退用本机已存整包并提示在用旧版。"
    if [[ -f "$SRC_DIR/vps-tools.sh" ]]; then exec bash "$SRC_DIR/vps-tools.sh" "$@"; fi
    echo "[干跑] 本机没有已存整包，干跑到此为止。"
    exit 0
  fi
  command -v curl >/dev/null 2>&1 || { echo "缺少 curl，请先装 curl。"; exit 1; }
  command -v tar >/dev/null 2>&1 || { echo "缺少 tar，请先装 tar。"; exit 1; }
  tmpdir="$(mktemp -d)"
  pkg_new=""
  if curl -fsSL "$TARBALL_URL" -o "$tmpdir/vps-tools.tar.gz" 2>/dev/null \
     && mkdir -p "$tmpdir/pkg" \
     && tar -xzf "$tmpdir/vps-tools.tar.gz" --strip-components=1 -C "$tmpdir/pkg" 2>/dev/null \
     && [[ -f "$tmpdir/pkg/lib/core.sh" ]]; then
    pkg_new="$tmpdir/pkg"
  else
    echo "[注意] 下载最新版整包失败，改用本机已存整包继续（可能是旧版，新功能不一定有）。"
  fi
  if [[ -n "$pkg_new" ]]; then
    if [[ -d "$SRC_DIR/.git" ]]; then
      echo "一键运行：已存整包 $SRC_DIR 是开发 checkout（含 .git），跳过整包替换，直接使用本机已存整包。"
    elif pkg_same "$pkg_new" "$SRC_DIR"; then
      echo "一键运行：本机整包已是最新版，直接使用 $SRC_DIR。"
    else
      echo "一键运行：整包有更新，替换 $SRC_DIR（旧整包改名备份）。"
      if [[ -d "$SRC_DIR" ]]; then mv "$SRC_DIR" "${SRC_DIR}.bak-$(date +%Y%m%d-%H%M%S)"; fi
      mkdir -p "$SRC_DIR"
      cp -a "$pkg_new/." "$SRC_DIR/"
    fi
  elif [[ ! -f "$SRC_DIR/lib/core.sh" ]]; then
    echo "下载失败且本机没有已存整包，无法继续：$TARBALL_URL"
    rm -rf "$tmpdir"; exit 1
  fi
  rm -rf "$tmpdir"
  exec bash "$SRC_DIR/vps-tools.sh" "$@"
fi
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/core.sh"
source "$SCRIPT_DIR/lib/domain_ssl.sh"
source "$SCRIPT_DIR/lib/trojan.sh"
source "$SCRIPT_DIR/lib/xray.sh"
source "$SCRIPT_DIR/lib/hysteria2.sh"
source "$SCRIPT_DIR/lib/bbr.sh"
source "$SCRIPT_DIR/lib/warp.sh"
source "$SCRIPT_DIR/lib/takeover.sh"
source "$SCRIPT_DIR/lib/backup.sh"
source "$SCRIPT_DIR/lib/vpngate.sh"

install_dependencies() {
  step "安装依赖"
  if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] apt-get install curl ca-certificates qrencode iproute2 xz-utils unzip openssl python3"; return 0; fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update && apt-get install -y curl ca-certificates qrencode iproute2 xz-utils unzip openssl python3
}

# 安装向导：系统检查 -> 域名 -> 密码 -> SSL -> 端口 -> 确认，确认前不改任何配置；
# Hy2 加长版 9 步：端口之后、确认之前多问混淆 -> 伪装站 -> 端口跳跃，Trojan/Xray 仍是 6 步原样
install_wizard() { # install_wizard <trojan|xray|hy2>
  local proto="$1" domain password port p
  local total=6 obfs_on=0 masq_url="" masq_in="" hop_on=0 trojanx_on=0 trojanx_password="" trojanx_port=""
  [[ "$proto" = "hy2" ]] && total=9
  echo "== 安装向导：$proto（$total 步，确认前不改任何配置）=="
  echo "[1/$total] 系统检查"; check_system || { error "系统检查未通过。"; return 1; }
  echo "[2/$total] 域名"; read -rp "域名（用户自解析到本机）： " domain
  valid_domain "$domain" || { error "域名格式不对。"; return 1; }
  domain_resolves_to_local "$domain" || return 1
  echo "[3/$total] 密码"
  case "$proto" in trojan|hy2) password="$(password_prompt "$proto")";; xray) password=""; info "Xray 用 UUID，不用密码。"; esac
  echo "[4/$total] SSL"
  case "$proto" in
    trojan|hy2) install_cert_for_domain "$domain" || { warn "证书未就绪，Trojan/Hy2 需要证书才能跑，请先处理证书。"; return 1; };;
    xray) info "Xray 用 Reality，不用自己的证书，跳过 SSL 申请。";;
  esac
  echo "[5/$total] 端口"
  case "$proto" in trojan) port="${TROJAN_DEFAULT_PORT}";; xray) port="${XRAY_DEFAULT_PORT}";; hy2) port="${HY2_DEFAULT_PORT}";; esac
  read -rp "端口（默认 $port）： " p; [[ -n "$p" ]] && port="$p"
  valid_port "$port" || { error "端口无效。"; return 1; }
  echo "监听：$(port_status_line "$port" tcp) / 防火墙：$(firewall_check "$port")"; security_group_hint "$domain"
  if [[ "$proto" = "hy2" ]]; then
    echo "[6/$total] 混淆（Salamander）"
    echo "开启后装完第一次生成的客户端配置就带 obfs 参数；不开的话装完也能在管理菜单 12) 里开。"
    if confirm "是否开启混淆？"; then obfs_on=1; fi
    echo "[7/$total] 伪装站"
    echo "探测流量看到的是这个网站的内容；校验规则与管理菜单 13) 改伪装站相同（必须 https、不能跳转到另一个域名）。"
    while true; do
      read -rp "伪装站地址（回车用默认 $HY2_MASQUERADE_DEFAULT_URL）： " masq_in || masq_in=""
      masq_url="${masq_in:-$HY2_MASQUERADE_DEFAULT_URL}"
      hy2_masquerade_check "$masq_url" && break
      if confirm "这个伪装站用不了，换用默认微软继续吗？"; then masq_url="$HY2_MASQUERADE_DEFAULT_URL"; break; fi
      echo "请重新输入伪装站地址。"
    done
    echo "[8/$total] 端口跳跃"
    echo "开启后 UDP $HY2_HOP_DEFAULT_RANGE 一段端口都会转发到 Hy2 端口；移动网络（5G）下可能帮倒忙，默认不开，装完也能在管理菜单 11) 里开。"
    if confirm "是否开启端口跳跃？"; then hop_on=1; fi
  fi
  if [[ "$proto" = "xray" ]]; then
    echo "[附加] trojan-x（Xray 内置 Trojan 入站）"
    echo "开启后同一个 Xray 进程多一个 Trojan 入站（真 TLS 证书），老 Trojan 客户端可直接连；默认不开，装完也能在 Xray 管理菜单 10) 里开。"
    if confirm "是否同时开启 trojan-x？"; then
      trojanx_on=1
      trojanx_password="$(password_prompt trojan-x)"
      read -rp "trojan-x 端口（默认 $TROJANX_DEFAULT_PORT）： " trojanx_port
      trojanx_port="${trojanx_port:-$TROJANX_DEFAULT_PORT}"
      valid_port "$trojanx_port" || { error "trojan-x 端口无效。"; return 1; }
      [[ "$trojanx_port" != "$port" ]] || { error "trojan-x 端口不能和 Xray 端口相同。"; return 1; }
      echo "trojan-x 需要域名证书（Reality 本身不用自己的证书）："
      install_cert_for_domain "$domain" || { warn "证书未就绪，trojan-x 需要证书才能跑，请先处理证书。"; return 1; }
    fi
  fi
  echo "[$total/$total] 确认"
  echo "协议：$proto  域名：$domain  端口：$port"
  if [[ "$proto" = "hy2" ]]; then
    echo "混淆：$([[ "$obfs_on" = "1" ]] && echo "开（Salamander）" || echo "关")  伪装站：$masq_url  端口跳跃：$([[ "$hop_on" = "1" ]] && echo "开（$HY2_HOP_DEFAULT_RANGE）" || echo "关")"
  fi
  if [[ "$proto" = "xray" ]]; then
    echo "trojan-x：$([[ "$trojanx_on" = "1" ]] && echo "开（Trojan 入站，端口 $trojanx_port，真 TLS）" || echo "关")"
  fi
  confirm "确认安装吗？" || { info "已取消，什么都没改。"; return 1; }
  set_state domain "$domain"
  case "$proto" in
    trojan) trojan_install "$domain" "$password" "$port" ;;
    xray) xray_install "$domain" "$port" "$trojanx_on" "$trojanx_password" "$trojanx_port" ;;
    hy2) hy2_install "$domain" "$password" "$port" "$obfs_on" "$masq_url" "$hop_on" ;;
  esac
}

install_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 安装协议 =="
    echo "1) 安装 Trojan（10443/TCP）"
    echo "2) 安装 Xray（20443/TCP，VLESS+Reality+Vision）"
    echo "3) 安装 Hysteria2（30443/UDP）"
    echo "4) 安装 VPNGate 住宅网关（本地 SOCKS 127.0.0.1:17928）"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) install_wizard trojan; pause;;
      2) install_wizard xray; pause;;
      3) install_wizard hy2; pause;;
      4) vpngate_install; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}

manage_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 管理已安装协议 =="
    echo "1) 管理 Trojan"
    echo "2) 管理 Xray"
    echo "3) 管理 Hysteria2"
    echo "4) 管理 VPNGate 网关"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) trojan_manage_menu;; 2) xray_manage_menu;; 3) hy2_manage_menu;; 4) vpngate_manage_menu;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}

main_menu() {
  require_root; ensure_dirs; detect_os_arch
  set_state config_version "${VPS_TOOLS_VERSION}" 2>/dev/null || true
  check_latest_version
  while true; do
    clear 2>/dev/null || true
    echo "========================================"
    echo "  vps-tools v${VPS_TOOLS_VERSION} · ${VPS_TOOLS_RELEASE_DATE}  集成版"
    [[ -n "$UPDATE_NOTICE" ]] && echo -e "${YELLOW}  $UPDATE_NOTICE${RESET}"
    echo "  Trojan / Xray / Hysteria2 统一管理"
    echo "========================================"
    echo "1) 查看状态与客户端配置"
    echo "2) 安装协议"
    echo "3) 管理已安装协议"
    echo "4) 接管已安装工具"
    echo "5) 域名与 SSL"
    echo "6) 备份与恢复"
    echo "7) BBR 网络优化"
    echo "8) WARP 出站"
    echo "9) 全局设置"
    echo "10) 日志与诊断"
    echo "11) 更新 vps-tools"
    echo "0) 退出"
    read -rp "选： " choice
    case "$choice" in
      1) show_all_clients; pause;;
      2) install_menu;;
      3) manage_menu;;
      4) takeover_menu;;
      5) domain_ssl_menu;;
      6) backup_menu;;
      7) bbr_menu;;
      8) warp_menu;;
      9) settings_menu;;
      10) diagnose_menu;;
      11) upgrade_menu;;
      0) echo "再见。"; exit 0;;
      *) echo "无效选项，请重新选。"; sleep 1;;
    esac
  done
}

# 直接子命令（方便脚本调用 / 测试）：status | install trojan | bbr | warp | backup
case "${1:-}" in
  status) require_root; ensure_dirs; show_all_clients; exit 0;;
  install) install_wizard "${2:-trojan}"; exit $?;;
  bbr) bbr_menu; exit 0;;
  warp) warp_menu; exit 0;;
  vpngate) vpngate_manage_menu; exit 0;;
  backup) do_backup manual; exit 0;;
  --version|-v) echo "vps-tools v${VPS_TOOLS_VERSION}"; exit 0;;
  --help|-h) echo "用法：sudo bash vps-tools.sh [status|install <trojan|xray|hy2>|bbr|warp|vpngate|backup|--version]"; exit 0;;
  "") main_menu;;
  *) echo "未知参数：$1，用 --help 查看。"; exit 1;;
esac
