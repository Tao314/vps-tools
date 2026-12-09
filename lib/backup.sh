#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/backup.sh
# 备份与恢复 / 日志与诊断 / 更新 / 全局设置 / 客户端配置汇总
# 升级路径：脚本本体更新和协议核心更新分开；更新前备份，失败回滚；配置迁移先备份后校验。
set -Eeuo pipefail

do_backup() { # do_backup [备注] -> 备份文件路径
  local note="${1:-manual}" dest
  dest="${VPS_TOOLS_BACKUP_DIR}/backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  mkdir -p "$VPS_TOOLS_BACKUP_DIR"
  if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] 备份到 $dest" >&2; echo "$dest"; return 0; fi # 本函数靠 stdout 返回备份路径，UI 提示走 stderr，别混进返回值
  tar -czf "$dest" -C / "$VPS_TOOLS_DIR" etc/trojan etc/hysteria usr/local/etc/xray 2>/dev/null || tar -czf "$dest" "$VPS_TOOLS_DIR" 2>/dev/null || { error "备份失败。"; return 1; }
  chmod 600 "$dest"
  # 只保留最新 10 份
  ls -t "${VPS_TOOLS_BACKUP_DIR}"/backup-*.tar.gz 2>/dev/null | tail -n +11 | xargs -r rm -f
  log_msg "备份完成：$dest（$note）"; echo "$dest"
}

do_restore() { # do_restore <备份文件>
  local file="$1"
  [[ -f "$file" ]] || { error "备份文件不存在：$file"; return 1; }
  warn "恢复前先自动备一份当前状态（pre-restore），恢复后需重新检查服务。"
  do_backup "pre-restore" >/dev/null
  confirm "确认用 $file 恢复吗？当前配置将被覆盖。" || return 1
  if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] 恢复 $file"; return 0; fi
  tar -xzf "$file" -C / || { error "恢复失败，已保留 pre-restore 备份。"; return 1; }
  systemctl daemon-reload 2>/dev/null || true
  info "恢复完成，请重启相关协议服务并检查状态。"
}

backup_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 备份与恢复 =="; echo "备份目录：$VPS_TOOLS_BACKUP_DIR（保留最新 10 份）"
    ls -lt "${VPS_TOOLS_BACKUP_DIR}"/backup-*.tar.gz 2>/dev/null | head -10 || echo "暂无备份。"
    echo "1) 立即备份"
    echo "2) 恢复备份"
    echo "3) 下载备份（列出路径）"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) do_backup manual; pause;;
      2) read -rp "备份文件路径： " f; do_restore "$f"; pause;;
      3) ls -lt "${VPS_TOOLS_BACKUP_DIR}"/backup-*.tar.gz 2>/dev/null; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}

diagnose_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 日志与诊断 =="
    echo "1) 查看各协议状态"
    echo "2) 端口三层检查"
    echo "3) 查看日志"
    echo "4) 诊断损坏的安装"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) for s in trojan xray hysteria-server; do echo "$s：$(systemctl is-active "$s" 2>/dev/null || echo 未安装/未运行)"; done
         echo "Trojan 端口 $(get_state trojan_port)：$(port_status_line "$(get_state trojan_port)" tcp)"
         echo "Xray 端口 $(get_state xray_port)：$(port_status_line "$(get_state xray_port)" tcp)"
         echo "Hy2 端口 $(get_state hy2_port)：$(port_status_line "$(get_state hy2_port)" udp)"; pause;;
      2) for p in 80 10443 20443 30443; do echo "$p：监听 $(port_status_line "$p" tcp) / $(firewall_check "$p")"; done; security_group_hint "$(get_state domain)"; pause;;
      3) echo "--- vps-tools 日志 ---"; tail -50 "$VPS_TOOLS_LOG" 2>/dev/null || echo "暂无日志。"; echo "--- journalctl ---"; journalctl -u trojan.service -u xray.service -u hysteria-server.service -n 50 --no-pager 2>/dev/null || echo "无 journalctl 输出。"; pause;;
      4) takeover_diagnose; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}

settings_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 全局设置 =="
    echo "当前域名：$(get_state domain)  Trojan 端口：$(get_state trojan_port)  Xray 端口：$(get_state xray_port)  Hy2 端口：$(get_state hy2_port)"
    echo "1) 改域名（三个协议客户端配置一起重新生成）"
    echo "2) 改默认端口"
    echo "3) 查看当前配置"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) read -rp "新域名： " d; valid_domain "$d" && domain_resolves_to_local "$d" && { set_state domain "$d"; regenerate_all_clients; } || error "域名无效或解析不对。"; pause;;
      2) read -rp "Trojan 端口（留空不改）： " p; [[ -n "$p" ]] && valid_port "$p" && set_state trojan_port "$p"
         read -rp "Xray 端口（留空不改）： " p; [[ -n "$p" ]] && valid_port "$p" && set_state xray_port "$p"
         read -rp "Hy2 端口（留空不改）： " p; [[ -n "$p" ]] && valid_port "$p" && set_state hy2_port "$p"; info "端口已改，重启对应协议生效。"; pause;;
      3) cat "$VPS_TOOLS_STATE" 2>/dev/null | sed -E 's/(password|uuid|private_key)=.*/\1=***/'; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}

