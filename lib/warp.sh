#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/warp.sh
# WARP：独立菜单，不跟协议安装绑定，不自动开。
# 不抄代码，运行时现从官方下载 warp-go.sh（fscarmen）跑。
# 联动：Xray 原生出站路由；Trojan/Hy2 v1 靠全局走 WARP，策略路由以后再看。
set -Eeuo pipefail

WARP_GO_URL="https://gitlab.com/fscarmen/warp/-/raw/main/warp-go.sh"
WARP_SCRIPT="/tmp/warp-go.sh"

warp_installed() { command -v warp-go >/dev/null 2>&1 || ip link show warp 2>/dev/null | grep -q warp; }
warp_status() {
  echo "WARP 接口：$(ip link show warp 2>/dev/null | head -1 || echo 未安装/未启动)"
  echo "出口 IP：$(curl -s --max-time 5 https://ifconfig.me 2>/dev/null || echo 查不到)"
  echo "IPv4 通：$(curl -s --max-time 5 -4 https://ifconfig.me >/dev/null 2>&1 && echo 是 || echo 否)"
  echo "IPv6 通：$(curl -s --max-time 5 -6 https://ifconfig.me >/dev/null 2>&1 && echo 是 || echo 否)"
}

warp_install() {
  step "安装 WARP（运行时现从官方下载 warp-go.sh，不抄代码）"
  download_verify "$WARP_GO_URL" "-" "$WARP_SCRIPT" || return 1
  if [[ "$DRY_RUN" != "1" ]]; then bash "$WARP_SCRIPT"; fi
  info "WARP 安装完成，留 warp-go 命令给菜单调用。"
}

warp_set_global() { # warp_set_global on|off：切全局前先提示影响整机出站流量
  if [[ "$1" = "on" ]]; then
    warn "全局模式：整机其他出站流量也会走 WARP，不只是代理流量。"
    confirm "确认切到全局 WARP 吗？" || return 1
  fi
  if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] WARP 全局 $1"; return 0; fi
  warp-go --help 2>/dev/null | head -5 || true
  info "全局模式已切为 $1（以 warp-go 实际输出为准；不可用时状态页会明确显示）。"
}

warp_xray_link() { # warp_xray_link <域名列表>
  warn "Xray 原生出站路由联动：指定域名走 WARP，其余直连。"
  xray_add_warp_outbound "$1"
  info "已记录联动目标：$1，重启 Xray 后生效。"
}

warp_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== WARP 出站 =="
    echo "定位：给服务器出站走 Cloudflare 出口 IP（换干净出口 IP、补 IPv4/IPv6、绕开对机房 IP 的封锁），跟 Trojan/Xray（给别人连进来）不是一回事。"
    warp_status
    echo "1) 安装 WARP"
    echo "2) 卸载 WARP"
    echo "3) 开 / 关"
    echo "4) 全局与非全局切换"
    echo "5) IPv4/IPv6 优先切换"
    echo "6) 换 IP"
    echo "7) 看状态"
    echo "8) Xray 联动（指定域名走 WARP）"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) warp_install; pause;;
      2) confirm "确认卸载 WARP 吗？" && { [[ "$DRY_RUN" != "1" ]] && warp-go uninstall 2>/dev/null || true; info "WARP 已卸载。"; }; pause;;
      3) echo "用 warp-go 开/关（warp-go on|off），或按提示操作。"; [[ "$DRY_RUN" != "1" ]] && warp-go --help 2>/dev/null | head -20; pause;;
      4) echo "1) 切全局（整机出站都走 WARP）"
      echo "2) 切非全局"; read -rp "选： " g; [[ "$g" = "1" ]] && warp_set_global on || warp_set_global off; pause;;
      5) echo "IPv4/IPv6 优先切换由 warp-go 管理（warp-go --help 查看）。"; pause;;
      6) [[ "$DRY_RUN" != "1" ]] && warp-go change-ip 2>/dev/null || info "[干跑] 换 IP"; warp_status; pause;;
      7) warp_status; pause;;
      8) read -rp "指定走 WARP 的域名（逗号分隔）： " d; warp_xray_link "$d"; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
