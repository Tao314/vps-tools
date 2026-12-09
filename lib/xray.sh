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
# trojan-x：Xray 核心内置 Trojan 入站，与 VLESS+REALITY 共用同一个 Xray 进程/同一份配置，
# 不是 lib/trojan.sh 那个独立 Trojan-GFW 二进制；老 Trojan 客户端连它无感，服务端流量归 Xray 管（tag 预留给将来路由生成）。
TROJANX_DEFAULT_PORT="10443"
TROJANX_TAG="trojan-x-in"
XRAY_VPNGATE_TAG="vpngate-out" # VPNGate 网关接线（xray_vpngate_apply）的 socks 出站 tag；routing 兜底规则的 outboundTag 也是它
XRAY_DIRECT_TAG="direct" # 安装模板里 freedom 直连出站的 tag；接线开态的本机公网 IP 豁免规则指向它
XRAY_VLESS_TAG="vless-in" # 接线时给 VLESS 入站补的 tag（安装模板里它没 tag，兜底规则靠 inboundTag 匹配必须有）；撤线时摘掉

# --- Xray 配置 JSON 序列化口径（全仓唯一出口，用户 2026-12-09 定案：round trip 必须逐字节）---
# 所有写 Xray 配置的路径（安装模板、xray_heal_config、trojanx_apply、xray_vpngate_transform）
# 产出的最终字节都必须经 xray_json_dump 落盘，口径固定为：python3 json.dump（缩进两格、
# ensure_ascii=False）+ 文件末尾一个换行；键序 = dict 插入序（json.load 保留文档原序、
# 模板按固定顺序构建 dict），不排序、不丢字段，数值表示（端口等整数）经解析/写回原样往返。
# 各变换的 python 只产中间结果、最终格式一律由本函数收口——否则模板格式与 apply 重写格式
# 永远对不齐，开关一个来回字节就变（cc2 真机实证：老模板手写紧凑、apply 重排成缩进）。
# 存量影响：老安装模板是手写紧凑格式，存量配置在首次发生实际重写（heal 真改动 / trojan-x
# 开关 / VPNGate 接线开关任一）时一次性收敛为本口径，此后字节稳定；从未触发重写的存量
# 配置不会被碰（各 apply 的 no-op 红线不变）。
xray_json_dump() { # xray_json_dump <源文件> <目标文件>：解析源 JSON、按统一口径写目标（先全量解析再写，源=目标也安全）
  local src="$1" dst="$2"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$src" "$dst" <<'PYEOF'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
with open(sys.argv[2], "w") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
PYEOF
}

xray_installed() { [[ -x "$XRAY_BIN" && -f "$XRAY_CONFIG" ]]; }
xray_running() { systemctl is-active --quiet xray.service 2>/dev/null; }

xray_arch_label() { # Xray 官方资产的架构名和全局 ARCH_LABEL 不是一套：x86_64 -> 64，arm64 -> arm64-v8a；其他架构官方无包，返回 1
  case "${ARCH:-$(uname -m)}" in
    x86_64) echo "64" ;;
    aarch64|arm64) echo "arm64-v8a" ;;
    *) return 1 ;;
  esac
}

xray_zip_name() { # 本机架构对应的 Xray 官方 zip 名；不支持的架构返回 1，绝不拼错名去下载
  local a; a="$(xray_arch_label)" || return 1; echo "Xray-linux-${a}.zip"
}

xray_gen_short_id() { # 16 位十六进制随机 shortId（REALITY 的 shortId 上限就是 8 字节）
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex 8; else od -An -tx1 -N8 /dev/urandom | tr -d ' \n'; fi
}

xray_pubkey_from_private() { # <私钥> -> 公钥（用 xray 本体推导；二进制不在或推导失败就输出空，绝不瞎填）
  local priv="$1"
  [[ -n "$priv" && -x "$XRAY_BIN" ]] || return 0
  "$XRAY_BIN" x25519 -i "$priv" 2>/dev/null | awk '/^(Password|Public key):/{v=$NF} END{if (v) print v}' || true
}

# --- 老装自愈：serverNames 收敛为只留 SNI（dest 借的真站证书 SAN 里没有用户域名，混填无效）；
# --- shortIds 去空值；旧模式（只有空值和/或写死的 0123456789abcdef、没有自定义值）整组换成随机值，
# --- 有自定义值则只保留自定义值。幂等：没改动不备份不重启；真改动才备份 -> 校验 -> 写回 -> 运行中才重启 ---
xray_heal_config() {
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 检查 $XRAY_CONFIG：serverNames 收敛为只留 SNI、shortIds 去空值（旧模式整组换随机值），有改动才备份并重启"
    return 0
  fi
  [[ -f "$XRAY_CONFIG" ]] || return 0
  local sni tmp py out changed sid bak
  sni="$(get_state xray_sni)"; [[ -n "$sni" ]] || sni="$XRAY_DEFAULT_SNI"
  tmp="$(mktemp)"; py="$(mktemp)"
  cat > "$py" <<'PYEOF'
import json, sys
src, dst, sni, cand = sys.argv[1:5]
try:
    cfg = json.load(open(src))
except Exception:
    sys.exit(1)
changed = False
final = ""
for ib in cfg.get("inbounds", []):
    rs = (ib.get("streamSettings") or {}).get("realitySettings")
    if not rs:
        continue
    if rs.get("serverNames") != [sni]:
        rs["serverNames"] = [sni]; changed = True
    raw = rs.get("shortIds") or []
    custom = [x for x in raw if x and x != "0123456789abcdef"]
    ids = custom if custom else [cand]
    if ids != raw:
        rs["shortIds"] = ids; changed = True
    if not final:
        final = ids[0]
with open(dst, "w") as f:
    json.dump(cfg, f, ensure_ascii=False) # 只产中间结果，最终格式由调用方经 xray_json_dump 收口
print(("1" if changed else "0") + " " + final)
PYEOF
  out="$(python3 "$py" "$XRAY_CONFIG" "$tmp" "$sni" "$(xray_gen_short_id)" 2>/dev/null || true)"
  rm -f "$py"
  if [[ -z "$out" ]]; then rm -f "$tmp"; return 0; fi
  changed="${out%% *}"; sid="${out#* }"
  if [[ -n "$sid" && -z "$(get_state xray_short_id)" ]]; then
    set_state xray_short_id "$sid"; info "状态里的 Xray shortId 是空的，已从配置回读并保存。"
  fi
  if [[ "$changed" != "1" ]]; then rm -f "$tmp"; return 0; fi
  xray_json_dump "$tmp" "$tmp" || { error "修正后的 Xray 配置序列化失败，原配置没动。"; rm -f "$tmp"; return 0; }
  bak="$(backup_file "$XRAY_CONFIG" "xray-heal")"; [[ -n "$bak" ]] && info "修正 Xray 配置前已备份原配置：$bak"
  if validate_json "$tmp"; then
    atomic_write "$XRAY_CONFIG" "$tmp"
    info "已修正 Xray 配置：serverNames 只留 $sni，shortIds 已去空值（旧模式已整组换成随机值）。"
    if xray_running; then systemctl restart xray.service || true; info "Xray 已重启，修正生效；旧链接失效，用菜单 7) 重新生成客户端配置导入。"; fi
  else
    error "修正后的 Xray 配置校验没过，原配置没动。"
  fi
  rm -f "$tmp"
}

