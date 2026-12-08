#!/usr/bin/env bash
# vps-tools v3.0.0 - lib/core.sh
# P0 公共框架：日志 / 状态 / 备份 / 原子写 / 下载校验 / 端口 / 域名 / 密码 / 二维码
# 只被 vps-tools.sh 引用，不单独执行。
set -Eeuo pipefail

VPS_TOOLS_VERSION="3.0.0"
VPS_TOOLS_RELEASE_DATE="2026-12-07"
VPS_TOOLS_DIR="${VPS_TOOLS_DIR:-/opt/vps-tools}"
VPS_TOOLS_STATE="${VPS_TOOLS_DIR}/state.conf"
VPS_TOOLS_CERTS="${VPS_TOOLS_DIR}/certs"
VPS_TOOLS_CLIENTS="${VPS_TOOLS_DIR}/clients"
VPS_TOOLS_BACKUP_DIR="${VPS_TOOLS_BACKUP_DIR:-/var/backups/vps-tools}"
VPS_TOOLS_LOG="${VPS_TOOLS_LOG:-/var/log/vps-tools.log}"
DRY_RUN="${VPS_TOOLS_DRY_RUN:-0}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; RESET='\033[0m'

info()  { echo -e "${GREEN}[信息]${RESET} $*"; }
warn()  { echo -e "${YELLOW}[注意]${RESET} $*"; }
error() { echo -e "${RED}[错误]${RESET} $*" >&2; }
step()  { echo -e "${CYAN}== $* ==${RESET}"; }
log_msg() { local d; d="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '?')"; mkdir -p "$(dirname "$VPS_TOOLS_LOG")" 2>/dev/null || true; echo "[$d] $*" >> "$VPS_TOOLS_LOG" 2>/dev/null || true; }
pause() { [[ "${DRY_RUN}" = "1" ]] && return 0; echo; read -rp "按回车返回..." _; }

confirm() { # confirm "提示" -> 0=yes
  local prompt="$1" ans
  read -rp "$prompt [y/N] " ans || return 1
  [[ "$ans" = "y" || "$ans" = "Y" ]]
}

require_root() {
  if [[ "$DRY_RUN" = "1" ]]; then return 0; fi
  if [[ "$EUID" -ne 0 ]]; then error "请用 root 运行。"; exit 1; fi
}

detect_os_arch() {
  ARCH="$(uname -m)"
  case "$ARCH" in x86_64) ARCH_LABEL="amd64";; aarch64|arm64) ARCH_LABEL="arm64";; *) ARCH_LABEL="$ARCH";; esac
  if [[ -f /etc/os-release ]]; then . /etc/os-release; OS_ID="${ID:-unknown}"; OS_VER="${VERSION_ID:-}"; else OS_ID="unknown"; OS_VER=""; fi
}

check_system() {
  detect_os_arch
  echo "系统：${OS_ID} ${OS_VER} / ${ARCH}（${ARCH_LABEL}）"
  command -v systemctl >/dev/null 2>&1 || { error "未检测到 systemd。"; return 1; }
  command -v curl >/dev/null 2>&1 || warn "未装 curl，安装协议前需先装依赖。"
  return 0
}

ensure_dirs() {
  mkdir -p "$VPS_TOOLS_DIR" "$VPS_TOOLS_CERTS" "$VPS_TOOLS_CLIENTS" "$VPS_TOOLS_BACKUP_DIR"
  chmod 700 "$VPS_TOOLS_DIR" 2>/dev/null || true
  touch "$VPS_TOOLS_STATE" 2>/dev/null || true
  chmod 600 "$VPS_TOOLS_STATE" 2>/dev/null || true
}