# 升级：脚本本体和协议核心分开，更新前备份，失败回滚，配置迁移先备份后校验
pkg_same() { # pkg_same <新包目录> <已装目录> -> 0=相同：整包递归比对，任一文件不同/缺失/多余都算有更新
  # 与 vps-tools.sh 自举 stub 内的 pkg_same 是同一口径的两份实现（自举时 lib 还没加载，那边只能自带一份），改一处必须同步另一处。
  # 只比 VERSION + 入口两个文件会漏检只改 lib 的修复批次（实测踩过），所以整包逐文件比。
  local new="$1" cur="$2"
  [[ -d "$new" && -d "$cur" ]] || return 1
  [[ -f "$new/lib/core.sh" && -f "$cur/lib/core.sh" ]] || return 1
  diff -rq --exclude=.git "$new" "$cur" >/dev/null 2>&1
}
script_pkg_dir() { # 当前运行脚本的整包目录：优先显式指定，其次入口已算好的 SCRIPT_DIR，最后按本文件位置推（lib/ 的上一级）
  if [[ -n "${VPS_TOOLS_SRC_DIR:-}" ]]; then echo "$VPS_TOOLS_SRC_DIR"; return 0; fi
  if [[ -n "${SCRIPT_DIR:-}" && -f "${SCRIPT_DIR}/lib/core.sh" ]]; then echo "$SCRIPT_DIR"; return 0; fi
  (cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)
}
upgrade_script() {
  step "更新 vps-tools 脚本本体"
  warn "更新前先备份脚本和配置。"
  do_backup "pre-upgrade-script" >/dev/null
  local pkg_dir; pkg_dir="$(script_pkg_dir)"
  # 开发机 checkout（目录里有 .git）走 git pull；正式装机是 tarball 整包、没有 git，走整包比对/替换（与一键自举同一套口径）
  if [[ -d "$pkg_dir/.git" ]]; then
    if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] git pull --ff-only（开发机 checkout：$pkg_dir）"; return 0; fi
    (cd "$pkg_dir" && git pull --ff-only) || { error "更新失败，已保留备份，请用备份恢复。"; return 1; }
    bash -n "$pkg_dir/vps-tools.sh" || { error "新脚本语法校验失败，请回滚。"; return 1; }
    info "脚本本体更新完成。"
    return 0
  fi
  local url="${VPS_TOOLS_TARBALL_URL:-https://github.com/Tao314/vps-tools/archive/refs/heads/main.tar.gz}"
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 整包更新：下载 $url，解压后与已装整包 $pkg_dir 做整包比较（逐文件递归比对），不同才替换（旧整包改名备份 .bak-<日期时间>），新入口 bash -n 校验失败自动恢复备份。"
    return 0
  fi
  command -v curl >/dev/null 2>&1 || { error "缺少 curl，无法下载更新。"; return 1; }
  command -v tar >/dev/null 2>&1 || { error "缺少 tar，无法解压更新。"; return 1; }
  local tmpdir pkg_new bak
  tmpdir="$(mktemp -d)"; pkg_new="$tmpdir/pkg"
  if ! { curl -fsSL "$url" -o "$tmpdir/vps-tools.tar.gz" 2>/dev/null \
     && mkdir -p "$pkg_new" \
     && tar -xzf "$tmpdir/vps-tools.tar.gz" --strip-components=1 -C "$pkg_new" 2>/dev/null \
     && [[ -f "$pkg_new/lib/core.sh" && -f "$pkg_new/vps-tools.sh" ]]; }; then
    error "下载或解压最新版整包失败，已保留现状（备份已做），未做任何替换：$url"
    rm -rf "$tmpdir"; return 1
  fi
  if pkg_same "$pkg_new" "$pkg_dir"; then
    info "脚本本体已是最新版（v${VPS_TOOLS_VERSION} · ${VPS_TOOLS_RELEASE_DATE}）。"
    rm -rf "$tmpdir"; return 0
  fi
  bak="${pkg_dir}.bak-$(date +%Y%m%d-%H%M%S)"
  if [[ -d "$pkg_dir" ]]; then
    mv "$pkg_dir" "$bak" || { error "旧整包改名备份失败，未做替换。"; rm -rf "$tmpdir"; return 1; }
  fi
  mkdir -p "$pkg_dir"
  if ! cp -a "$pkg_new/." "$pkg_dir/" || ! bash -n "$pkg_dir/vps-tools.sh"; then
    error "新整包写入或语法校验失败，已自动恢复备份 $bak，请退出脚本重新打开。"
    rm -rf "$pkg_dir"; if [[ -d "$bak" ]]; then mv "$bak" "$pkg_dir"; fi
    rm -rf "$tmpdir"; return 1
  fi
  rm -rf "$tmpdir"
  info "脚本本体更新完成，请退出脚本重新打开（或重跑一键命令）生效。"
}
upgrade_core() { # upgrade_core <trojan|xray|hy2>
  step "更新协议核心：$1（与脚本本体分开）"
  do_backup "pre-upgrade-$1" >/dev/null
  case "$1" in
    trojan) trojan_install "$(get_state domain)" "$(get_state trojan_password)" "$(get_state trojan_port)" ;;
    xray) xray_install "$(get_state domain)" "$(get_state xray_port)" ;;
    hy2) hy2_install "$(get_state domain)" "$(get_state hy2_password)" "$(get_state hy2_port)" ;;
    *) error "未知协议：$1"; return 1;;
  esac
  info "$1 核心更新完成（失败时用备份恢复）。"
}
migrate_config() { # migrate_config <旧版本>：配置格式变了才走，迁移前备份、迁移后校验
  local old="$1"
  [[ "$old" = "$VPS_TOOLS_VERSION" ]] && { info "配置已是最新版本，无需迁移。"; return 0; }
  warn "配置版本 $old -> $VPS_TOOLS_VERSION，迁移前先备份。"
  do_backup "pre-migrate-$old" >/dev/null
  set_state config_version "$VPS_TOOLS_VERSION"
  info "迁移完成（已校验状态文件可读）。"
}