# --- 老装自愈（状态侧）：state 里 port/uuid/SNI/公钥缺哪项就从现有 config 回读哪项，只填空缺、已有值不覆盖；
# --- 公钥不存明文回读，而是拿 config 里的私钥用 xray 本体推导，推导失败就留空（后面生成链接时会拒绝并报缺公钥）---
xray_heal_state() {
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 检查 $XRAY_CONFIG：state 缺端口/UUID/SNI 时从配置回读，公钥由私钥推导，只填空缺项"
    return 0
  fi
  [[ -f "$XRAY_CONFIG" ]] || return 0
  local out k v port="" uuid="" csni="" priv="" pub=""
  out="$(python3 - "$XRAY_CONFIG" <<'PYEOF' 2>/dev/null || true
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
vals = {"port": "", "uuid": "", "sni": "", "priv": ""}
for ib in cfg.get("inbounds", []):
    rs = (ib.get("streamSettings") or {}).get("realitySettings")
    if not rs:
        continue
    vals["port"] = str(ib.get("port") or "")
    clients = (ib.get("settings") or {}).get("clients") or []
    if clients:
        vals["uuid"] = str(clients[0].get("id") or "")
    names = rs.get("serverNames") or []
    if names:
        vals["sni"] = str(names[0] or "")
    vals["priv"] = str(rs.get("privateKey") or "")
    break
for k in ("port", "uuid", "sni", "priv"):
    print(k + "=" + vals[k])
PYEOF
)"
  [[ -n "$out" ]] || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      port) port="$v";; uuid) uuid="$v";; sni) csni="$v";; priv) priv="$v";;
    esac
  done <<< "$out"
  if [[ -z "$(get_state xray_port)" && -n "$port" ]]; then set_state xray_port "$port"; info "状态里的 Xray 端口是空的，已从配置回读：$port"; fi
  if [[ -z "$(get_state xray_uuid)" && -n "$uuid" ]]; then set_state xray_uuid "$uuid"; info "状态里的 Xray UUID 是空的，已从配置回读并保存。"; fi
  if [[ -z "$(get_state xray_sni)" && -n "$csni" ]]; then set_state xray_sni "$csni"; info "状态里的 Xray SNI 是空的，已从配置回读：$csni"; fi
  if [[ -z "$(get_state xray_public_key)" ]]; then
    [[ -n "$priv" ]] || priv="$(get_state xray_private_key)"
    if [[ -n "$priv" ]]; then
      pub="$(xray_pubkey_from_private "$priv")"
      if [[ -n "$pub" ]]; then set_state xray_public_key "$pub"; info "状态里的 Xray 公钥是空的，已由配置里的私钥推导并保存。"; fi
    fi
  fi
  return 0
}

