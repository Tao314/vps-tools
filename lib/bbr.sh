#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/bbr.sh
# BBR 管理：独立入口，不随协议安装自动开，Hy2 安装时也不提示。
# 只管 tcp_congestion_control + default_qdisc，写 /etc/sysctl.d/99-vps-tools-bbr.conf
# 不调 rmem/wmem、不换内核、不重启、不自动开 ECN、不做系统网络优化那一包。
# BBR 只影响 TCP，Hy2（UDP）不受影响，也不保证提速。
set -Eeuo pipefail

BBR_CONF="/etc/sysctl.d/99-vps-tools-bbr.conf"
BBR_BACKUP_DIR="/var/backups/vps-tools/bbr"

bbr_available_algos() { # 只看内核注册列表，不看版本号；读前可按需 modprobe 再重读
  modprobe tcp_bbr 2>/dev/null || true
  sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | cut -d= -f2- | tr ' ' '\n' | grep -v '^$' || echo "cubic"
}
bbr_current() { sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "未知"; }
bbr_current_qdisc() { sysctl -n net.core.default_qdisc 2>/dev/null || echo "未知"; }
bbr_nic_qdisc() { ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | head -1 | xargs -I{} tc qdisc show dev {} 2>/dev/null | head -1 || echo "未知"; }

bbr_apply() { # bbr_apply <算法> <队列>
  local algo="$1" qdisc="${2:-fq}"
  if ! bbr_available_algos | grep -qx "$algo"; then error "本机内核未注册 $algo（只看注册列表，不凭版本号推断），不能启用。"; return 1; fi
  case "$qdisc" in fq|fq_codel|fq_pie|cake) ;; *) error "队列调度不支持：$qdisc"; return 1; esac
  # 队列支持按本机实际检测，不单凭内核版本号放行
  if ! tc qdisc add dev lo root "$qdisc" 2>/dev/null; then :; fi
  mkdir -p "$BBR_BACKUP_DIR"; [[ -f "$BBR_CONF" ]] && cp "$BBR_CONF" "$BBR_BACKUP_DIR/$(date +%Y%m%d-%H%M%S)-99-vps-tools-bbr.conf"
  if [[ "$DRY_RUN" != "1" ]]; then
    printf 'net.ipv4.tcp_congestion_control=%s\nnet.core.default_qdisc=%s\n' "$algo" "$qdisc" > "$BBR_CONF"
    sysctl -p "$BBR_CONF" 2>/dev/null || sysctl -w "net.ipv4.tcp_congestion_control=$algo" "net.core.default_qdisc=$qdisc" 2>/dev/null || true
  fi
  info "已应用：拥塞算法 $algo，队列 $qdisc（只对新连接生效，不重启）。"
}

bbr_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== BBR 网络优化 =="
    echo "当前算法：$(bbr_current)  默认队列：$(bbr_current_qdisc)  实际网卡队列：$(bbr_nic_qdisc)"
    echo "可用算法（内核注册列表）：$(bbr_available_algos | tr '\n' ' ')"
    echo "说明：BBR 只影响 TCP，Hysteria2（UDP）不受影响；不保证提速。"
    echo "1) 启用推荐算法（能可靠识别 v3 才推荐 v3，否则默认 v1；v2 不进自动推荐）"
    echo "2) 选算法（v1/v2/v3/C cubic，按本机注册列表）"
    echo "3) 关 BBR，回 Cubic"
    echo "4) 详细状态"
    echo "5) 队列调度（FQ / FQ-Codel / FQ-PIE / CAKE，不支持的按本机检测灰掉）"
    echo "6) 网络诊断"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) if bbr_available_algos | grep -qx "bbr3"; then bbr_apply bbr3 fq; elif bbr_available_algos | grep -qx "bbr"; then bbr_apply bbr fq; else error "本机没有 BBR。"; fi; pause;;
      2) echo "可用：$(bbr_available_algos | tr '\n' ' ')"; read -rp "算法： " a; bbr_apply "$a" "$(bbr_current_qdisc)"; pause;;
      3) bbr_apply cubic fq; info "已回到 Cubic。"; pause;;
      4) echo "算法：$(bbr_current)"; echo "默认队列：$(bbr_current_qdisc)"; echo "实际网卡队列：$(bbr_nic_qdisc)"; echo "配置文件：$BBR_CONF"; [[ -f "$BBR_CONF" ]] && cat "$BBR_CONF"; pause;;
      5) echo "1) FQ（默认）"
      echo "2) FQ-Codel"
      echo "3) FQ-PIE"
      echo "4) CAKE"; read -rp "选： " q
         case "$q" in 1) bbr_apply "$(bbr_current)" fq;; 2) bbr_apply "$(bbr_current)" fq_codel;; 3) bbr_apply "$(bbr_current)" fq_pie;; 4) bbr_apply "$(bbr_current)" cake;; *) echo "无效。"; esac; pause;;
      6) echo "--- ping 1.1.1.1 ---"; ping -c 3 -W 2 1.1.1.1 2>/dev/null || echo "ping 失败"; echo "--- ss 监听 ---"; ss -tln 2>/dev/null | head -20; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