upgrade_menu() {
  while true; do
    clear 2>/dev/null || true
    echo "== 更新 vps-tools =="; echo "当前版本：v$VPS_TOOLS_VERSION · $VPS_TOOLS_RELEASE_DATE"
    echo "1) 更新脚本本体"
    echo "2) 更新 Trojan 核心"
    echo "3) 更新 Xray 核心"
    echo "4) 更新 Hysteria2 核心"
    echo "5) 配置迁移检查"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) upgrade_script; pause;; 2) upgrade_core trojan; pause;; 3) upgrade_core xray; pause;; 4) upgrade_core hy2; pause;;
      5) migrate_config "$(get_state config_version || echo 1.0.0)"; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}

# 客户端配置汇总 + 换域名后三个协议一起重新生成
regenerate_all_clients() {
  local domain; domain="$(get_state domain)"; [[ -n "$domain" ]] || return 0
  trojan_installed && trojan_client_config "$domain" "$(get_state trojan_password)" "$(get_state trojan_port)" || true
  xray_installed && xray_client_config "$domain" "$(get_state xray_port)" || true
  xray_installed && [[ "$(get_state trojanx_enabled)" = "1" ]] && trojanx_client_config "$domain" "$(get_state trojanx_password)" "$(get_state trojanx_port)" || true
  hy2_installed && hy2_client_config "$domain" "$(get_state hy2_password)" "$(get_state hy2_port)" || true
  info "三个协议的客户端配置已按新域名重新生成。"
}
show_all_clients() {
  echo "== 查看状态与客户端配置 =="
  echo "域名：$(get_state domain)"
  echo "--- Trojan ---"; echo "已安装：$(trojan_installed && echo 是 || echo 否) 运行：$(trojan_running && echo 运行中 || echo 未运行) 端口：$(get_state trojan_port) 证书到期：$(cert_expiry "${VPS_TOOLS_CERTS}/$(get_state domain).crt" 2>/dev/null || echo 未知)"
  echo "--- Xray ---"; echo "已安装：$(xray_installed && echo 是 || echo 否) 运行：$(xray_running && echo 运行中 || echo 未运行) 端口：$(get_state xray_port)"
  echo "--- Hysteria2 ---"; echo "已安装：$(hy2_installed && echo 是 || echo 否) 运行：$(hy2_running && echo 运行中 || echo 未运行) 端口：$(get_state hy2_port)"
  echo "--- 客户端配置（只在主动进本页时显示，不打日志）---"
  trojan_installed && trojan_client_config "$(get_state domain)" "$(get_state trojan_password)" "$(get_state trojan_port)" || echo "Trojan 未安装。"
  xray_installed && xray_client_config "$(get_state domain)" "$(get_state xray_port)" || echo "Xray 未安装。"
  hy2_installed && hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(get_state hy2_port)" || echo "Hysteria2 未安装。"
}