xray_install() { # xray_install <域名> <端口> [trojanx开关 0/1] [trojanx密码] [trojanx端口]（后三项缺省 = 关，老调用方不传就是旧行为）
  local domain="$1" port="${2:-$XRAY_DEFAULT_PORT}" uuid sni="$XRAY_DEFAULT_SNI"
  local trojanx_on="${3:-0}" trojanx_password="${4:-}" trojanx_port="${5:-$TROJANX_DEFAULT_PORT}"
  local trojanx_fallback="" trojanx_obj="" trojanx_frag=""
  step "安装 Xray v${XRAY_VERSION}（VLESS + Reality + Vision）"
  if port_listening "$port" tcp; then error "端口 $port 已被占用，不自动改、不杀进程。"; return 1; fi
  if [[ "$trojanx_on" = "1" ]]; then
    # trojan-x 与 REALITY 入站同进程共存：端口不能撞、不能被占、密码不能为空、真 TLS 证书必须就绪（向导已走 ACME 流程，这里兜底）
    valid_port "$trojanx_port" || { error "trojan-x 端口无效：$trojanx_port"; return 1; }
    [[ "$trojanx_port" != "$port" ]] || { error "trojan-x 端口不能和 Xray 端口相同（$port）。"; return 1; }
    if port_listening "$trojanx_port" tcp; then error "trojan-x 端口 $trojanx_port 已被占用，不自动改、不杀进程。"; return 1; fi
    [[ -n "$trojanx_password" ]] || { error "trojan-x 密码为空，已中止（向导会先问密码）。"; return 1; }
    if [[ "$DRY_RUN" != "1" && ( ! -f "${VPS_TOOLS_CERTS}/${domain}.crt" || ! -f "${VPS_TOOLS_CERTS}/${domain}.key" ) ]]; then
      error "trojan-x 需要域名证书 ${VPS_TOOLS_CERTS}/${domain}.crt/.key，未找到（Reality 本身不用证书，trojan-x 用真 TLS），请先在域名与 SSL 菜单里处理证书。"
      return 1
    fi
    trojanx_fallback="$(trojanx_fallback_pick)"
  fi
  uuid="$(cat /proc/sys/kernel/random/uuid)"
  local zip; zip="$(xray_zip_name)" || { error "不支持该架构（${ARCH:-$(uname -m)}），Xray 官方没有对应的预编译包，已中止安装。"; return 1; }
  local url="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${zip}"
  local workdir; workdir="$(mktemp -d /tmp/xray-install.XXXXXX)"
  download_verify "$url" "-" "$workdir/$zip" || { rm -rf "$workdir"; return 1; }
  local priv pub sid
  sid="$(xray_gen_short_id)"
  if [[ "$DRY_RUN" != "1" ]]; then
    command -v unzip >/dev/null 2>&1 || apt-get install -y unzip
    unzip -o -q "$workdir/$zip" -d "$workdir" && install -m 755 "$workdir/xray" "$XRAY_BIN"
    read -r priv pub <<< "$("$XRAY_BIN" x25519 2>/dev/null | awk '/Private/{p=$NF} /Password/{print p" "$NF}' || echo "dryrun-priv dryrun-pub")"
    mkdir -p "$(dirname "$XRAY_CONFIG")"
  else priv="dryrun-priv"; pub="dryrun-pub"; fi
  if [[ "$trojanx_on" = "1" ]]; then
    # 入站片段用 python 生成：密码里的引号/反斜杠等特殊字符靠 json 转义，不能手拼（拼错就是坏 JSON 或密码变形）
    trojanx_obj="$(trojanx_inbound_json "$trojanx_port" "$trojanx_password" "$domain" "$trojanx_fallback")" \
      || { error "生成 trojan-x 入站失败（需要 python3 做 JSON 转义）。"; rm -rf "$workdir"; return 1; }
    trojanx_frag=", $trojanx_obj"
  fi
  # 模板不再手写 heredoc 拼 JSON 格式（手写紧凑格式与 apply 的 python 重写格式对不齐，
  # round trip 不可能逐字节，cc2 实证）：python 构建配置对象 -> xray_json_dump 统一序列化。
  # python3 不可用时回退老 heredoc——那种环境里 heal/trojanx/vpngate 等重写路径同样跑不了，
  # 配置只由安装写，格式统一无从谈起，保住「能装」优先。
  if command -v python3 >/dev/null 2>&1; then
    local rawcfg; rawcfg="$(mktemp)"
    if ! python3 - "$port" "$uuid" "$sni" "$priv" "$sid" "$trojanx_obj" > "$rawcfg" <<'PYEOF'
import json, sys
port, uuid, sni, priv, sid, txraw = sys.argv[1:7]
cfg = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "port": int(port), "protocol": "vless",
        "settings": {"clients": [{"id": uuid, "flow": "xtls-rprx-vision"}], "decryption": "none"},
        "streamSettings": {
            "network": "tcp", "security": "reality",
            "realitySettings": {
                "show": False, "dest": sni + ":443", "xver": 0,
                "serverNames": [sni], "privateKey": priv, "shortIds": [sid]
            }
        }
    }],
    "outbounds": [
        {"protocol": "freedom", "tag": "direct"},
        {"protocol": "blackhole", "tag": "blocked"}
    ]
}
if txraw:
    cfg["inbounds"].append(json.loads(txraw))
json.dump(cfg, sys.stdout, ensure_ascii=False)
PYEOF
    then error "生成 Xray 配置失败，未写入。"; rm -f "$rawcfg"; rm -rf "$workdir"; return 1; fi
    xray_json_dump "$rawcfg" /tmp/xray-config.json || { error "生成 Xray 配置失败，未写入。"; rm -f "$rawcfg"; rm -rf "$workdir"; return 1; }
    rm -f "$rawcfg"
  else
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
        "serverNames": ["$sni"],
        "privateKey": "$priv", "shortIds": ["$sid"]
      }
    }
  }${trojanx_frag}],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ]
}
EOF
  fi
  validate_json /tmp/xray-config.json || { error "配置校验失败，未写入。"; rm -rf "$workdir"; return 1; }
  trojanx_config_structure_ok /tmp/xray-config.json "$trojanx_on" || { error "trojan-x 结构自检没过（trojan 入站层级/密码/证书路径不对），未写入。"; rm -rf "$workdir"; return 1; }
  if [[ "$DRY_RUN" != "1" ]]; then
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
  else
    info "[干跑] 配置模板已渲染到 /tmp/xray-config.json，未写入 $XRAY_CONFIG、未建服务"
  fi
  set_state xray_installed 1; set_state xray_port "$port"; set_state xray_uuid "$uuid"
  set_state xray_private_key "$priv"; set_state xray_public_key "$pub"; set_state xray_sni "$sni"; set_state xray_domain "$domain"; set_state xray_short_id "$sid"
  set_state trojanx_enabled "$trojanx_on"
  if [[ "$trojanx_on" = "1" ]]; then
    set_state trojanx_port "$trojanx_port"; set_state trojanx_password "$trojanx_password"; set_state trojanx_domain "$domain"; set_state trojanx_fallback "$trojanx_fallback"
  fi
  xray_client_config "$domain" "$port"
  if [[ "$trojanx_on" = "1" ]]; then trojanx_client_config "$domain" "$trojanx_password" "$trojanx_port"; fi
  rm -rf "$workdir"; info "Xray 安装完成：$domain:$port（Reality，SNI $sni）"
}