# --- 状态（key=value，0600）---
get_state() { grep -E "^$1=" "$VPS_TOOLS_STATE" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
set_state() { # set_state key value
  ensure_dirs
  local tmp; tmp="$(mktemp)"
  grep -vE "^$1=" "$VPS_TOOLS_STATE" 2>/dev/null > "$tmp" || true
  printf '%s=%s\n' "$1" "$2" >> "$tmp"
  mv "$tmp" "$VPS_TOOLS_STATE"; chmod 600 "$VPS_TOOLS_STATE"
}

# --- 备份 / 原子写 ---
backup_file() { # backup_file <文件> <子目录> -> 备份路径
  local src="$1" sub="${2:-manual}" dest
  [[ -e "$src" ]] || return 0
  dest="${VPS_TOOLS_BACKUP_DIR}/${sub}/$(date +%Y%m%d-%H%M%S)-$(basename "$src")"
  mkdir -p "$(dirname "$dest")"; cp -a "$src" "$dest"; chmod 600 "$dest" 2>/dev/null || true
  echo "$dest"
}
atomic_write() { # atomic_write <目标> <内容文件>：先写临时文件再 mv
  local dest="$1" src="$2" tmp
  tmp="$(mktemp "$(dirname "$dest")/.tmp.XXXXXX")"
  cp "$src" "$tmp"; chmod 600 "$tmp" 2>/dev/null || true
  mv "$tmp" "$dest"
}
validate_json() { python3 -m json.tool "$1" >/dev/null 2>&1 || jq -e . "$1" >/dev/null 2>&1; }
validate_yaml() { python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$1" 2>/dev/null || grep -q ':' "$1"; }

# --- 下载 + SHA256 ---
download_verify() { # download_verify <url> <sha256|-> <out>
  local url="$1" sha="$2" out="$3"
  if [[ "$DRY_RUN" = "1" ]]; then info "[干跑] 下载 $url -> $out"; return 0; fi
  curl -fL --retry 3 --connect-timeout 15 "$url" -o "$out" || { error "下载失败：$url"; return 1; }
  if [[ -n "$sha" && "$sha" != "-" ]]; then
    echo "$sha  $out" | sha256sum -c - >/dev/null 2>&1 || { error "SHA256 校验失败，已删除下载文件。"; rm -f "$out"; return 1; }
  else warn "上游未提供 SHA256，本次只做了下载，未做校验。"; fi
}

# --- 端口：监听 / 防火墙 / 安全组 ---
port_listening() { # port_listening <端口> <tcp|udp>
  local port="$1" proto="${2:-tcp}"
  command -v ss >/dev/null 2>&1 || return 2
  if [[ "$proto" = "udp" ]]; then ss -uln 2>/dev/null | grep -qE ":${port}[[:space:]]"; else ss -tln 2>/dev/null | grep -qE ":${port}[[:space:]]"; fi
}
port_status_line() { # port_status_line <端口> <tcp|udp> -> 监听正常/未监听/未知
  if port_listening "$1" "$2"; then echo "监听正常"; elif [[ $? -eq 2 ]]; then echo "未知（无 ss）"; else echo "未监听"; fi
}
firewall_check() { # firewall_check <端口>：只查不改
  local port="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q active; then
    ufw status 2>/dev/null | grep -qE "${port}/(tcp|udp)" && echo "ufw 已放行" || echo "ufw 未放行（需手动放行）"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -q running; then
    firewall-cmd --list-ports 2>/dev/null | grep -q "${port}/" && echo "firewalld 已放行" || echo "firewalld 未放行（需手动放行）"
  else echo "未检测到启用的 ufw/firewalld，请自行检查 iptables / 云厂商安全组"; fi
}
security_group_hint() {
  echo "云厂商安全组本机查不到：请到云控制台放行对应端口；"
  echo "外部检测：用另一台机器 curl / nc 试端口，或用在线端口检测工具测 ${1:-域名}:端口。"
}

# --- 域名 ---
local_ip() { hostname -I 2>/dev/null | awk '{print $1}'; }
local_ips() { hostname -I 2>/dev/null | tr -s ' ' '\n' | grep -v '^$' | sort -u; }
ip_in_list() { # ip_in_list <IP> <换行分隔的 IP 列表> -> 0=在列表里（逐行精确匹配，IPv4/IPv6 通用）
  [[ -n "$1" ]] && printf '%s\n' "$2" | grep -qxF "$1"
}
valid_ipv4() { # valid_ipv4 <字符串> -> 0=合法 IPv4
  local o1 o2 o3 o4
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  o1=$((10#${BASH_REMATCH[1]})); o2=$((10#${BASH_REMATCH[2]})); o3=$((10#${BASH_REMATCH[3]})); o4=$((10#${BASH_REMATCH[4]}))
  (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 ))
}
extract_public_ipv4() { # 标准输入 -> 第一个公网 IPv4（跳过内网/环回/链路本地），取不到返回 1
  local cand o1 o2 _
  while read -r cand; do
    valid_ipv4 "$cand" || continue
    IFS=. read -r o1 o2 _ <<<"$cand"
    case "$o1" in 10|127) continue;; esac
    [[ "$o1" = "192" && "$o2" = "168" ]] && continue
    [[ "$o1" = "169" && "$o2" = "254" ]] && continue
    if [[ "$o1" = "172" ]] && (( 10#$o2 >= 16 && 10#$o2 <= 31 )); then continue; fi
    echo "$cand"; return 0
  done < <(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' 2>/dev/null || true)
  return 1
}
public_ip() { # 本机公网出口 IPv4：先查 state 缓存，再云元数据（Oracle vnics/instance、通用 meta-data），最后公网回显；全部失败返回 1 且不缓存
  local ip out
  ip="$(get_state public_ip)"
  if valid_ipv4 "$ip"; then echo "$ip"; return 0; fi
  out="$(curl -fsSL --max-time 3 -H 'Authorization: Bearer Oracle' http://169.254.169.254/opc/v2/vnics/ 2>/dev/null || true)"
  ip="$(printf '%s' "$out" | extract_public_ipv4 || true)"
  if [[ -z "$ip" ]]; then
    out="$(curl -fsSL --max-time 3 -H 'Authorization: Bearer Oracle' http://169.254.169.254/opc/v2/instance/ 2>/dev/null || true)"
    ip="$(printf '%s' "$out" | extract_public_ipv4 || true)"
  fi
  if [[ -z "$ip" ]]; then
    out="$(curl -fsSL --max-time 3 http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || true)"
    ip="$(printf '%s' "$out" | extract_public_ipv4 || true)"
  fi
  if [[ -z "$ip" ]]; then
    out="$(curl -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || true)"
    ip="$(printf '%s' "$out" | extract_public_ipv4 || true)"
  fi
  if [[ -z "$ip" ]]; then
    out="$(curl -fsSL --max-time 3 https://ifconfig.me/ip 2>/dev/null || true)"
    ip="$(printf '%s' "$out" | extract_public_ipv4 || true)"
  fi
  valid_ipv4 "$ip" || return 1
  set_state public_ip "$ip"
  echo "$ip"
}
domain_resolves_to_local() { # domain_resolves_to_local <域名>：解析 IP 命中任一网卡地址或公网 IP 即算本机（兼容 Oracle/AWS 等 1:1 NAT 云主机）
  local domain="$1" resolved nics pub r matched=""
  resolved="$(getent ahosts "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)"
  [[ -n "$resolved" ]] || { error "域名 $domain 解析不到任何 IP。"; return 1; }
  nics="$(local_ips || true)"
  pub="$(public_ip || true)"
  [[ -n "$nics" || -n "$pub" ]] || { warn "取不到本机 IP（网卡地址为空、公网 IP 也获取失败），无法校验。"; return 2; }
  while read -r r; do
    [[ -n "$r" ]] || continue
    if ip_in_list "$r" "$nics"; then matched="$r（网卡）"; break; fi
    if [[ -n "$pub" && "$r" = "$pub" ]]; then matched="$r（公网）"; break; fi
  done <<<"$resolved"
  if [[ -z "$matched" ]]; then
    error "域名解析到的 IP（$(echo $resolved)）既不在本机网卡 IP（$(echo $nics)）里，也未匹配到公网 IP（${pub:-未获取到，云元数据与公网回显均失败}），请先把域名解析到本机。"
    return 1
  fi
  info "域名 $domain 已解析到本机 $matched。"
}
valid_domain() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$1" = *.* ]]; }
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

# --- 密码：留空默认 16 个 0，弱密码提醒一次不硬拦 ---
# 纪律：本函数靠 stdout 返回密码、调用方一律 $(...) 捕获，所以提示/警告/确认全走 stderr，
# stdout 只许出现密码本身（warn 默认打 stdout，曾把“[注意] 已使用默认密码…”整行当成密码写进链接，sj2 实测踩过）。
password_prompt() { # password_prompt <协议名> -> 只把密码打到 stdout
  local name="$1" pw
  read -rp "设置 ${name} 密码（留空默认 16 个 0，建议 16 位）： " pw
  if [[ -z "$pw" ]]; then pw="0000000000000000"; warn "已使用默认密码 16 个 0，请尽快改成强密码。" >&2; echo "$pw"; return 0; fi
  if [[ ${#pw} -lt 12 ]]; then
    warn "密码不足 12 位，强度弱。" >&2
    confirm "确认继续用这个弱密码吗？" >&2 || { password_prompt "$name"; return 0; }
  fi
  echo "$pw"
}

# --- 二维码：只在用户主动进客户端配置时显示，不打日志 ---
show_qr() { # show_qr <uri> <png路径>
  local uri="$1" png="$2"
  mkdir -p "$(dirname "$png")"; chmod 700 "$(dirname "$png")" 2>/dev/null || true
  printf '%s\n' "$uri" > "${png%.png}.txt"; chmod 600 "${png%.png}.txt"
  if command -v qrencode >/dev/null 2>&1; then
    qrencode -o "$png" -s 8 -m 2 "$uri" 2>/dev/null && chmod 600 "$png" && echo "二维码已存：$png（0600）" && qrencode -t ANSIUTF8 "$uri"
  else echo "未装 qrencode，二维码未生成；分享链接：$uri"; echo "装 qrencode 后重新进客户端配置即可生成。"; fi
}
node_name() { # node_name <协议前缀> <域名>，如 Trojan-example.com
  echo "$1-$2"
}

# --- 版本更新检查：进主菜单前查一次 GitHub 的 VERSION，有新版在菜单顶部提示（选 11 更新）---
VPS_TOOLS_VERSION_URL="${VPS_TOOLS_VERSION_URL:-https://raw.githubusercontent.com/Tao314/vps-tools/main/VERSION}"
UPDATE_NOTICE="" # 有新版时存整行提示，菜单每次重绘直接读它，不重复联网

version_update_available() { # version_update_available <本地VERSION内容> <远端VERSION内容> -> 0=有更新（版本行或日期行任一不同）；远端为空/无版本行算无更新
  local lv ld rv rd
  lv="$(printf '%s\n' "$1" | sed -n '1p')"; ld="$(printf '%s\n' "$1" | sed -n '2p')"
  rv="$(printf '%s\n' "$2" | sed -n '1p')"; rd="$(printf '%s\n' "$2" | sed -n '2p')"
  [[ -n "$rv" ]] || return 1
  [[ "$lv" != "$rv" || "$ld" != "$rd" ]]
}

check_latest_version() { # 只查一次，结果存 UPDATE_NOTICE；网络失败/超时静默，干跑不联网
  UPDATE_NOTICE=""
  [[ "$DRY_RUN" = "1" ]] && return 0
  command -v curl >/dev/null 2>&1 || return 0
  local remote_content rv rd
  remote_content="$(curl -fsSL --max-time 3 "$VPS_TOOLS_VERSION_URL" 2>/dev/null)" || return 0
  if version_update_available "${VPS_TOOLS_VERSION}
${VPS_TOOLS_RELEASE_DATE}" "$remote_content"; then
    rv="$(printf '%s\n' "$remote_content" | sed -n '1p')"
    rd="$(printf '%s\n' "$remote_content" | sed -n '2p')"
    UPDATE_NOTICE="发现新版 v${rv}（${rd}），选 11 更新"
  fi
  return 0
}