xray_client_config() { # xray_client_config <域名> <端口>
  local domain="$1" port="${2:-}" name uri png sid uuid pub sni missing=""
  # 先自愈：状态里没有 shortId 就先跑配置自愈（老装从现有 config 回读，旧模式会整组换随机值），
  # 再回读状态补齐 port/uuid/SNI/公钥，最后统一校验四项关键值
  if [[ -z "$(get_state xray_short_id)" ]]; then xray_heal_config; fi
  xray_heal_state
  uuid="$(get_state xray_uuid)"; pub="$(get_state xray_public_key)"; sid="$(get_state xray_short_id)"; sni="$(get_state xray_sni)"
  [[ -n "$port" ]] || port="$(get_state xray_port)"
  # UUID/公钥/端口/shortId 缺任何一项都拒绝生成：空值拼出来是 vless://@域名:?pbk=&… 的废链接，二维码扫了也连不上
  [[ -n "$uuid" ]] || missing="${missing}UUID "
  [[ -n "$pub" ]] || missing="${missing}公钥 "
  [[ -n "$port" ]] || missing="${missing}端口 "
  [[ -n "$sid" ]] || missing="${missing}shortId "
  if [[ -n "$missing" ]]; then
    error "客户端配置缺关键项：${missing}——已拒绝生成分享链接和二维码。"
    error "请检查 $XRAY_CONFIG 是否完整，或重新安装 Xray 补齐缺失项。"
    return 1
  fi
  name="$(node_name Xray "$domain")"
  uri="vless://${uuid}@${domain}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${pub}&sid=${sid}&type=tcp#${name}"
  png="${VPS_TOOLS_CLIENTS}/xray-${domain}.png"
  printf '%s\n' "$uri" > "${VPS_TOOLS_CLIENTS}/xray-${domain}.txt"; chmod 600 "${VPS_TOOLS_CLIENTS}/xray-${domain}.txt"
  set_state xray_uri "$uri"
  echo "Xray 客户端名称：$name"; echo "分享链接：$uri"; echo "注意：连接地址是 $domain，握手 SNI 是 ${sni}（Reality 借用真站握手，不用自己的证书）。"
  show_qr "$uri" "$png"
}

# ================= trojan-x：Xray 内置 Trojan 入站 =================
# 与独立 Trojan-GFW（lib/trojan.sh）的区别：不装第二个二进制，Trojan 入站直接长在 Xray 配置里，
# 证书复用 ${VPS_TOOLS_CERTS}/<域名>.crt/.key（与 Trojan/Hy2 同一套 ACME 流程），入站 tag 固定 trojan-x-in 给将来路由生成预留。
# sniffing 不加：与现有 VLESS 入站口径一致（模板里就没有 sniffing 段）；VPNGate 全量接线靠入站兜底
# 路由规则把整入站流量递给 SOCKS、域名在 SOCKS 远端解析，同样不需要 sniffing。

trojanx_fallback_pick() { # -> 本机 80 有 web 服务在听就输出 127.0.0.1:80，否则空（探测流量回落到本机真站，和老 Trojan 的 remote_addr 口径一致）
  if port_listening 80 tcp; then echo "127.0.0.1:80"; fi
}

trojanx_inbound_json() { # trojanx_inbound_json <端口> <密码> <域名> [回落] -> trojan 入站 JSON 对象（单行）；密码等特殊字符靠 python json 转义，手拼会坏；python3 不可用返回 1
  local port="$1" password="$2" domain="$3" fallback="${4:-}"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$port" "$password" "$domain" "$fallback" "$VPS_TOOLS_CERTS" "$TROJANX_TAG" <<'PYEOF'
import json, sys
port, password, domain, fallback, certdir, tag = sys.argv[1:7]
ib = {
    "tag": tag,
    "port": int(port),
    "protocol": "trojan",
    "settings": {"clients": [{"password": password}]},
    "streamSettings": {
        "network": "tcp",
        "security": "tls",
        "tlsSettings": {
            "certificates": [{"certificateFile": certdir + "/" + domain + ".crt", "keyFile": certdir + "/" + domain + ".key"}],
            "alpn": ["http/1.1"],
        },
    },
}
if fallback:
    ib["settings"]["fallbacks"] = [{"dest": fallback, "xver": 0}]
print(json.dumps(ib, ensure_ascii=False))
PYEOF
}

trojanx_config_structure_ok() { # trojanx_config_structure_ok <文件> [期望开启 0/1]：JSON 结构自检——validate_json 只验语法，验不出 trojan 入站缺密码/证书路径写空这类层级问题（照样是合法 JSON、服务照样能启动，但实际连不上），写配置后多这一道闸。期望开启时：tag 唯一、protocol 是 trojan、clients 密码非空、证书路径非空；期望关闭时：不许有该 tag。python3 不可用时跳过（返回 0），不拦正常安装。
  local f="$1" want="${2:-1}"
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$f" "$want" "$TROJANX_TAG" <<'PYEOF'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
tx = [i for i in (cfg.get("inbounds") or []) if i.get("tag") == sys.argv[3]]
if sys.argv[2] == "1":
    if len(tx) != 1:
        sys.exit(1)
    ib = tx[0]
    if ib.get("protocol") != "trojan":
        sys.exit(1)
    clients = (ib.get("settings") or {}).get("clients") or []
    if not clients or not clients[0].get("password"):
        sys.exit(1)
    certs = ((ib.get("streamSettings") or {}).get("tlsSettings") or {}).get("certificates") or []
    if not certs or not certs[0].get("certificateFile") or not certs[0].get("keyFile"):
        sys.exit(1)
else:
    if tx:
        sys.exit(1)
sys.exit(0)
PYEOF
}

# --- 状态自愈（trojan-x 侧）：存量 Xray 安装的 state 里没有 trojanx 键，进管理菜单时从 config 的 trojan-x-in 入站回读，只填空缺、已有值不覆盖 ---
trojanx_heal_state() {
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 检查 $XRAY_CONFIG：state 缺 trojanx 项时从配置里的 trojan-x-in 入站回读（开关/端口/密码/域名/回落），只填空缺"
    return 0
  fi
  [[ -f "$XRAY_CONFIG" ]] || return 0
  local out k v enabled="" port="" pw="" domain="" fb=""
  out="$(python3 - "$XRAY_CONFIG" "$TROJANX_TAG" <<'PYEOF' 2>/dev/null || true
import json, os, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
vals = {"enabled": "", "port": "", "password": "", "domain": "", "fallback": ""}
for ib in cfg.get("inbounds", []):
    if ib.get("tag") != sys.argv[2]:
        continue
    vals["enabled"] = "1"
    vals["port"] = str(ib.get("port") or "")
    clients = (ib.get("settings") or {}).get("clients") or []
    if clients:
        vals["password"] = str(clients[0].get("password") or "")
    fbs = (ib.get("settings") or {}).get("fallbacks") or []
    if fbs:
        vals["fallback"] = str(fbs[0].get("dest") or "")
    certs = ((ib.get("streamSettings") or {}).get("tlsSettings") or {}).get("certificates") or []
    if certs:
        base = os.path.basename(str(certs[0].get("certificateFile") or ""))
        if base.endswith(".crt"):
            vals["domain"] = base[:-4]
    break
for k in ("enabled", "port", "password", "domain", "fallback"):
    print(k + "=" + vals[k])
PYEOF
)"
  [[ -n "$out" ]] || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      enabled) enabled="$v";; port) port="$v";; password) pw="$v";; domain) domain="$v";; fallback) fb="$v";;
    esac
  done <<< "$out"
  if [[ -z "$(get_state trojanx_enabled)" ]]; then
    if [[ "$enabled" = "1" ]]; then
      set_state trojanx_enabled 1; info "状态里没记录 trojan-x，已从配置回读为开启。"
    else
      set_state trojanx_enabled 0
    fi
  fi
  if [[ "$(get_state trojanx_enabled)" = "1" ]]; then
    if [[ -z "$(get_state trojanx_port)" && -n "$port" ]]; then set_state trojanx_port "$port"; info "状态里的 trojan-x 端口是空的，已从配置回读：$port"; fi
    if [[ -z "$(get_state trojanx_password)" && -n "$pw" ]]; then set_state trojanx_password "$pw"; info "状态里的 trojan-x 密码是空的，已从配置回读并保存。"; fi
    if [[ -z "$(get_state trojanx_domain)" && -n "$domain" ]]; then set_state trojanx_domain "$domain"; info "状态里的 trojan-x 域名是空的，已从证书路径回读：$domain"; fi
    if [[ -z "$(get_state trojanx_fallback)" && -n "$fb" ]]; then set_state trojanx_fallback "$fb"; info "状态里的 trojan-x 回落是空的，已从配置回读：$fb"; fi
  fi
  return 0
}

trojanx_apply() { # trojanx_apply <on|off>：按 state 重建/移除 config 里的 trojan-x-in 入站（REALITY 入站及其他内容原样保留）-> 备份 -> 校验 -> 结构自检 -> 原子写 -> 在跑才重启
  local mode="$1" tmp bak objf want=0
  [[ "$mode" = "on" ]] && want=1
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] 备份 $XRAY_CONFIG，按状态 trojanx_enabled=$want 重建/移除 trojan-x-in 入站，校验后在跑才重启 xray"
    return 0
  fi
  [[ -f "$XRAY_CONFIG" ]] || { error "没找到 $XRAY_CONFIG，Xray 可能还没安装。"; return 1; }
  command -v python3 >/dev/null 2>&1 || { error "改 Xray 配置需要 python3，未找到，已中止（配置没动）。"; return 1; }
  xray_heal_config; xray_heal_state; trojanx_heal_state
  objf="$(mktemp)"
  if [[ "$mode" = "on" ]]; then
    local port pw domain
    port="$(get_state trojanx_port)"; pw="$(get_state trojanx_password)"; domain="$(get_state trojanx_domain)"
    [[ -n "$domain" ]] || domain="$(get_state domain)"
    valid_port "$port" || { error "trojan-x 端口无效（状态值：${port:-空}），已中止。"; rm -f "$objf"; return 1; }
    [[ -n "$pw" ]] || { error "trojan-x 密码为空，已中止。"; rm -f "$objf"; return 1; }
    [[ -n "$domain" ]] || { error "trojan-x 域名为空，已中止。"; rm -f "$objf"; return 1; }
    trojanx_inbound_json "$port" "$pw" "$domain" "$(get_state trojanx_fallback)" > "$objf" \
      || { error "生成 trojan-x 入站失败，已中止（配置没动）。"; rm -f "$objf"; return 1; }
  fi
  bak="$(backup_file "$XRAY_CONFIG" "xray-trojanx")"; [[ -n "$bak" ]] && info "改 trojan-x 入站前已备份原配置：$bak"
  tmp="$(mktemp)"
  if ! python3 - "$XRAY_CONFIG" "$objf" "$tmp" "$TROJANX_TAG" <<'PYEOF'
import json, sys
cfg = json.load(open(sys.argv[1]))
raw = open(sys.argv[2]).read().strip()
ibs = [i for i in (cfg.get("inbounds") or []) if i.get("tag") != sys.argv[4]]
if raw:
    ibs.append(json.loads(raw))
cfg["inbounds"] = ibs
with open(sys.argv[3], "w") as f:
    json.dump(cfg, f, ensure_ascii=False) # 只产中间结果，最终格式由 xray_json_dump 收口
PYEOF
  then
    error "重建 Xray 配置失败，原配置没动。"; rm -f "$tmp" "$objf"; return 1
  fi
  rm -f "$objf"
  xray_json_dump "$tmp" "$tmp" || { error "重建后的 Xray 配置序列化失败，原配置没动。"; rm -f "$tmp"; return 1; }
  validate_json "$tmp" || { error "改完的 Xray 配置校验没过，原配置没动。"; rm -f "$tmp"; return 1; }
  trojanx_config_structure_ok "$tmp" "$want" || { error "改完的配置结构自检没过（trojan 入站层级/密码/证书路径不对），原配置没动。"; rm -f "$tmp"; return 1; }
  atomic_write "$XRAY_CONFIG" "$tmp"; rm -f "$tmp"
  if xray_running; then
    if systemctl restart xray.service 2>/dev/null; then info "Xray 已重启，trojan-x 改动生效。"
    else error "Xray 重启失败：配置已写入但可能没生效，请查 systemctl status xray.service。"; return 1; fi
  fi
}

trojanx_client_config() { # trojanx_client_config <域名> <密码> <端口>（参数可空，空了从 state 回读）
  local domain="${1:-}" password="${2:-}" port="${3:-}" name uri png missing=""
  trojanx_heal_state
  if [[ "$(get_state trojanx_enabled)" != "1" ]]; then
    error "trojan-x 未开启，已拒绝生成客户端配置（先在 trojan-x 管理里开启）。"
    return 1
  fi
  [[ -n "$domain" ]] || domain="$(get_state trojanx_domain)"
  [[ -n "$domain" ]] || domain="$(get_state domain)"
  [[ -n "$password" ]] || password="$(get_state trojanx_password)"
  [[ -n "$port" ]] || port="$(get_state trojanx_port)"
  [[ -n "$domain" ]] || missing="${missing}域名 "
  [[ -n "$password" ]] || missing="${missing}密码 "
  [[ -n "$port" ]] || missing="${missing}端口 "
  if [[ -n "$missing" ]]; then
    error "trojan-x 客户端配置缺关键项：${missing}——已拒绝生成分享链接和二维码。"
    return 1
  fi
  name="$(node_name Trojan "$domain")"
  uri="trojan://${password}@${domain}:${port}?sni=${domain}#${name}"
  png="${VPS_TOOLS_CLIENTS}/trojanx-${domain}.png"
  printf '%s\n' "$uri" > "${VPS_TOOLS_CLIENTS}/trojanx-${domain}.txt"; chmod 600 "${VPS_TOOLS_CLIENTS}/trojanx-${domain}.txt"
  set_state trojanx_uri "$uri"
  echo "trojan-x 客户端名称：$name"; echo "分享链接：$uri"; echo "注意：这是 Xray 内置 Trojan 入站（trojan-x），和独立 Trojan-GFW 是两套，链接别混用。"
  show_qr "$uri" "$png"
}

trojanx_enable() { # 管理菜单项：开启 trojan-x（补齐端口/密码/证书/回落后 apply on，再重出客户端配置）
  step "开启 trojan-x（Xray 内置 Trojan 入站）"
  xray_installed || { error "Xray 还没安装，先装 Xray 再开 trojan-x。"; return 1; }
  trojanx_heal_state
  local domain port pw fb
  domain="$(get_state trojanx_domain)"; [[ -n "$domain" ]] || domain="$(get_state domain)"
  [[ -n "$domain" ]] || { error "域名未设置，先在域名与 SSL 菜单里设域名。"; return 1; }
  port="$(get_state trojanx_port)"
  if [[ -z "$port" ]]; then
    read -rp "trojan-x 端口（默认 $TROJANX_DEFAULT_PORT）： " port
    port="${port:-$TROJANX_DEFAULT_PORT}"
  fi
  valid_port "$port" || { error "端口无效。"; return 1; }
  [[ "$port" != "$(get_state xray_port)" ]] || { error "trojan-x 端口不能和 Xray 端口相同。"; return 1; }
  # 已开启时端口本来就被 Xray 自己占着，不算冲突；未开启时被占就拒绝（不自动改、不杀进程）
  if [[ "$(get_state trojanx_enabled)" != "1" ]] && port_listening "$port" tcp; then
    error "端口 $port 已被占用，不自动改、不杀进程。"; return 1
  fi
  pw="$(get_state trojanx_password)"
  if [[ -z "$pw" ]]; then pw="$(password_prompt trojan-x)"; fi
  # trojan-x 用真 TLS：证书不在就走现成 ACME 流程（和向导同口径），还不行就开不了
  if [[ ! -f "${VPS_TOOLS_CERTS}/${domain}.crt" || ! -f "${VPS_TOOLS_CERTS}/${domain}.key" ]]; then
    install_cert_for_domain "$domain" || { error "证书未就绪，trojan-x 开不了。"; return 1; }
  fi
  fb="$(get_state trojanx_fallback)"
  if [[ -z "$fb" ]]; then fb="$(trojanx_fallback_pick)"; fi
  set_state trojanx_domain "$domain"; set_state trojanx_port "$port"; set_state trojanx_password "$pw"; set_state trojanx_fallback "$fb"; set_state trojanx_enabled 1
  trojanx_apply on || { set_state trojanx_enabled 0; return 1; }
  info "trojan-x 已开启：$domain:$port（回落：${fb:-无}）"
  trojanx_client_config "$domain" "$pw" "$port"
}

trojanx_disable() { # 管理菜单项：关闭 trojan-x（密码/端口保留，下次开启继续用；旧链接文件删掉防误导）
  step "关闭 trojan-x"
  confirm "确认关闭 trojan-x 入站吗？（密码和端口保留，下次开启继续用）" || return 0
  trojanx_apply off || return 1
  set_state trojanx_enabled 0
  local domain; domain="$(get_state trojanx_domain)"
  if [[ -n "$domain" ]]; then rm -f "${VPS_TOOLS_CLIENTS}/trojanx-${domain}.txt" "${VPS_TOOLS_CLIENTS}/trojanx-${domain}.png"; fi
  set_state trojanx_uri ""
  info "trojan-x 已关闭。"
}

trojanx_change_password() { # 管理菜单项：改密码（开启中就 apply 重建入站并重出链接；没开启只存 state，开启时生效）
  local pw; pw="$(password_prompt trojan-x)"
  set_state trojanx_password "$pw"
  if [[ "$(get_state trojanx_enabled)" = "1" ]]; then
    trojanx_apply on || return 1
    trojanx_client_config "$(get_state trojanx_domain)" "$pw" "$(get_state trojanx_port)"
  else
    info "密码已保存，trojan-x 开启时生效。"
  fi
}

trojanx_manage_menu() {
  if xray_installed; then trojanx_heal_state; fi
  while true; do
    clear 2>/dev/null || true
    echo "== 管理 trojan-x（Xray 内置 Trojan 入站） =="
    echo "状态：$([[ "$(get_state trojanx_enabled)" = "1" ]] && echo 已开启 || echo 未开启)  端口：$(get_state trojanx_port)  回落：$(get_state trojanx_fallback)"
    echo "1) 客户端配置（URI/二维码）"
    echo "2) 开启 trojan-x"
    echo "3) 关闭 trojan-x"
    echo "4) 改密码"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) trojanx_client_config "$(get_state trojanx_domain)" "$(get_state trojanx_password)" "$(get_state trojanx_port)"; pause;;
      2) trojanx_enable; pause;;
      3) trojanx_disable; pause;;
      4) trojanx_change_password; pause;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}

# ================= VPNGate 网关接线（第二步）：全量兜底路由 + vpngate-out 出站 =================
# 总开关 route_all 在 lib/vpngate.sh（state 的 vpngate_route_all），本节只做一件事：
# 按 vpngate_apply 传进来的 <on|off> <端口> 把接线写进/撤出 Xray 配置——
# on：加 socks 出站（tag vpngate-out）+ 一条兜底 routing 规则插到现有规则最前面：
#     inboundTag 命中全部入站、network tcp,udp -> outboundTag vpngate-out，客户端全部流量走网关；
#     VLESS 入站模板里没 tag，on 时给它补 tag vless-in、off 时摘掉（trojan-x-in 本来就有 tag）。
#     兜底之前另有一条本机公网 IP 直连豁免（目标 = 本机公网 IP/32 -> direct）：管理面
#     （网页控制台域名解析到本机公网 IP）不走被管理的住宅隧道，网关切换节点时控制台
#     不跟着断（用户 2026-12-09 定案：管理面不走被管理的数据面）。豁免只认这一个
#     目标 IP，不是直连兜底：其余流量 SOCKS 递不过去仍是连接失败，不回落。
# off：把上面这些按 tag 原样撤掉。接线内容全部以 vpngate-out / vless-in 识别，变换先撤旧再重加，重复 apply 幂等；
# 没接过线且 mode=off 时一个字节都不动（回归红线）。服务器本机与其他内部出站不经过入站，不受接线影响。

xray_vpngate_transform() { # xray_vpngate_transform <源> <目标> <on|off> <端口> <本机公网IP>：纯变换（python），失败返回 1；豁免规则靠形状识别（outboundTag=direct + 单个 /32 ip + tcp,udp + inboundTag），IP 变了重 apply 也能撤干净
  local src="$1" dst="$2" mode="$3" port="$4" self_ip="$5"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$src" "$dst" "$mode" "$port" "$XRAY_VPNGATE_TAG" "$XRAY_VLESS_TAG" "$XRAY_DIRECT_TAG" "$self_ip" <<'PYEOF' || return 1
import json, sys
src, dst, mode, port, tag, vtag, dtag, self_ip = sys.argv[1:9]
try:
    cfg = json.load(open(src))
except Exception:
    sys.exit(1)
def is_exempt(r):
    ip = r.get("ip")
    return (r.get("outboundTag") == dtag and isinstance(ip, list) and len(ip) == 1
            and isinstance(ip[0], str) and ip[0].endswith("/32")
            and r.get("network") == "tcp,udp" and "inboundTag" in r)
# 先撤旧接线（幂等：接线内容全部以 tag/形状识别，撤干净再按当前开关重加）
cfg["outbounds"] = [o for o in (cfg.get("outbounds") or []) if o.get("tag") != tag]
routing = cfg.get("routing")
if isinstance(routing, dict):
    rest = [r for r in (routing.get("rules") or [])
            if r.get("outboundTag") != tag and not is_exempt(r)]
    if rest:
        routing["rules"] = rest
    else:
        routing.pop("rules", None)
    if not routing:
        cfg.pop("routing", None)
for ib in (cfg.get("inbounds") or []):
    if ib.get("protocol") == "vless" and ib.get("tag") == vtag:
        ib.pop("tag", None)
if mode == "on":
    tags = []
    for ib in (cfg.get("inbounds") or []):
        if ib.get("protocol") == "vless" and not ib.get("tag"):
            ib["tag"] = vtag
        if ib.get("tag"):
            tags.append(ib["tag"])
    cfg.setdefault("outbounds", []).append({
        "protocol": "socks", "tag": tag,
        "settings": {"servers": [{"address": "127.0.0.1", "port": int(port)}]},
    })
    routing = cfg.setdefault("routing", {})
    exempt = {"type": "field", "inboundTag": tags, "ip": [self_ip + "/32"],
              "network": "tcp,udp", "outboundTag": dtag}
    catch = {"type": "field", "inboundTag": tags, "network": "tcp,udp", "outboundTag": tag}
    routing["rules"] = [exempt, catch] + (routing.get("rules") or [])
with open(dst, "w") as f:
    json.dump(cfg, f, ensure_ascii=False) # 只产中间结果，最终格式由 xray_json_dump 收口
PYEOF
  xray_json_dump "$dst" "$dst"
}

xray_vpngate_structure_ok() { # xray_vpngate_structure_ok <文件> <on|off> <端口> <本机公网IP>：on 时 vpngate-out 出站唯一且端口对、兜底规则唯一且 inboundTag 覆盖全部入站 tag、network 为 tcp,udp、本机公网 IP 豁免规则唯一且排在兜底之前；off 时不许残留接线（含豁免）。python3 不可用时跳过（返回 0）
  local f="$1" mode="$2" port="$3" self_ip="$4"
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$f" "$mode" "$port" "$XRAY_VPNGATE_TAG" "$XRAY_DIRECT_TAG" "$self_ip" <<'PYEOF'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
mode, port, tag, dtag, self_ip = sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]
obs = [o for o in (cfg.get("outbounds") or []) if o.get("tag") == tag]
all_rules = (cfg.get("routing") or {}).get("rules") or []
rules = [r for r in all_rules if r.get("outboundTag") == tag]
def is_exempt(r):
    ip = r.get("ip")
    return (r.get("outboundTag") == dtag and isinstance(ip, list) and len(ip) == 1
            and isinstance(ip[0], str) and ip[0].endswith("/32")
            and r.get("network") == "tcp,udp" and "inboundTag" in r)
exempts = [r for r in all_rules if is_exempt(r)]
if mode == "on":
    if len(obs) != 1 or obs[0].get("protocol") != "socks":
        sys.exit(1)
    servers = (obs[0].get("settings") or {}).get("servers") or []
    if not servers or servers[0].get("address") != "127.0.0.1" or servers[0].get("port") != port:
        sys.exit(1)
    if len(rules) != 1:
        sys.exit(1)
    r = rules[0]
    if r.get("network") != "tcp,udp":
        sys.exit(1)
    want = {ib.get("tag") for ib in (cfg.get("inbounds") or []) if ib.get("tag")}
    if set(r.get("inboundTag") or []) != want or not want:
        sys.exit(1)
    if len(exempts) != 1 or exempts[0].get("ip") != [self_ip + "/32"]:
        sys.exit(1)
    if set(exempts[0].get("inboundTag") or []) != want:
        sys.exit(1)
    if all_rules.index(exempts[0]) > all_rules.index(r):
        sys.exit(1)
else:
    if obs or rules or exempts:
        sys.exit(1)
sys.exit(0)
PYEOF
}

xray_vpngate_apply() { # xray_vpngate_apply <on|off> <端口> [本机公网IP]（由 lib/vpngate.sh 的 vpngate_apply 调用）：变换 -> 校验 -> 结构自检 -> 备份 -> 原子写 -> 在跑才重启；没接过线且 mode=off 时直接返回、不动文件；mode=on 必须带合法公网 IP（生成管理面直连豁免），缺了中止不动文件
  local mode="$1" port="$2" self_ip="${3:-}" tmp bak
  if [[ "$DRY_RUN" = "1" ]]; then
    info "[干跑] Xray 接线：mode=$mode，SOCKS 127.0.0.1:$port（route_all 全量）；备份 $XRAY_CONFIG 后写入接线、校验通过才重启 xray"
    return 0
  fi
  [[ -f "$XRAY_CONFIG" ]] || { error "没找到 $XRAY_CONFIG，Xray 可能还没安装。"; return 1; }
  command -v python3 >/dev/null 2>&1 || { error "改 Xray 配置需要 python3，未找到，已中止（配置没动）。"; return 1; }
  if [[ "$mode" = "on" ]] && ! valid_ipv4 "$self_ip"; then
    error "开接线需要本机公网 IP 生成管理面直连豁免规则，没拿到合法 IP，已中止（配置没动）。"; return 1
  fi
  if [[ "$mode" != "on" ]] && ! grep -q "\"$XRAY_VPNGATE_TAG\"" "$XRAY_CONFIG"; then
    info "Xray 未接 VPNGate 线，无需变更。"; return 0
  fi
  tmp="$(mktemp --suffix=.json)" # 必须带 .json 后缀：xray run -test 靠扩展名判格式，无后缀临时文件必失败（cc2 真机实证）
  xray_vpngate_transform "$XRAY_CONFIG" "$tmp" "$mode" "$port" "$self_ip" || { error "生成接线后的 Xray 配置失败，原配置没动。"; rm -f "$tmp"; return 1; }
  if cmp -s "$tmp" "$XRAY_CONFIG"; then info "Xray 配置已是最新接线状态，未改动。"; rm -f "$tmp"; return 0; fi
  validate_json "$tmp" || { error "接线后的 Xray 配置校验没过，原配置没动。"; rm -f "$tmp"; return 1; }
  xray_vpngate_structure_ok "$tmp" "$mode" "$port" "$self_ip" || { error "接线后的 Xray 配置结构自检没过（vpngate-out 出站/兜底规则/公网 IP 豁免不对），原配置没动。"; rm -f "$tmp"; return 1; }
  if [[ -x "$XRAY_BIN" ]] && ! "$XRAY_BIN" run -test -config "$tmp" >/dev/null 2>&1; then
    error "Xray 原生校验（run -test）没过，原配置没动。"; rm -f "$tmp"; return 1
  fi
  bak="$(backup_file "$XRAY_CONFIG" "xray-vpngate")"; [[ -n "$bak" ]] && info "改 Xray 接线前已备份原配置：$bak"
  atomic_write "$XRAY_CONFIG" "$tmp"; rm -f "$tmp"
  if xray_running; then
    if systemctl restart xray.service 2>/dev/null; then info "Xray 已重启，VPNGate 接线生效。"
    else error "Xray 重启失败：配置已写入但可能没生效，请查 systemctl status xray.service。"; return 1; fi
  else
    info "Xray 配置已更新（服务未运行，下次启动生效）。"
  fi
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
  set_state xray_installed 0; set_state trojanx_enabled 0; info "Xray 已卸载。"
}

xray_manage_menu() {
  # 老装进菜单先自愈：serverNames 收敛 + shortIds 去空值/旧模式换随机（幂等，有改动才备份+重启），
  # 再把 state 里缺的端口/UUID/SNI/公钥从配置回读补齐，菜单顶部端口和生成链接才有真值可用
  if xray_installed; then xray_heal_config; xray_heal_state; trojanx_heal_state; fi
  while true; do
    clear 2>/dev/null || true
    echo "== 管理 Xray =="; echo "已安装：$(xray_installed && echo 是 || echo 否)  运行：$(xray_running && echo 运行中 || echo 未运行)  端口：$(get_state xray_port)  trojan-x：$([[ "$(get_state trojanx_enabled)" = "1" ]] && echo "开($(get_state trojanx_port))" || echo 关)"
    echo "1) 查看状态"
    echo "2) 启动"
    echo "3) 停止"
    echo "4) 重启"
    echo "5) 改域名"
    echo "6) 改端口"
    echo "7) 客户端配置（URI/二维码）"
    echo "8) 检查修复"
    echo "9) 卸载"
    echo "10) trojan-x 管理（Xray 内置 Trojan 入站）"
    echo "0) 返回"
    read -rp "选： " c
    case "$c" in
      1) systemctl status xray.service --no-pager 2>/dev/null || echo "未安装或无 systemd 状态。"; echo "端口：$(port_status_line "$(get_state xray_port)" tcp)"; pause;;
      2) systemctl start xray.service;; 3) systemctl stop xray.service;; 4) systemctl restart xray.service;;
      5) read -rp "新域名： " d; set_state domain "$d"; regenerate_all_clients; pause;;
      6) read -rp "新端口： " p; valid_port "$p" && set_state xray_port "$p" && info "端口已改，请重启 Xray 生效。" || error "端口无效。"; pause;;
      7) xray_client_config "$(get_state domain)" "$(get_state xray_port)"; pause;;
      8) xray_installed && validate_json "$XRAY_CONFIG" && info "配置校验通过。" || error "配置或安装有问题，见诊断菜单。"; pause;;
      9) xray_uninstall; pause;;
      10) trojanx_manage_menu;;
      0) return 0;;
      *) echo "无效选项。";;
    esac
  done
}
