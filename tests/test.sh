#!/usr/bin/env bash
# vps-tools v3.0.0 测试：干跑，不真装协议、不联网下载、不动系统服务
# 用法：bash tests/test.sh
set -uo pipefail
cd "$(dirname "$0")/.."
PASS=0; FAIL=0
check() { if eval "$2"; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1"; FAIL=$((FAIL+1)); fi; }

# 1. 语法
for f in vps-tools.sh lib/*.sh; do
  if bash -n "$f"; then PASS=$((PASS+1)); echo "PASS: bash -n $f"; else FAIL=$((FAIL+1)); echo "FAIL: bash -n $f"; fi
done

# 2. 主菜单 11 项
check "主菜单 11 项" "grep -q '1) 查看状态与客户端配置' vps-tools.sh && grep -q '6) 备份与恢复' vps-tools.sh && grep -q '7) BBR 网络优化' vps-tools.sh && grep -q '8) WARP 出站' vps-tools.sh && grep -q '11) 更新 vps-tools' vps-tools.sh"
# 3. 向导 6 步
check "向导 6 步" "grep -q '系统检查' vps-tools.sh && grep -q '确认前不改任何配置' vps-tools.sh"
# 4. 关键函数存在
for fn in trojan_install xray_install hy2_install bbr_menu warp_menu takeover_menu backup_menu domain_ssl_menu upgrade_script upgrade_core migrate_config regenerate_all_clients show_all_clients; do
  check "函数 $fn 存在" "grep -rq \"^$fn()\" lib/ vps-tools.sh"
done
# 5. 定稿关键规则
check "密码默认 16 个 0" "grep -q '0000000000000000' lib/core.sh"
check "节点名规则" "grep -q 'node_name Trojan' lib/trojan.sh && grep -q 'node_name Xray' lib/xray.sh && grep -q 'node_name Hysteria2' lib/hysteria2.sh"
check "端口默认" "grep -q '10443' lib/trojan.sh && grep -q '20443' lib/xray.sh && grep -q '30443' lib/hysteria2.sh"
check "BBR 只写 sysctl.d 配置" "grep -q '99-vps-tools-bbr.conf' lib/bbr.sh"
check "WARP 全局提示" "grep -q '整机其他出站流量也会走 WARP' lib/warp.sh"
check "卸载不删共享证书" "grep -q '不删共享证书' lib/trojan.sh"
check "Reality 说明" "grep -q 'Reality 不用' lib/xray.sh"
check "hetrix 不在" "! grep -rqi hetrix lib/ vps-tools.sh"
check "reinstall/lookbusy 不在主流程" "! grep -rqi 'reinstall\.sh' lib/ vps-tools.sh"
# 6. 干跑：--version / --help / status（用临时目录，不动 /opt）
export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-test-backup VPS_TOOLS_LOG=/tmp/vps-tools-test.log
check "干跑 --version" "bash vps-tools.sh --version | grep -q 3.0.0"
check "干跑 --help" "bash vps-tools.sh --help | grep -q 用法"
check "干跑 status 不报错" "bash vps-tools.sh status >/tmp/vps-tools-status.out 2>&1"
check "干跑 status 有三个协议" "grep -q Trojan /tmp/vps-tools-status.out && grep -q Xray /tmp/vps-tools-status.out && grep -q Hysteria2 /tmp/vps-tools-status.out"
check "干跑备份" "bash vps-tools.sh backup >/tmp/vps-tools-backup.out 2>&1"
# 7. README 与菜单一致
check "README 有 11 项菜单" "grep -q '备份与恢复' README.md && grep -q 'BBR 网络优化' README.md && grep -q 'WARP 出站' README.md"
# 8. Hy2 连接保活 + 端口跳跃 + Salamander 混淆（干跑断言，只打印命令不动系统）
check "Hy2 模板带 quic 保活段" "grep -q 'keepAlivePeriod: 10s' lib/hysteria2.sh && grep -q 'maxIdleTimeout: 60s' lib/hysteria2.sh"
check "Hy2 菜单有端口跳跃/混淆开关" "grep -q '端口跳跃开关' lib/hysteria2.sh && grep -q '混淆开关' lib/hysteria2.sh"
check "Hy2 伪装站默认微软且菜单可改" "grep -q 'https://www.microsoft.com' lib/hysteria2.sh && grep -q '改伪装站' lib/hysteria2.sh"
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test
  source lib/core.sh; source lib/hysteria2.sh
  set_state hy2_port 30443; set_state domain example.com; set_state hy2_password testpw
  hy2_hop_enable 30000-39999
  hy2_obfs_enable
  printf 'https://example.org\n' | hy2_masquerade_change
  hy2_client_config example.com testpw 30443
) >/tmp/vps-tools-hy2feat.out 2>&1
check "干跑开端口跳跃有 REDIRECT 到 30443" "grep -q 'iptables -t nat -A PREROUTING' /tmp/vps-tools-hy2feat.out && grep -q '30000:39999' /tmp/vps-tools-hy2feat.out && grep -q 'REDIRECT --to-ports 30443' /tmp/vps-tools-hy2feat.out"
check "干跑跳跃状态已记录" "grep -q '^hy2_hop_enabled=1' /tmp/vps-tools-test/state.conf && grep -q '^hy2_hop_range=30000-39999' /tmp/vps-tools-test/state.conf"
check "干跑开混淆生成独立密码并记录" "grep -q '^hy2_obfs_enabled=1' /tmp/vps-tools-test/state.conf && grep -qE '^hy2_obfs_password=.+' /tmp/vps-tools-test/state.conf"
check "干跑 URI 同时带 mport 和 obfs" "grep -q 'mport=30000-39999' /tmp/vps-tools-hy2feat.out && grep -q 'obfs=salamander' /tmp/vps-tools-hy2feat.out && grep -q 'obfs-password=' /tmp/vps-tools-hy2feat.out"
check "干跑改伪装站输出含目标地址" "grep -q 'https://example.org' /tmp/vps-tools-hy2feat.out"
check "干跑改伪装站状态已记录" "grep -q '^hy2_masquerade_url=https://example.org' /tmp/vps-tools-test/state.conf"

# 9. 真机三坑修复：自举永远跑旧版 / 老装 config 缺 quic 段 / 状态丢失生成空链接
check "自举带整包比较和旧包备份" "grep -q 'pkg_same' vps-tools.sh && grep -q 'diff -rq' vps-tools.sh && grep -q 'bak-' vps-tools.sh"
check "自举与菜单更新比对口径一致（两份 pkg_same 都用 diff -rq 整包比对）" "grep -q 'diff -rq' vps-tools.sh && grep -q 'diff -rq' lib/backup.sh"
check "自举下载失败回退本机旧包" "grep -q '改用本机已存整包' vps-tools.sh"
check "干跑自举输出含下载/比较" "VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_SRC_DIR=/tmp/vps-tools-nosuch-src bash <(cat vps-tools.sh) --version >/tmp/vps-tools-boot.out 2>&1; grep -q '下载' /tmp/vps-tools-boot.out && grep -q '比较' /tmp/vps-tools-boot.out"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-heal
  rm -rf /tmp/vps-tools-heal; mkdir -p /tmp/vps-tools-heal/certs
  source lib/core.sh; source lib/hysteria2.sh
  HY2_CONFIG=/tmp/vps-tools-heal/config.yaml
  cat > "$HY2_CONFIG" <<'YAML'
listen: :30443
tls:
  cert: /tmp/vps-tools-heal/certs/example.com.crt
  key: /tmp/vps-tools-heal/certs/example.com.key
auth:
  type: password
  password: 'healpass123'
masquerade:
  type: proxy
YAML
  hy2_heal_state
  hy2_client_config "$(get_state domain)" "$(get_state hy2_password)" "$(get_state hy2_port)"
  hy2_ensure_quic
  hy2_ensure_quic
) >/tmp/vps-tools-heal.out 2>&1
check "自愈回填端口" "grep -q '^hy2_port=30443' /tmp/vps-tools-heal/state.conf"
check "自愈回填密码（去引号）" "grep -q '^hy2_password=healpass123' /tmp/vps-tools-heal/state.conf"
check "自愈回填域名（证书文件名）" "grep -q '^hy2_domain=example.com' /tmp/vps-tools-heal/state.conf"
check "自愈后 URI 无空段" "grep -q 'hysteria2://healpass123@example.com:30443/?sni=example.com' /tmp/vps-tools-heal/clients/hy2-example.com.txt"
check "老装补 quic 段且只补一次" "grep -q 'keepAlivePeriod: 10s' /tmp/vps-tools-heal/config.yaml && [ \"$(grep -c '^quic:' /tmp/vps-tools-heal/config.yaml)\" = '1' ] && grep -qE '^listen: ([0-9.]+)?:30443$' /tmp/vps-tools-heal/config.yaml"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-heal2
  rm -rf /tmp/vps-tools-heal2; mkdir -p /tmp/vps-tools-heal2
  source lib/core.sh; source lib/hysteria2.sh
  HY2_CONFIG=/tmp/vps-tools-heal2/config.yaml
  printf 'listen: :30443\n' > "$HY2_CONFIG"
  hy2_client_config "" "" ""
) >/tmp/vps-tools-heal2.out 2>&1
check "状态和配置都缺时拒绝生成空链接" "grep -q '已拒绝生成' /tmp/vps-tools-heal2.out && grep -q '密码' /tmp/vps-tools-heal2.out && ! ls /tmp/vps-tools-heal2/clients/hy2-*.txt >/dev/null 2>&1"

# 10. Xray 配置正确性：serverNames 只留 SNI（dest 真站证书 SAN 没有用户域名）、shortId 随机生成、老装自愈
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-xray VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-xray-backup
  rm -rf /tmp/vps-tools-xray
  source lib/core.sh; source lib/xray.sh
  detect_os_arch
  xray_install example.com 20443
  python3 -c "
import json
rs = json.load(open('/tmp/xray-config.json'))['inbounds'][0]['streamSettings']['realitySettings']
print('XRAY_SN=' + ','.join(rs['serverNames']))
print('XRAY_SID=' + ','.join(rs['shortIds']))
"
) >/tmp/vps-tools-xray.out 2>&1
check "干跑 Xray 模板 serverNames 只含 SNI 不含用户域名" "grep -q '^XRAY_SN=www.microsoft.com$' /tmp/vps-tools-xray.out"
check "干跑 Xray 模板 shortIds 是单个随机 16 位十六进制" "grep -qE '^XRAY_SID=[0-9a-f]{16}$' /tmp/vps-tools-xray.out"
check "干跑 Xray 状态记了 shortId 且链接 sid 一致" "grep -q \"sid=$(grep '^xray_short_id=' /tmp/vps-tools-xray/state.conf | cut -d= -f2)&\" /tmp/vps-tools-xray/clients/xray-example.com.txt"
# Xray 官方资产名和全局 ARCH_LABEL 不是一套（x86_64 是 64 不是 amd64），拼错名会 404
( source lib/core.sh; source lib/xray.sh
  ARCH=x86_64; echo "ZIP_X86=$(xray_zip_name)"
  ARCH=aarch64; echo "ZIP_ARM=$(xray_zip_name)"
  ARCH=riscv64; if xray_zip_name >/dev/null 2>&1; then echo "ZIP_UNSUPPORTED=ok"; else echo "ZIP_UNSUPPORTED=rejected"; fi
) >/tmp/vps-tools-xrayarch.out 2>&1
check "Xray x86_64 资产名是 Xray-linux-64.zip" "grep -q '^ZIP_X86=Xray-linux-64.zip$' /tmp/vps-tools-xrayarch.out"
check "Xray arm64 资产名是 Xray-linux-arm64-v8a.zip" "grep -q '^ZIP_ARM=Xray-linux-arm64-v8a.zip$' /tmp/vps-tools-xrayarch.out"
check "Xray 不支持的架构拒绝拼名" "grep -q '^ZIP_UNSUPPORTED=rejected$' /tmp/vps-tools-xrayarch.out"
case "$(uname -m)" in x86_64) EXPZIP="Xray-linux-64.zip";; aarch64|arm64) EXPZIP="Xray-linux-arm64-v8a.zip";; *) EXPZIP="";; esac
[[ -z "$EXPZIP" ]] || check "干跑 Xray 下载 URL 用官方资产名" "grep -q '$EXPZIP' /tmp/vps-tools-xray.out"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-xrayheal VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-xrayheal-backup
  rm -rf /tmp/vps-tools-xrayheal /tmp/vps-tools-xrayheal-backup; mkdir -p /tmp/vps-tools-xrayheal
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-xrayheal/config.json
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "port": 20443, "protocol": "vless",
    "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "show": false, "dest": "www.microsoft.com:443", "xver": 0,
        "serverNames": ["example.com", "www.microsoft.com"],
        "privateKey": "dummypriv", "shortIds": ["", "0123456789abcdef"]
      }
    }
  }],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ]
}
JSON
  set_state xray_sni www.microsoft.com
  xray_heal_config
  cp "$XRAY_CONFIG" /tmp/vps-tools-xrayheal/after-first.json
  xray_heal_config
  cmp -s "$XRAY_CONFIG" /tmp/vps-tools-xrayheal/after-first.json && echo XRAY_HEAL_IDEMPOTENT
  python3 -c "
import json
rs = json.load(open('/tmp/vps-tools-xrayheal/config.json'))['inbounds'][0]['streamSettings']['realitySettings']
print('HEAL_SN=' + ','.join(rs['serverNames']))
print('HEAL_SID=' + ','.join(rs['shortIds']))
"
) >/tmp/vps-tools-xrayheal.out 2>&1
check "自愈后 serverNames 只剩 SNI" "grep -q '^HEAL_SN=www.microsoft.com$' /tmp/vps-tools-xrayheal.out"
check "自愈后旧模式 shortIds 整组换成随机 16 位" "grep -qE '^HEAL_SID=[0-9a-f]{16}$' /tmp/vps-tools-xrayheal.out && ! grep -q '0123456789abcdef' /tmp/vps-tools-xrayheal/config.json"
check "自愈回填 state 与配置 shortId 一致" "grep -q \"^xray_short_id=$(grep '^HEAL_SID=' /tmp/vps-tools-xrayheal.out | cut -d= -f2)$\" /tmp/vps-tools-xrayheal/state.conf"
check "自愈改动前有备份" "ls /tmp/vps-tools-xrayheal-backup/xray-heal/*config.json >/dev/null 2>&1"
check "自愈幂等（第二次跑无变化）" "grep -q XRAY_HEAL_IDEMPOTENT /tmp/vps-tools-xrayheal.out"

# 10b. Xray 老装状态自愈：state 全空时从 config 回读 port/uuid/SNI，公钥由私钥推导；缺项拒绝生成链接
# 测试密钥对：私钥 bytes(1..32)，公钥由独立实现的 X25519（已用 RFC 7748 向量校验）预先算好，
# 测试环境没有真 xray 二进制，用桩脚本模拟 `xray x25519 -i <私钥>` 的输出格式（Private key:/Password: 两行）
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-xraystate VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-xraystate-backup
  rm -rf /tmp/vps-tools-xraystate /tmp/vps-tools-xraystate-backup; mkdir -p /tmp/vps-tools-xraystate/bin
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-xraystate/config.json
  XRAY_BIN=/tmp/vps-tools-xraystate/bin/xray
  cat > "$XRAY_BIN" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" = "x25519" && "$2" = "-i" && "$3" = "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA" ]]; then
  echo "Private key: AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"
  echo "Password: B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9_AsrhtHHw"
  exit 0
fi
exit 1
STUB
  chmod +x "$XRAY_BIN"
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "port": 20443, "protocol": "vless",
    "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "show": false, "dest": "www.microsoft.com:443", "xver": 0,
        "serverNames": ["www.microsoft.com"],
        "privateKey": "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA", "shortIds": ["", "0123456789abcdef"]
      }
    }
  }],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ]
}
JSON
  xray_heal_config
  xray_heal_state
  echo "ST_PORT=$(get_state xray_port)"
  echo "ST_UUID=$(get_state xray_uuid)"
  echo "ST_SNI=$(get_state xray_sni)"
  echo "ST_PUB=$(get_state xray_public_key)"
  xray_client_config example.com ""
  set_state xray_port 31001
  xray_heal_state
  echo "ST_PORT_KEEP=$(get_state xray_port)"
) >/tmp/vps-tools-xraystate.out 2>&1
check "状态自愈回填端口" "grep -q '^ST_PORT=20443$' /tmp/vps-tools-xraystate.out"
check "状态自愈回填 UUID" "grep -q '^ST_UUID=11111111-2222-3333-4444-555555555555$' /tmp/vps-tools-xraystate.out"
check "状态自愈回填 SNI" "grep -q '^ST_SNI=www.microsoft.com$' /tmp/vps-tools-xraystate.out"
check "状态自愈公钥由私钥正确推导（测试向量）" "grep -q '^ST_PUB=B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9_AsrhtHHw$' /tmp/vps-tools-xraystate.out"
check "状态自愈后生成的链接四项齐全" "grep -q '^vless://11111111-2222-3333-4444-555555555555@example.com:20443?' /tmp/vps-tools-xraystate/clients/xray-example.com.txt && grep -q 'pbk=B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9_AsrhtHHw' /tmp/vps-tools-xraystate/clients/xray-example.com.txt"
check "状态自愈不覆盖已有值" "grep -q '^ST_PORT_KEEP=31001$' /tmp/vps-tools-xraystate.out"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-xraynone VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-xraynone-backup
  rm -rf /tmp/vps-tools-xraynone /tmp/vps-tools-xraynone-backup; mkdir -p /tmp/vps-tools-xraynone
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-xraynone/config.json
  xray_client_config example.com ""
) >/tmp/vps-tools-xraynone.out 2>&1
check "无配置无状态时拒绝生成并逐项列出缺失" "grep -q '已拒绝生成' /tmp/vps-tools-xraynone.out && grep -q 'UUID' /tmp/vps-tools-xraynone.out && grep -q '公钥' /tmp/vps-tools-xraynone.out && grep -q '端口' /tmp/vps-tools-xraynone.out && grep -q 'shortId' /tmp/vps-tools-xraynone.out && ! ls /tmp/vps-tools-xraynone/clients/xray-*.txt >/dev/null 2>&1"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-xraybad VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-xraybad-backup
  rm -rf /tmp/vps-tools-xraybad /tmp/vps-tools-xraybad-backup; mkdir -p /tmp/vps-tools-xraybad/bin
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-xraybad/config.json
  XRAY_BIN=/tmp/vps-tools-xraybad/bin/xray
  printf '#!/usr/bin/env bash\nexit 1\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "port": 20443, "protocol": "vless",
    "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "show": false, "dest": "www.microsoft.com:443", "xver": 0,
        "serverNames": ["www.microsoft.com"],
        "privateKey": "not-a-real-key", "shortIds": ["abcd1234abcd1234"]
      }
    }
  }],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ]
}
JSON
  xray_client_config example.com ""
) >/tmp/vps-tools-xraybad.out 2>&1
check "私钥推导不出公钥时拒绝生成并只报缺公钥" "grep -q '已拒绝生成' /tmp/vps-tools-xraybad.out && grep -q '公钥' /tmp/vps-tools-xraybad.out && ! grep -q '缺关键项：.*shortId' /tmp/vps-tools-xraybad.out && ! ls /tmp/vps-tools-xraybad/clients/xray-*.txt >/dev/null 2>&1"

# 11. 版本日期 + 打开查新版提示（纯函数不联网）+ 菜单一项一行
check "VERSION 第一行仍是版本号" "[ \"$(head -n1 VERSION)\" = '3.0.0' ] && [ \"$(sed -n '2p' VERSION)\" = '2026-12-07' ]"
check "core.sh 版本日期常量与 VERSION 一致" "grep -q 'VPS_TOOLS_RELEASE_DATE=\"2026-12-07\"' lib/core.sh"
( source lib/core.sh
  version_update_available "3.0.0
2026-12-07" "3.0.0
2026-12-07" && echo SAME_BAD || echo SAME_OK
  version_update_available "3.0.0
2026-12-07" "3.1.0
2026-12-08" && echo VERUP_OK || echo VERUP_BAD
  version_update_available "3.0.0
2026-12-07" "3.0.0
2026-12-09" && echo DATEUP_OK || echo DATEUP_BAD
  version_update_available "3.0.0
2026-12-07" "" && echo EMPTY_BAD || echo EMPTY_OK
) >/tmp/vps-tools-vercheck.out 2>&1
check "查更新纯函数：内容相同无更新" "grep -q SAME_OK /tmp/vps-tools-vercheck.out"
check "查更新纯函数：远端版本更高有更新" "grep -q VERUP_OK /tmp/vps-tools-vercheck.out"
check "查更新纯函数：同版本日期更新也有更新" "grep -q DATEUP_OK /tmp/vps-tools-vercheck.out"
check "查更新纯函数：远端为空无更新" "grep -q EMPTY_OK /tmp/vps-tools-vercheck.out"
check "干跑查更新不联网不提示" "( export VPS_TOOLS_DRY_RUN=1; source lib/core.sh; check_latest_version; [ -z \"\$UPDATE_NOTICE\" ] )"
check "干跑主菜单顶部带发布日期" "printf '0\n' | VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test bash vps-tools.sh 2>/dev/null | grep -q 'v3.0.0 · 2026-12-07'"
check "菜单一项一行：旧挤行已拆" "! grep -q '更新脚本本体  2)' lib/backup.sh && ! grep -q '安装 Trojan（10443/TCP）  2)' vps-tools.sh && ! grep -q '查看状态  2) 启动' lib/trojan.sh lib/xray.sh lib/hysteria2.sh"
check "菜单一项一行：单项独立成行" "grep -q 'echo \"1) 更新脚本本体\"' lib/backup.sh && grep -q 'echo \"5) 配置迁移检查\"' lib/backup.sh && grep -q 'echo \"13) 改伪装站\"' lib/hysteria2.sh && grep -q 'echo \"1) FQ（默认）\"' lib/bbr.sh"

# 12. 脚本本体更新双路径：开发机 checkout 走 git pull，正式装机（tarball 整包、无 .git）走整包比对/替换
( export VPS_TOOLS_DRY_RUN=0
  rm -rf /tmp/vps-tools-pkgsame; mkdir -p /tmp/vps-tools-pkgsame/{a,b,c,d,e,f}/lib
  for d in a b c d e f; do printf '3.0.0\n2026-12-07\n' > /tmp/vps-tools-pkgsame/$d/VERSION; echo same-entry > /tmp/vps-tools-pkgsame/$d/vps-tools.sh; echo core > /tmp/vps-tools-pkgsame/$d/lib/core.sh; echo libfile > /tmp/vps-tools-pkgsame/$d/lib/backup.sh; done
  printf '3.1.0\n2026-12-08\n' > /tmp/vps-tools-pkgsame/c/VERSION
  echo other-entry > /tmp/vps-tools-pkgsame/d/vps-tools.sh
  printf 'libfilx\n' > /tmp/vps-tools-pkgsame/e/lib/backup.sh
  echo extra > /tmp/vps-tools-pkgsame/f/lib/extra.sh
  source lib/core.sh; source lib/backup.sh
  pkg_same /tmp/vps-tools-pkgsame/a /tmp/vps-tools-pkgsame/b && echo PKGSAME_OK || echo PKGSAME_BAD
  pkg_same /tmp/vps-tools-pkgsame/a /tmp/vps-tools-pkgsame/c && echo PKGVER_BAD || echo PKGVER_OK
  pkg_same /tmp/vps-tools-pkgsame/a /tmp/vps-tools-pkgsame/d && echo PKGENTRY_BAD || echo PKGENTRY_OK
  pkg_same /tmp/vps-tools-pkgsame/a /tmp/vps-tools-pkgsame/e && echo PKGLIB_BAD || echo PKGLIB_OK
  pkg_same /tmp/vps-tools-pkgsame/a /tmp/vps-tools-pkgsame/f && echo PKGEXTRA_BAD || echo PKGEXTRA_OK
) >/tmp/vps-tools-pkgsame.out 2>&1
check "pkg_same：整包全同算无更新" "grep -q PKGSAME_OK /tmp/vps-tools-pkgsame.out"
check "pkg_same：VERSION 不同算有更新" "grep -q PKGVER_OK /tmp/vps-tools-pkgsame.out"
check "pkg_same：入口脚本不同算有更新" "grep -q PKGENTRY_OK /tmp/vps-tools-pkgsame.out"
check "pkg_same：只改一个 lib 文件也算有更新（整包比对回归）" "grep -q PKGLIB_OK /tmp/vps-tools-pkgsame.out"
check "pkg_same：多出一个文件也算有更新" "grep -q PKGEXTRA_OK /tmp/vps-tools-pkgsame.out"
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-test-backup VPS_TOOLS_SRC_DIR=/tmp/vps-tools-fakepkg
  rm -rf /tmp/vps-tools-fakepkg; mkdir -p /tmp/vps-tools-fakepkg/lib
  printf '3.0.0\n2026-12-07\n' > /tmp/vps-tools-fakepkg/VERSION
  echo fake-entry > /tmp/vps-tools-fakepkg/vps-tools.sh
  source lib/core.sh; source lib/backup.sh
  upgrade_script
) >/tmp/vps-tools-upgrade.out 2>&1
check "干跑更新脚本本体（非 git 装机）走整包口径" "grep -q '整包更新' /tmp/vps-tools-upgrade.out && grep -q 'main.tar.gz' /tmp/vps-tools-upgrade.out"
check "干跑更新脚本本体（非 git 装机）不再出现 git pull" "! grep -q 'git pull' /tmp/vps-tools-upgrade.out"

# 13. 域名校验兼容 1:1 NAT 云主机：解析命中任一网卡 IP 或公网 IP 即通过（桩 getent/hostname/curl，不真联网）
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-domain VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-domain-backup VPS_TOOLS_LOG=/tmp/vps-tools-domain.log
  rm -rf /tmp/vps-tools-domain /tmp/vps-tools-domain-backup; mkdir -p /tmp/vps-tools-domain
  source lib/core.sh
  STUB_NIC="10.0.0.173"; STUB_RESOLVED="64.181.255.182"
  getent() { local ip; for ip in $STUB_RESOLVED; do printf '%s STREAM stub\n' "$ip"; done; }
  hostname() { [[ "${1:-}" = "-I" ]] && echo "$STUB_NIC"; }
  curl() { return 1; }
  set_state public_ip 64.181.255.182
  domain_resolves_to_local example.com >/dev/null 2>&1 && echo DOMAIN_PUB_OK || echo DOMAIN_PUB_BAD
  STUB_RESOLVED="10.0.0.173"
  domain_resolves_to_local example.com >/dev/null 2>&1 && echo DOMAIN_NIC_OK || echo DOMAIN_NIC_BAD
  STUB_RESOLVED="198.51.100.7"
  domain_resolves_to_local example.com && echo DOMAIN_BAD_BAD || echo DOMAIN_BAD_OK
  ip_in_list "2001:db8::1" "10.0.0.173
2001:db8::1" && echo IPINLIST_OK || echo IPINLIST_BAD
  ip_in_list "192.0.2.1" "10.0.0.173" && echo IPINLIST_BAD2 || echo IPINLIST_OK2
) >/tmp/vps-tools-domain.out 2>&1
check "域名校验：解析到公网 IP（不在网卡集合）也通过" "grep -q DOMAIN_PUB_OK /tmp/vps-tools-domain.out"
check "域名校验：解析到网卡 IP 通过" "grep -q DOMAIN_NIC_OK /tmp/vps-tools-domain.out"
check "域名校验：解析到无关 IP 拒绝" "grep -q DOMAIN_BAD_OK /tmp/vps-tools-domain.out"
check "域名校验：拒绝文案含解析/网卡/公网三方 IP" "grep '既不在本机网卡 IP' /tmp/vps-tools-domain.out | grep -q '198.51.100.7' && grep '既不在本机网卡 IP' /tmp/vps-tools-domain.out | grep -q '10.0.0.173' && grep '既不在本机网卡 IP' /tmp/vps-tools-domain.out | grep -q '64.181.255.182'"
check "ip_in_list：IPv6 精确命中" "grep -q IPINLIST_OK /tmp/vps-tools-domain.out"
check "ip_in_list：不在列表返回非 0" "grep -q IPINLIST_OK2 /tmp/vps-tools-domain.out"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-domain2 VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-domain2-backup VPS_TOOLS_LOG=/tmp/vps-tools-domain2.log
  rm -rf /tmp/vps-tools-domain2 /tmp/vps-tools-domain2-backup; mkdir -p /tmp/vps-tools-domain2
  source lib/core.sh
  STUB_NIC="10.0.0.173"; STUB_RESOLVED="10.0.0.173"
  getent() { local ip; for ip in $STUB_RESOLVED; do printf '%s STREAM stub\n' "$ip"; done; }
  hostname() { [[ "${1:-}" = "-I" ]] && echo "$STUB_NIC"; }
  curl() { return 1; }
  if public_ip >/dev/null 2>&1; then echo PUBIP_BAD; else echo PUBIP_FAIL_OK; fi
  grep -q '^public_ip=' /tmp/vps-tools-domain2/state.conf 2>/dev/null && echo PUBIP_NOCACHE_BAD || echo PUBIP_NOCACHE_OK
  domain_resolves_to_local example.com >/dev/null 2>&1 && echo DOMAIN_FALLBACK_OK || echo DOMAIN_FALLBACK_BAD
  STUB_RESOLVED="198.51.100.7"
  domain_resolves_to_local example.com && echo DOMAIN_NOPUB_BAD || echo DOMAIN_NOPUB_OK
) >/tmp/vps-tools-domain2.out 2>&1
check "public_ip：元数据与回显全部失败返回非 0 不崩溃" "grep -q PUBIP_FAIL_OK /tmp/vps-tools-domain2.out"
check "public_ip：获取失败不写缓存" "grep -q PUBIP_NOCACHE_OK /tmp/vps-tools-domain2.out"
check "域名校验：无公网 IP 时回退只比网卡（命中仍通过）" "grep -q DOMAIN_FALLBACK_OK /tmp/vps-tools-domain2.out"
check "域名校验：无公网 IP 且解析无关时拒绝并提示未获取到" "grep -q DOMAIN_NOPUB_OK /tmp/vps-tools-domain2.out && grep -q '未获取到' /tmp/vps-tools-domain2.out"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-domain3 VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-domain3-backup VPS_TOOLS_LOG=/tmp/vps-tools-domain3.log
  rm -rf /tmp/vps-tools-domain3 /tmp/vps-tools-domain3-backup; mkdir -p /tmp/vps-tools-domain3
  source lib/core.sh
  curl() { echo "203.0.113.9"; }
  p="$(public_ip || true)"; [[ "$p" = "203.0.113.9" ]] && echo PUBIP_FETCH_OK || echo PUBIP_FETCH_BAD
  grep -q '^public_ip=203.0.113.9' /tmp/vps-tools-domain3/state.conf && echo PUBIP_CACHE_OK || echo PUBIP_CACHE_BAD
) >/tmp/vps-tools-domain3.out 2>&1
check "public_ip：回显成功返回该 IP" "grep -q PUBIP_FETCH_OK /tmp/vps-tools-domain3.out"
check "public_ip：成功后缓存进 state" "grep -q PUBIP_CACHE_OK /tmp/vps-tools-domain3.out"

# 14. 密码捕获纯净度回归（sj2 实测）：password_prompt 靠 stdout 返回密码、调用方 $(...) 捕获，
# 函数内的警告曾走 stdout 被整行当成密码写进 state/配置/链接（小火箭导入密码变成 "[注意] 已使用默认密码…"）。
# 纪律：密码函数 stdout 只许有密码本身，提示/警告/确认全走 stderr。
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-pwtest
  rm -rf /tmp/vps-tools-pwtest; mkdir -p /tmp/vps-tools-pwtest
  source lib/core.sh
  pw="$(printf '\n' | password_prompt Hysteria2 2>/tmp/vps-tools-pwtest/err1)"
  [[ "$pw" = "0000000000000000" ]] && echo PW_DEFAULT_OK || echo "PW_DEFAULT_BAD[$pw]"
  grep -q '已使用默认密码' /tmp/vps-tools-pwtest/err1 && echo PW_DEFAULT_WARN_STDERR_OK || echo PW_DEFAULT_WARN_STDERR_BAD
  pw2="$(printf 'abc123\ny\n' | password_prompt Trojan 2>/dev/null)"
  [[ "$pw2" = "abc123" ]] && echo PW_WEAK_OK || echo "PW_WEAK_BAD[$pw2]"
  pw3="$(printf 'abc123\nn\nStr0ngPassword!\n' | password_prompt Trojan 2>/dev/null)"
  [[ "$pw3" = "Str0ngPassword!" ]] && echo PW_WEAK_RETRY_OK || echo "PW_WEAK_RETRY_BAD[$pw3]"
  pw4="$(printf 'Str0ngPassword!\n' | password_prompt Trojan 2>/dev/null)"
  [[ "$pw4" = "Str0ngPassword!" ]] && echo PW_STRONG_OK || echo "PW_STRONG_BAD[$pw4]"
) >/tmp/vps-tools-pwtest.out 2>&1
check "password_prompt 留空：捕获值严格等于 16 个 0（无 ANSI/中文夹带）" "grep -q PW_DEFAULT_OK /tmp/vps-tools-pwtest.out"
check "password_prompt 留空：默认密码警告改走 stderr" "grep -q PW_DEFAULT_WARN_STDERR_OK /tmp/vps-tools-pwtest.out"
check "password_prompt 弱密码确认继续：捕获值干净" "grep -q PW_WEAK_OK /tmp/vps-tools-pwtest.out"
check "password_prompt 弱密码拒绝后重输：捕获值干净" "grep -q PW_WEAK_RETRY_OK /tmp/vps-tools-pwtest.out"
check "password_prompt 强密码：捕获值原样" "grep -q PW_STRONG_OK /tmp/vps-tools-pwtest.out"
# 同类审计点：do_backup 靠 stdout 返回备份路径，干跑分支的 info 提示曾混在返回值前面，一并改走 stderr
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-bkclean VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-bkclean-backup VPS_TOOLS_LOG=/tmp/vps-tools-bkclean.log
  rm -rf /tmp/vps-tools-bkclean /tmp/vps-tools-bkclean-backup; mkdir -p /tmp/vps-tools-bkclean
  source lib/core.sh; source lib/backup.sh
  out="$(do_backup audit-check 2>/dev/null)"
  [[ "$out" = "/tmp/vps-tools-bkclean-backup/backup-"*.tar.gz ]] && echo BACKUP_CLEAN_OK || echo "BACKUP_CLEAN_BAD[$out]"
) >/tmp/vps-tools-bkclean.out 2>&1
check "do_backup 干跑：捕获值只有备份路径、无 UI 文字" "grep -q BACKUP_CLEAN_OK /tmp/vps-tools-bkclean.out"

# 15. 安装向导：Hy2 加长版三问（混淆/伪装站/端口跳跃，确认前问、默认关/默认微软/默认关）+ Trojan/Xray 向导不变
# PATH 桩：getent 让域名解析命中 stub 公网 IP、curl 回 stub 公网 IP、ss 假装 80 在听（SSL 步不再追问）、hostname 给内网 IP
rm -rf /tmp/vps-tools-wizbin; mkdir -p /tmp/vps-tools-wizbin
printf '#!/bin/sh\necho "203.0.113.9 STREAM stub"\n' > /tmp/vps-tools-wizbin/getent
printf '#!/bin/sh\nif [ "${1:-}" = "-I" ]; then echo "10.0.0.173"; else echo stubhost; fi\n' > /tmp/vps-tools-wizbin/hostname
printf '#!/bin/sh\necho "203.0.113.9"\n' > /tmp/vps-tools-wizbin/curl
printf '#!/bin/sh\necho "LISTEN 0 4096 0.0.0.0:80 0.0.0.0:*"\n' > /tmp/vps-tools-wizbin/ss
chmod +x /tmp/vps-tools-wizbin/*
wiz_run() { # wiz_run <场景名> <协议> <标准输入>：干跑跑一遍安装向导，输出落 /tmp/vps-tools-<场景名>.out，状态/客户端落在同名目录
  local name="$1" proto="$2" input="$3"
  rm -rf "/tmp/vps-tools-$name"
  printf '%s' "$input" | env PATH="/tmp/vps-tools-wizbin:$PATH" VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR="/tmp/vps-tools-$name" VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-wiz-backup VPS_TOOLS_LOG=/tmp/vps-tools-wiz.log bash vps-tools.sh install "$proto" >"/tmp/vps-tools-$name.out" 2>&1
}
wiz_run wizdef hy2 $'example.com\n\n\n\n\n\ny\n'
wiz_run wizobfs hy2 $'example.com\nStr0ngPassword!\n\ny\n\n\ny\n'
wiz_run wizmasq hy2 $'example.com\nStr0ngPassword!\n\n\nhttps://example.org\n\ny\n'
wiz_run wizbad hy2 $'example.com\nStr0ngPassword!\n\n\nhttp://bad.example\ny\n\ny\n'
wiz_run wizhop hy2 $'example.com\nStr0ngPassword!\n\n\n\ny\ny\n'
wiz_run wizcombo hy2 $'example.com\nStr0ngPassword!\n\ny\nhttps://example.org\ny\ny\n'
wiz_run wiztrojan trojan $'example.com\nStr0ngPassword!\n\ny\n'
wiz_run wizxray xray $'example.com\n\nn\ny\n'
check "干跑 Hy2 向导（全默认）：9 步标注齐全" "grep -qF '（9 步' /tmp/vps-tools-wizdef.out && grep -qF '[9/9] 确认' /tmp/vps-tools-wizdef.out"
check "干跑 Hy2 向导（全默认）：确认页列全三项" "grep -qF '混淆：关' /tmp/vps-tools-wizdef.out && grep -qF '伪装站：https://www.microsoft.com' /tmp/vps-tools-wizdef.out && grep -qF '端口跳跃：关' /tmp/vps-tools-wizdef.out"
check "干跑 Hy2 向导（全默认）：服务端配置伪装站默认且无 obfs 段" "grep -qF 'url: https://www.microsoft.com' /tmp/vps-tools-wizdef.out && ! grep -q '^obfs:' /tmp/vps-tools-wizdef.out"
check "干跑 Hy2 向导（全默认）：客户端链接无 mport/obfs" "grep -qF 'hysteria2://0000000000000000@example.com:30443/' /tmp/vps-tools-wizdef/clients/hy2-example.com.txt && ! grep -q 'mport=' /tmp/vps-tools-wizdef/clients/hy2-example.com.txt && ! grep -q 'obfs=' /tmp/vps-tools-wizdef/clients/hy2-example.com.txt"
check "干跑 Hy2 向导（全默认）：状态记录默认伪装站、混淆关、跳跃关" "grep -q '^hy2_masquerade_url=https://www.microsoft.com' /tmp/vps-tools-wizdef/state.conf && grep -q '^hy2_obfs_enabled=0' /tmp/vps-tools-wizdef/state.conf && ! grep -q '^hy2_hop_enabled=1' /tmp/vps-tools-wizdef/state.conf"
check "干跑 Hy2 向导（开混淆）：服务端配置带 obfs 段" "grep -q '^obfs:' /tmp/vps-tools-wizobfs.out && grep -qF 'type: salamander' /tmp/vps-tools-wizobfs.out"
check "干跑 Hy2 向导（开混淆）：状态已开且独立密码已生成" "grep -q '^hy2_obfs_enabled=1' /tmp/vps-tools-wizobfs/state.conf && grep -qE '^hy2_obfs_password=[0-9a-f]{32}' /tmp/vps-tools-wizobfs/state.conf"
WIZ_OBFS_PW="$(grep '^hy2_obfs_password=' /tmp/vps-tools-wizobfs/state.conf | cut -d= -f2-)"
check "干跑 Hy2 向导（开混淆）：客户端链接 obfs 密码与状态一致" "grep -q \"obfs=salamander&obfs-password=${WIZ_OBFS_PW}\" /tmp/vps-tools-wizobfs/clients/hy2-example.com.txt"
check "干跑 Hy2 向导（自定义伪装站）：服务端配置用自定义地址" "grep -qF 'url: https://example.org' /tmp/vps-tools-wizmasq.out"
check "干跑 Hy2 向导（自定义伪装站）：状态已记录" "grep -q '^hy2_masquerade_url=https://example.org' /tmp/vps-tools-wizmasq/state.conf"
check "干跑 Hy2 向导（伪装站校验不过）：报错后回退默认不卡死" "grep -qF '必须以 https:// 开头' /tmp/vps-tools-wizbad.out && grep -qF 'url: https://www.microsoft.com' /tmp/vps-tools-wizbad.out"
check "干跑 Hy2 向导（开跳跃）：有 REDIRECT 规则输出" "grep -qF '30000:39999' /tmp/vps-tools-wizhop.out && grep -qF 'REDIRECT --to-ports 30443' /tmp/vps-tools-wizhop.out"
check "干跑 Hy2 向导（开跳跃）：状态已开且范围默认" "grep -q '^hy2_hop_enabled=1' /tmp/vps-tools-wizhop/state.conf && grep -q '^hy2_hop_range=30000-39999' /tmp/vps-tools-wizhop/state.conf"
check "干跑 Hy2 向导（开跳跃）：客户端链接带 mport" "grep -qF 'mport=30000-39999' /tmp/vps-tools-wizhop/clients/hy2-example.com.txt"
check "干跑 Hy2 向导（组合）：配置带 obfs 段和自定义伪装站" "grep -q '^obfs:' /tmp/vps-tools-wizcombo.out && grep -qF 'url: https://example.org' /tmp/vps-tools-wizcombo.out"
check "干跑 Hy2 向导（组合）：链接同时带 mport 和 obfs" "grep -qF 'mport=30000-39999' /tmp/vps-tools-wizcombo/clients/hy2-example.com.txt && grep -qF 'obfs=salamander' /tmp/vps-tools-wizcombo/clients/hy2-example.com.txt"
check "干跑 Trojan 向导：仍是 6 步且没有 Hy2 三问" "grep -qF '（6 步' /tmp/vps-tools-wiztrojan.out && grep -qF '[6/6] 确认' /tmp/vps-tools-wiztrojan.out && ! grep -qF '是否开启混淆' /tmp/vps-tools-wiztrojan.out && ! grep -qF '伪装站地址' /tmp/vps-tools-wiztrojan.out && ! grep -qF '是否开启端口跳跃' /tmp/vps-tools-wiztrojan.out"
check "干跑 Trojan 向导：确认页摘要不变" "grep -qF '协议：trojan  域名：example.com  端口：10443' /tmp/vps-tools-wiztrojan.out"
check "干跑 Xray 向导：仍是 6 步且没有 Hy2 三问" "grep -qF '（6 步' /tmp/vps-tools-wizxray.out && grep -qF '[6/6] 确认' /tmp/vps-tools-wizxray.out && ! grep -qF '是否开启混淆' /tmp/vps-tools-wizxray.out && ! grep -qF '伪装站地址' /tmp/vps-tools-wizxray.out && ! grep -qF '是否开启端口跳跃' /tmp/vps-tools-wizxray.out"
check "干跑 Xray 向导：确认页摘要不变" "grep -qF '协议：xray  域名：example.com  端口：20443' /tmp/vps-tools-wizxray.out"
# 伪装站校验函数单测（桩 curl 模拟跳转响应，向导与菜单共用同一套校验）
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test
  source lib/core.sh; source lib/hysteria2.sh
  curl() { echo "301 https://www.163.com/"; }
  hy2_masquerade_check https://www.126.com >/dev/null 2>&1 && echo MASQ_CROSS_BAD || echo MASQ_CROSS_OK
  curl() { echo "301 https://example.org/home"; }
  hy2_masquerade_check https://example.org >/dev/null 2>&1 && echo MASQ_SAME_OK || echo MASQ_SAME_BAD
  curl() { echo "200 "; }
  hy2_masquerade_check https://example.org >/dev/null 2>&1 && echo MASQ_200_OK || echo MASQ_200_BAD
) >/tmp/vps-tools-masqcheck.out 2>&1
check "伪装站校验：跨域名跳转被拒" "grep -q MASQ_CROSS_OK /tmp/vps-tools-masqcheck.out"
check "伪装站校验：同域名跳转放行" "grep -q MASQ_SAME_OK /tmp/vps-tools-masqcheck.out"
check "伪装站校验：200 直达放行" "grep -q MASQ_200_OK /tmp/vps-tools-masqcheck.out"

# 16. Hy2 服务端配置结构断言：用 python3 yaml 解析生成结果，验键的落点而不是文本出现
# （文本 grep 验不出层级错位：密码跑到顶层照样能 grep 到、YAML 语法也合法、服务照样能启动，但实际没密码）
# 从向导干跑输出里抽服务端配置块：从第一行 listen: 起，只收 YAML 行（缩进/注释/已知顶层键），遇到 UI 行就停
extract_hy2_cfg() { awk '/^listen: /{p=1} p{ if ($0 ~ /^([ \t]|#)/ || $0 ~ /^(listen|tls|auth|quic|masquerade|obfs):/) print; else exit }' "$1" > "$2"; }
cat > /tmp/yaml-struct-check.py <<'PYEOF'
import sys
import yaml
c = yaml.safe_load(open(sys.argv[1]))
assert isinstance(c, dict), "top level not a mapping"
def getpath(dotted):
    cur = c
    for k in dotted.split("."):
        assert isinstance(cur, dict) and k in cur, "missing " + dotted
        cur = cur[k]
    return cur
args = sys.argv[2:]
i = 0
while i < len(args):
    d = args[i]
    if d == "no_bare_password":
        assert 'password' not in c, "bare top-level password key"
        i += 1
    elif d == "eq":
        dotted, want = args[i + 1], args[i + 2]
        got = getpath(dotted)
        assert str(got) == want, "%s=%r want %r" % (dotted, got, want)
        i += 3
    elif d == "present":
        got = getpath(args[i + 1])
        assert got not in (None, ""), "empty " + args[i + 1]
        i += 2
    elif d == "absent":
        assert args[i + 1] not in c, "unexpected key " + args[i + 1]
        i += 2
    else:
        raise AssertionError("unknown directive " + d)
print("STRUCT_OK")
PYEOF
struct_check() { python3 /tmp/yaml-struct-check.py "$@" 2>/dev/null | grep -q STRUCT_OK; }
extract_hy2_cfg /tmp/vps-tools-wizdef.out /tmp/vps-tools-wizdef.yaml
check "结构断言 向导全默认：auth 密码嵌套、伪装默认、quic 保活、无 obfs、无裸 password" "struct_check /tmp/vps-tools-wizdef.yaml no_bare_password eq auth.password 0000000000000000 eq masquerade.proxy.url https://www.microsoft.com eq quic.maxIdleTimeout 60s absent obfs"
extract_hy2_cfg /tmp/vps-tools-wizobfs.out /tmp/vps-tools-wizobfs.yaml
check "结构断言 向导开混淆：obfs.salamander.password 嵌套且与状态一致" "struct_check /tmp/vps-tools-wizobfs.yaml no_bare_password eq auth.password Str0ngPassword! eq obfs.salamander.password ${WIZ_OBFS_PW}"
extract_hy2_cfg /tmp/vps-tools-wizmasq.out /tmp/vps-tools-wizmasq.yaml
check "结构断言 向导自定义伪装站：masquerade.proxy.url 落点正确、无 obfs" "struct_check /tmp/vps-tools-wizmasq.yaml no_bare_password eq masquerade.proxy.url https://example.org absent obfs present auth.password"
extract_hy2_cfg /tmp/vps-tools-wizhop.out /tmp/vps-tools-wizhop.yaml
check "结构断言 向导开跳跃：服务端配置结构不受跳跃影响" "struct_check /tmp/vps-tools-wizhop.yaml no_bare_password eq masquerade.proxy.url https://www.microsoft.com absent obfs present auth.password"
WIZ_COMBO_PW="$(grep '^hy2_obfs_password=' /tmp/vps-tools-wizcombo/state.conf | cut -d= -f2-)"
extract_hy2_cfg /tmp/vps-tools-wizcombo.out /tmp/vps-tools-wizcombo.yaml
check "结构断言 向导组合：混淆密码嵌套且与状态一致、伪装站自定义" "struct_check /tmp/vps-tools-wizcombo.yaml no_bare_password eq obfs.salamander.password ${WIZ_COMBO_PW} eq masquerade.proxy.url https://example.org eq auth.password Str0ngPassword!"
extract_hy2_cfg /tmp/vps-tools-wizbad.out /tmp/vps-tools-wizbad.yaml
check "结构断言 向导伪装站回退：url 回退默认且结构正确" "struct_check /tmp/vps-tools-wizbad.yaml no_bare_password eq masquerade.proxy.url https://www.microsoft.com present auth.password"
check "结构断言 ensure_quic 补段后：quic 两值落点正确、auth 不受损" "struct_check /tmp/vps-tools-heal/config.yaml no_bare_password eq quic.maxIdleTimeout 60s eq quic.keepAlivePeriod 10s eq auth.password healpass123"
# 改写类路径（obfs_apply 开/关、masquerade_apply）：非干跑真写临时配置（systemctl 打桩），逐份解析
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-hy2struct VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-hy2struct-backup VPS_TOOLS_LOG=/tmp/vps-tools-hy2struct.log
  rm -rf /tmp/vps-tools-hy2struct /tmp/vps-tools-hy2struct-backup; mkdir -p /tmp/vps-tools-hy2struct/certs
  source lib/core.sh; source lib/hysteria2.sh
  HY2_CONFIG=/tmp/vps-tools-hy2struct/config.yaml
  systemctl() { return 0; }
  cat > "$HY2_CONFIG" <<'YAML'
listen: :30443
tls:
  cert: /tmp/vps-tools-hy2struct/certs/example.com.crt
  key: /tmp/vps-tools-hy2struct/certs/example.com.key
auth:
  type: password
  password: 'basepw123'
masquerade:
  type: proxy
  proxy:
    url: https://www.microsoft.com
    rewriteHost: true
YAML
  hy2_obfs_apply on structobfspw123
  cp "$HY2_CONFIG" /tmp/vps-tools-hy2struct/after-on.yaml
  hy2_masquerade_apply https://example.net
  cp "$HY2_CONFIG" /tmp/vps-tools-hy2struct/after-masq.yaml
  hy2_obfs_apply off
  cp "$HY2_CONFIG" /tmp/vps-tools-hy2struct/after-off.yaml
  cat > /tmp/vps-tools-hy2struct/broken.yaml <<'YAML'
listen: :30443
auth:
  type: password
password: 'brokentoppw456'
YAML
  hy2_config_structure_ok /tmp/vps-tools-hy2struct/broken.yaml 0 && echo STRUCT_GUARD_BAD || echo STRUCT_GUARD_OK
  hy2_config_structure_ok /tmp/vps-tools-hy2struct/after-on.yaml 1 && echo STRUCT_GUARD_ON_OK || echo STRUCT_GUARD_ON_BAD
) >/tmp/vps-tools-hy2struct.out 2>&1
check "结构断言 obfs_apply 开：salamander 密码嵌套、auth 不受损" "struct_check /tmp/vps-tools-hy2struct/after-on.yaml no_bare_password eq obfs.salamander.password structobfspw123 eq auth.password basepw123"
check "结构断言 masquerade_apply：只动 url、auth/obfs 不受损" "struct_check /tmp/vps-tools-hy2struct/after-masq.yaml no_bare_password eq masquerade.proxy.url https://example.net eq obfs.salamander.password structobfspw123"
check "结构断言 obfs_apply 关：obfs 段干净移除、auth 与伪装站还在" "struct_check /tmp/vps-tools-hy2struct/after-off.yaml no_bare_password absent obfs eq auth.password basepw123 eq masquerade.proxy.url https://example.net"
check "结构自检函数：顶层裸 password 的坏配置被拒" "grep -q STRUCT_GUARD_OK /tmp/vps-tools-hy2struct.out"
check "结构自检函数：正确配置在要求混淆时放行" "grep -q STRUCT_GUARD_ON_OK /tmp/vps-tools-hy2struct.out"

# 17. Hy2 监听绑主网卡地址根治：WARP 策略路由下通配 listen 的回包源地址被选成 WARP 接口地址、从 WARP 出口走，公网握手永远超时（sj1 实锤）
check "Hy2 模板 listen 走绑定变量不再写死通配" "grep -q 'listen: \${listen_bind}' lib/hysteria2.sh && ! grep -q '^listen: :' lib/hysteria2.sh"
# 地址检测打桩：ip route get 的 src 优先 / ip 失败回退 hostname -I / 全失败回空
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test
  source lib/core.sh; source lib/hysteria2.sh
  ip() { echo "1.1.1.1 via 10.0.0.1 dev ens3 src 10.0.0.173 uid 0"; echo "    cache"; }
  echo "ADDR_ROUTE=$(hy2_listen_addr)"
  ip() { return 1; }
  hostname() { echo "192.168.1.5 fd00::1"; }
  echo "ADDR_HOSTNAME=$(hy2_listen_addr)"
  hostname() { echo "fd00::1"; }
  echo "ADDR_NONE=[$(hy2_listen_addr)]"
) >/tmp/vps-tools-listenaddr.out 2>&1
check "监听地址检测：优先 ip route get 的 src" "grep -q '^ADDR_ROUTE=10.0.0.173$' /tmp/vps-tools-listenaddr.out"
check "监听地址检测：ip 失败回退 hostname -I 第一个 IPv4" "grep -q '^ADDR_HOSTNAME=192.168.1.5$' /tmp/vps-tools-listenaddr.out"
check "监听地址检测：全失败回空（回退通配不中断）" "grep -q '^ADDR_NONE=\[\]$' /tmp/vps-tools-listenaddr.out"
# 干跑安装生成：桩 ip 定住检测结果，断言 listen 是绑定形式；检测全失败时回退通配且安装不失败
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-listeninst
  rm -rf /tmp/vps-tools-listeninst
  source lib/core.sh; source lib/hysteria2.sh
  detect_os_arch
  ip() { echo "1.1.1.1 via 10.0.0.1 dev ens3 src 10.0.0.173 uid 0"; }
  hy2_install example.com testpw 30443
) >/tmp/vps-tools-listeninst.out 2>&1
check "干跑安装生成配置 listen 绑主网卡地址" "grep -q '^listen: 10.0.0.173:30443$' /tmp/vps-tools-listeninst.out"
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-listenfb
  rm -rf /tmp/vps-tools-listenfb
  source lib/core.sh; source lib/hysteria2.sh
  detect_os_arch
  ip() { return 1; }
  hostname() { echo "fd00::1"; }
  hy2_install example.com testpw 30443
) >/tmp/vps-tools-listenfb.out 2>&1
check "检测不到地址时安装回退通配 listen 不失败" "grep -q '^listen: :30443$' /tmp/vps-tools-listenfb.out"
# 存量自愈：通配 listen 被改绑、只动 listen 一行、改前留备份、服务在跑触发重启（ip/systemctl 打桩）
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-listenheal VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-listenheal-backup VPS_TOOLS_LOG=/tmp/vps-tools-listenheal.log
  rm -rf /tmp/vps-tools-listenheal /tmp/vps-tools-listenheal-backup; mkdir -p /tmp/vps-tools-listenheal/certs
  source lib/core.sh; source lib/hysteria2.sh
  HY2_CONFIG=/tmp/vps-tools-listenheal/config.yaml
  ip() { echo "1.1.1.1 via 10.0.0.1 dev ens3 src 10.0.0.173 uid 0"; }
  systemctl() { echo "SYSTEMCTL $*" >> /tmp/vps-tools-listenheal/systemctl.log; return 0; }
  cat > "$HY2_CONFIG" <<'YAML'
listen: :30443
tls:
  cert: /tmp/vps-tools-listenheal/certs/example.com.crt
  key: /tmp/vps-tools-listenheal/certs/example.com.key
auth:
  type: password
  password: 'healpw123'
masquerade:
  type: proxy
  proxy:
    url: https://www.microsoft.com
    rewriteHost: true
YAML
  sed 's/^listen: :30443/listen: 10.0.0.173:30443/' "$HY2_CONFIG" > /tmp/vps-tools-listenheal/expected.yaml
  hy2_heal_state
) >/tmp/vps-tools-listenheal.out 2>&1
check "自愈改写 listen 为绑定形式" "grep -q '^listen: 10.0.0.173:30443$' /tmp/vps-tools-listenheal/config.yaml"
check "自愈改写只动 listen 行（其余逐字不变）" "diff -q /tmp/vps-tools-listenheal/expected.yaml /tmp/vps-tools-listenheal/config.yaml >/dev/null"
check "自愈改写前留了备份" "ls /tmp/vps-tools-listenheal-backup/hy2-listen/*config.yaml >/dev/null 2>&1"
check "自愈改写后服务在跑已重启" "grep -q 'SYSTEMCTL restart hysteria-server' /tmp/vps-tools-listenheal/systemctl.log"
# 自愈跳过：检测不到地址不改、已是绑定形式不改
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-listenskip VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-listenskip-backup
  rm -rf /tmp/vps-tools-listenskip /tmp/vps-tools-listenskip-backup; mkdir -p /tmp/vps-tools-listenskip/certs
  source lib/core.sh; source lib/hysteria2.sh
  HY2_CONFIG=/tmp/vps-tools-listenskip/config.yaml
  systemctl() { return 0; }
  cat > "$HY2_CONFIG" <<'YAML'
listen: :30443
tls:
  cert: /tmp/vps-tools-listenskip/certs/example.com.crt
  key: /tmp/vps-tools-listenskip/certs/example.com.key
auth:
  type: password
  password: 'skippw123'
YAML
  cp "$HY2_CONFIG" /tmp/vps-tools-listenskip/orig.yaml
  ip() { return 1; }
  hostname() { echo "fd00::1"; }
  hy2_heal_state
  diff -q /tmp/vps-tools-listenskip/orig.yaml "$HY2_CONFIG" >/dev/null && echo SKIP_NOADDR_OK || echo SKIP_NOADDR_BAD
  ip() { echo "1.1.1.1 via 10.0.0.1 dev ens3 src 10.0.0.173 uid 0"; }
  sed -i 's/^listen: :30443/listen: 192.168.9.9:30443/' "$HY2_CONFIG"
  cp "$HY2_CONFIG" /tmp/vps-tools-listenskip/bound.yaml
  hy2_heal_state
  diff -q /tmp/vps-tools-listenskip/bound.yaml "$HY2_CONFIG" >/dev/null && echo SKIP_BOUND_OK || echo SKIP_BOUND_BAD
) >/tmp/vps-tools-listenskip.out 2>&1
check "自愈跳过：检测不到地址不改配置" "grep -q SKIP_NOADDR_OK /tmp/vps-tools-listenskip.out"
check "自愈跳过：已是绑定形式不改配置" "grep -q SKIP_BOUND_OK /tmp/vps-tools-listenskip.out"
# 改写类路径顺带规范化：masquerade_apply / obfs_apply 重写配置时把通配 listen 改绑（ip/systemctl 打桩）
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-listenapply VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-listenapply-backup VPS_TOOLS_LOG=/tmp/vps-tools-listenapply.log
  rm -rf /tmp/vps-tools-listenapply /tmp/vps-tools-listenapply-backup; mkdir -p /tmp/vps-tools-listenapply/certs
  source lib/core.sh; source lib/hysteria2.sh
  HY2_CONFIG=/tmp/vps-tools-listenapply/config.yaml
  ip() { echo "1.1.1.1 via 10.0.0.1 dev ens3 src 10.0.0.173 uid 0"; }
  systemctl() { return 0; }
  cat > "$HY2_CONFIG" <<'YAML'
listen: :30443
tls:
  cert: /tmp/vps-tools-listenapply/certs/example.com.crt
  key: /tmp/vps-tools-listenapply/certs/example.com.key
auth:
  type: password
  password: 'applypw123'
masquerade:
  type: proxy
  proxy:
    url: https://www.microsoft.com
    rewriteHost: true
YAML
  hy2_masquerade_apply https://example.net
  grep -q '^listen: 10.0.0.173:30443$' "$HY2_CONFIG" && echo APPLY_MASQ_BOUND_OK || echo APPLY_MASQ_BOUND_BAD
  sed -i 's/^listen: 10.0.0.173:30443/listen: :30443/' "$HY2_CONFIG"
  hy2_obfs_apply on applyobfspw123
  grep -q '^listen: 10.0.0.173:30443$' "$HY2_CONFIG" && echo APPLY_OBFS_BOUND_OK || echo APPLY_OBFS_BOUND_BAD
) >/tmp/vps-tools-listenapply.out 2>&1
check "masquerade_apply 重写时通配 listen 改绑" "grep -q APPLY_MASQ_BOUND_OK /tmp/vps-tools-listenapply.out"
check "obfs_apply 重写时通配 listen 改绑" "grep -q APPLY_OBFS_BOUND_OK /tmp/vps-tools-listenapply.out"

# 18. trojan-x：Xray 内置 Trojan 入站（与 REALITY 同进程共存、真 TLS、tag trojan-x-in 预留路由）
check "trojan-x 默认端口与 tag 常量" "grep -q 'TROJANX_DEFAULT_PORT=\"10443\"' lib/xray.sh && grep -q 'TROJANX_TAG=\"trojan-x-in\"' lib/xray.sh"
check "trojan-x 函数齐全" "grep -q '^trojanx_inbound_json()' lib/xray.sh && grep -q '^trojanx_config_structure_ok()' lib/xray.sh && grep -q '^trojanx_heal_state()' lib/xray.sh && grep -q '^trojanx_apply()' lib/xray.sh && grep -q '^trojanx_client_config()' lib/xray.sh && grep -q '^trojanx_manage_menu()' lib/xray.sh"
check "Xray 管理菜单有 trojan-x 子项" "grep -q 'echo \"10) trojan-x 管理（Xray 内置 Trojan 入站）\"' lib/xray.sh && grep -q '10) trojanx_manage_menu' lib/xray.sh"
check "向导 Xray 有 trojan-x 一问且确认页有状态行" "grep -q '是否同时开启 trojan-x' vps-tools.sh && grep -q 'trojan-x：' vps-tools.sh"
check "trojan-x 节点名走 node_name Trojan" "grep -q 'node_name Trojan' lib/xray.sh"
check "改域名重生成带上 trojan-x" "grep -q 'trojanx_client_config' lib/backup.sh"
tx_inspect() { # tx_inspect <config.json> <输出文件>：解析 Xray 配置，打印 trojan-x-in 入站的关键字段（验落点不验文本）
  python3 - "$1" > "$2" <<'TXPYEOF'
import json, sys
cfg = json.load(open(sys.argv[1]))
ibs = cfg.get("inbounds") or []
print("IB_COUNT=" + str(len(ibs)))
tx = [i for i in ibs if i.get("tag") == "trojan-x-in"]
print("TX_COUNT=" + str(len(tx)))
vl = [i for i in ibs if i.get("protocol") == "vless"]
if vl:
    rs = (vl[0].get("streamSettings") or {}).get("realitySettings") or {}
    print("VLESS_PRIV=" + str(rs.get("privateKey")))
if tx:
    ib = tx[0]
    print("TX_PROTO=" + str(ib.get("protocol")))
    print("TX_PORT=" + str(ib.get("port")))
    cl = (ib.get("settings") or {}).get("clients") or [{}]
    print("TX_PW=" + str(cl[0].get("password")))
    fb = (ib.get("settings") or {}).get("fallbacks") or []
    print("TX_FB=" + (str(fb[0].get("dest")) if fb else ""))
    certs = ((ib.get("streamSettings") or {}).get("tlsSettings") or {}).get("certificates") or [{}]
    print("TX_CERT=" + str(certs[0].get("certificateFile")))
    print("TX_KEY=" + str(certs[0].get("keyFile")))
TXPYEOF
}
# 向导默认关：trojanx 确认答 n，配置里不许有 trojan 入站、状态记 0、不生成 trojanx 链接文件
wiz_run wiztxoff xray $'example.com\n\nn\ny\n'
tx_inspect /tmp/xray-config.json /tmp/vps-tools-wiztxoff.inspect
check "干跑 Xray 向导（trojan-x 默认关）：确认页显示关" "grep -qF 'trojan-x：关' /tmp/vps-tools-wiztxoff.out"
check "干跑 Xray 向导（trojan-x 默认关）：状态记 trojanx_enabled=0" "grep -q '^trojanx_enabled=0' /tmp/vps-tools-wiztxoff/state.conf"
check "干跑 Xray 向导（trojan-x 默认关）：配置只有 REALITY 一个入站" "grep -q '^IB_COUNT=1$' /tmp/vps-tools-wiztxoff.inspect && grep -q '^TX_COUNT=0$' /tmp/vps-tools-wiztxoff.inspect"
check "干跑 Xray 向导（trojan-x 默认关）：不生成 trojanx 链接文件" "! ls /tmp/vps-tools-wiztxoff/clients/trojanx-*.txt >/dev/null 2>&1"
# 向导开启：密码/端口/证书路径/tag/回落全落点正确（80 桩在听 -> 回落 127.0.0.1:80），链接与状态一致
wiz_run wiztxon xray $'example.com\n\ny\nTr0janXpass!\n\ny\n'
tx_inspect /tmp/xray-config.json /tmp/vps-tools-wiztxon.inspect
check "干跑 Xray 向导（开 trojan-x）：确认页显示开和端口" "grep -qF 'trojan-x：开（Trojan 入站，端口 10443' /tmp/vps-tools-wiztxon.out"
check "干跑 Xray 向导（开 trojan-x）：状态三件套齐全" "grep -q '^trojanx_enabled=1' /tmp/vps-tools-wiztxon/state.conf && grep -q '^trojanx_port=10443' /tmp/vps-tools-wiztxon/state.conf && grep -q '^trojanx_password=Tr0janXpass!' /tmp/vps-tools-wiztxon/state.conf"
check "干跑 Xray 向导（开 trojan-x）：配置两个入站且 trojan 入站落点正确" "grep -q '^IB_COUNT=2$' /tmp/vps-tools-wiztxon.inspect && grep -q '^TX_PROTO=trojan$' /tmp/vps-tools-wiztxon.inspect && grep -q '^TX_PORT=10443$' /tmp/vps-tools-wiztxon.inspect && grep -q '^TX_PW=Tr0janXpass!$' /tmp/vps-tools-wiztxon.inspect"
check "干跑 Xray 向导（开 trojan-x）：证书路径指向 certs 目录" "grep -q '^TX_CERT=/tmp/vps-tools-wiztxon/certs/example.com.crt$' /tmp/vps-tools-wiztxon.inspect && grep -q '^TX_KEY=/tmp/vps-tools-wiztxon/certs/example.com.key$' /tmp/vps-tools-wiztxon.inspect"
check "干跑 Xray 向导（开 trojan-x）：80 在听时回落 127.0.0.1:80 且状态已记" "grep -q '^TX_FB=127.0.0.1:80$' /tmp/vps-tools-wiztxon.inspect && grep -q '^trojanx_fallback=127.0.0.1:80' /tmp/vps-tools-wiztxon/state.conf"
check "干跑 Xray 向导（开 trojan-x）：链接文件内容正确" "grep -qxF 'trojan://Tr0janXpass!@example.com:10443?sni=example.com#Trojan-example.com' /tmp/vps-tools-wiztxon/clients/trojanx-example.com.txt"
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-wiztxon
  source lib/core.sh; source lib/xray.sh
  trojanx_config_structure_ok /tmp/xray-config.json 1 && echo TX_STRUCT_OK || echo TX_STRUCT_BAD
  trojanx_config_structure_ok /tmp/xray-config.json 0 && echo TX_STRUCT_OFF_BAD || echo TX_STRUCT_OFF_OK
) >/tmp/vps-tools-txstruct.out 2>&1
check "结构自检：开 trojan-x 的配置在期望开时放行" "grep -q TX_STRUCT_OK /tmp/vps-tools-txstruct.out"
check "结构自检：同一配置在期望关时被拒" "grep -q TX_STRUCT_OFF_OK /tmp/vps-tools-txstruct.out"
# 密码特殊字符：含双引号/反斜杠/$/! 的密码经 xray_install 生成 JSON 后往返无损（手拼必坏，靠 json 转义）
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-txchars VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-txchars-backup
  rm -rf /tmp/vps-tools-txchars; mkdir -p /tmp/vps-tools-txchars
  source lib/core.sh; source lib/xray.sh
  detect_os_arch
  xray_install example.com 20443 1 'p"ss\w0rd$!' 10443
  tx_inspect /tmp/xray-config.json /tmp/vps-tools-txchars.inspect
  grep -qxF 'TX_PW=p"ss\w0rd$!' /tmp/vps-tools-txchars.inspect && echo TXCHARS_OK || echo TXCHARS_BAD
) >/tmp/vps-tools-txchars.out 2>&1
check "特殊字符密码：JSON 里往返无损" "grep -q TXCHARS_OK /tmp/vps-tools-txchars.out"
check "特殊字符密码：state 原样保存" "grep -qxF 'trojanx_password=p\"ss\w0rd\$!' /tmp/vps-tools-txchars/state.conf"
# 入站片段单测：含单引号+双引号的密码拼进数组后仍是合法 JSON 且密码无损
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-test
  source lib/core.sh; source lib/xray.sh
  frag="$(trojanx_inbound_json 10443 "$(printf "a'b\"c")" example.com "127.0.0.1:80")"
  printf '{"inbounds": [%s]}' "$frag" > /tmp/vps-tools-txfrag.json
  python3 -c "
import json
ib = json.load(open('/tmp/vps-tools-txfrag.json'))['inbounds'][0]
print('FRAG_PW=' + ib['settings']['clients'][0]['password'])
print('FRAG_TAG=' + ib['tag'])
" | grep -qxF "FRAG_PW=a'b\"c" && echo FRAG_PW_OK || echo FRAG_PW_BAD
  grep -q '^FRAG_TAG=trojan-x-in$' <<< "$(python3 -c "
import json
ib = json.load(open('/tmp/vps-tools-txfrag.json'))['inbounds'][0]
print('FRAG_TAG=' + ib['tag'])
")" && echo FRAG_TAG_OK || echo FRAG_TAG_BAD
) >/tmp/vps-tools-txfrag.out 2>&1
check "入站片段：单/双引号密码往返无损" "grep -q FRAG_PW_OK /tmp/vps-tools-txfrag.out"
check "入站片段：tag 是 trojan-x-in" "grep -q FRAG_TAG_OK /tmp/vps-tools-txfrag.out"
# 状态自愈：config 有 trojan 入站、state 全空 -> 回读开关/端口/密码/域名/回落；已有值不覆盖；config 没有 -> 记 0
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-txheal VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-txheal-backup
  rm -rf /tmp/vps-tools-txheal /tmp/vps-tools-txheal-backup; mkdir -p /tmp/vps-tools-txheal
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-txheal/config.json
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    { "port": 20443, "protocol": "vless",
      "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
      "streamSettings": { "network": "tcp", "security": "reality",
        "realitySettings": { "show": false, "dest": "www.microsoft.com:443", "xver": 0, "serverNames": ["www.microsoft.com"], "privateKey": "dummypriv", "shortIds": ["abcd1234abcd1234"] } } },
    { "tag": "trojan-x-in", "port": 10443, "protocol": "trojan",
      "settings": { "clients": [{ "password": "healpw123" }], "fallbacks": [{ "dest": "127.0.0.1:80", "xver": 0 }] },
      "streamSettings": { "network": "tcp", "security": "tls",
        "tlsSettings": { "certificates": [{ "certificateFile": "/tmp/vps-tools-txheal/certs/example.com.crt", "keyFile": "/tmp/vps-tools-txheal/certs/example.com.key" }], "alpn": ["http/1.1"] } } }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" }, { "protocol": "blackhole", "tag": "blocked" } ]
}
JSON
  trojanx_heal_state
  echo "HEAL_EN=$(get_state trojanx_enabled)"
  echo "HEAL_PORT=$(get_state trojanx_port)"
  echo "HEAL_PW=$(get_state trojanx_password)"
  echo "HEAL_DOMAIN=$(get_state trojanx_domain)"
  echo "HEAL_FB=$(get_state trojanx_fallback)"
  set_state trojanx_port 31002
  trojanx_heal_state
  echo "HEAL_PORT_KEEP=$(get_state trojanx_port)"
) >/tmp/vps-tools-txheal.out 2>&1
check "trojan-x 自愈回读开关" "grep -q '^HEAL_EN=1$' /tmp/vps-tools-txheal.out"
check "trojan-x 自愈回读端口/密码" "grep -q '^HEAL_PORT=10443$' /tmp/vps-tools-txheal.out && grep -q '^HEAL_PW=healpw123$' /tmp/vps-tools-txheal.out"
check "trojan-x 自愈回读域名（证书文件名）/回落" "grep -q '^HEAL_DOMAIN=example.com$' /tmp/vps-tools-txheal.out && grep -q '^HEAL_FB=127.0.0.1:80$' /tmp/vps-tools-txheal.out"
check "trojan-x 自愈不覆盖已有值" "grep -q '^HEAL_PORT_KEEP=31002$' /tmp/vps-tools-txheal.out"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-txheal2 VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-txheal2-backup
  rm -rf /tmp/vps-tools-txheal2 /tmp/vps-tools-txheal2-backup; mkdir -p /tmp/vps-tools-txheal2
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-txheal2/config.json
  cat > "$XRAY_CONFIG" <<'JSON'
{ "inbounds": [ { "port": 20443, "protocol": "vless", "settings": { "clients": [], "decryption": "none" }, "streamSettings": { "network": "tcp", "security": "reality", "realitySettings": { "serverNames": ["www.microsoft.com"], "privateKey": "dummypriv", "shortIds": ["abcd1234abcd1234"] } } } ], "outbounds": [] }
JSON
  trojanx_heal_state
  echo "HEAL2_EN=$(get_state trojanx_enabled)"
) >/tmp/vps-tools-txheal2.out 2>&1
check "trojan-x 自愈：config 无 trojan 入站时记 0" "grep -q '^HEAL2_EN=0$' /tmp/vps-tools-txheal2.out"
# apply 开/关（非干跑真写临时配置，systemctl 打桩）：开时入站按 state 重建、REALITY 原样；关时入站消失；改动前留备份、在跑触发重启
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-txapply VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-txapply-backup VPS_TOOLS_LOG=/tmp/vps-tools-txapply.log
  rm -rf /tmp/vps-tools-txapply /tmp/vps-tools-txapply-backup; mkdir -p /tmp/vps-tools-txapply
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-txapply/config.json
  systemctl() { echo "SYSTEMCTL $*" >> /tmp/vps-tools-txapply/systemctl.log; return 0; }
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    { "port": 20443, "protocol": "vless",
      "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
      "streamSettings": { "network": "tcp", "security": "reality",
        "realitySettings": { "show": false, "dest": "www.microsoft.com:443", "xver": 0, "serverNames": ["www.microsoft.com"], "privateKey": "dummypriv", "shortIds": ["abcd1234abcd1234"] } } }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" }, { "protocol": "blackhole", "tag": "blocked" } ]
}
JSON
  set_state xray_sni www.microsoft.com; set_state xray_short_id abcd1234abcd1234
  set_state trojanx_enabled 1; set_state trojanx_port 10443; set_state trojanx_password newpw456; set_state trojanx_domain example.com; set_state trojanx_fallback 127.0.0.1:80
  trojanx_apply on
  tx_inspect "$XRAY_CONFIG" /tmp/vps-tools-txapply-on.inspect
  trojanx_apply off
  tx_inspect "$XRAY_CONFIG" /tmp/vps-tools-txapply-off.inspect
) >/tmp/vps-tools-txapply.out 2>&1
check "apply 开：入站按 state 重建（新密码/端口/回落）" "grep -q '^TX_PW=newpw456$' /tmp/vps-tools-txapply-on.inspect && grep -q '^TX_PORT=10443$' /tmp/vps-tools-txapply-on.inspect && grep -q '^TX_FB=127.0.0.1:80$' /tmp/vps-tools-txapply-on.inspect"
check "apply 开：REALITY 入站原样保留" "grep -q '^VLESS_PRIV=dummypriv$' /tmp/vps-tools-txapply-on.inspect && grep -q '^IB_COUNT=2$' /tmp/vps-tools-txapply-on.inspect"
check "apply 关：trojan 入站消失、REALITY 还在" "grep -q '^TX_COUNT=0$' /tmp/vps-tools-txapply-off.inspect && grep -q '^IB_COUNT=1$' /tmp/vps-tools-txapply-off.inspect && grep -q '^VLESS_PRIV=dummypriv$' /tmp/vps-tools-txapply-off.inspect"
check "apply 改动前留备份且在跑已重启" "ls /tmp/vps-tools-txapply-backup/xray-trojanx/*config.json >/dev/null 2>&1 && grep -q 'SYSTEMCTL restart xray.service' /tmp/vps-tools-txapply/systemctl.log"
# 结构自检守卫：trojan 入站密码为空的坏配置被拒
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-txguard
  rm -rf /tmp/vps-tools-txguard; mkdir -p /tmp/vps-tools-txguard
  source lib/core.sh; source lib/xray.sh
  cat > /tmp/vps-tools-txguard/broken.json <<'JSON'
{ "inbounds": [ { "tag": "trojan-x-in", "port": 10443, "protocol": "trojan", "settings": { "clients": [{ "password": "" }] }, "streamSettings": { "network": "tcp", "security": "tls", "tlsSettings": { "certificates": [{ "certificateFile": "/x/example.com.crt", "keyFile": "/x/example.com.key" }] } } } ] }
JSON
  trojanx_config_structure_ok /tmp/vps-tools-txguard/broken.json 1 && echo GUARD_BAD || echo GUARD_OK
) >/tmp/vps-tools-txguard.out 2>&1
check "结构自检：trojan 入站密码为空被拒" "grep -q GUARD_OK /tmp/vps-tools-txguard.out"
# 菜单流：开启（桩证书+桩 systemctl）-> 链接生成 -> 关闭后入站消失且链接文件删掉
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-txflow VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-txflow-backup VPS_TOOLS_LOG=/tmp/vps-tools-txflow.log
  rm -rf /tmp/vps-tools-txflow /tmp/vps-tools-txflow-backup; mkdir -p /tmp/vps-tools-txflow/certs
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-txflow/config.json
  XRAY_BIN=/tmp/vps-tools-txflow/xray-bin; printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"
  systemctl() { return 0; }
  touch /tmp/vps-tools-txflow/certs/example.com.crt /tmp/vps-tools-txflow/certs/example.com.key
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    { "port": 20443, "protocol": "vless",
      "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
      "streamSettings": { "network": "tcp", "security": "reality",
        "realitySettings": { "show": false, "dest": "www.microsoft.com:443", "xver": 0, "serverNames": ["www.microsoft.com"], "privateKey": "dummypriv", "shortIds": ["abcd1234abcd1234"] } } }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" }, { "protocol": "blackhole", "tag": "blocked" } ]
}
JSON
  set_state domain example.com; set_state xray_sni www.microsoft.com; set_state xray_short_id abcd1234abcd1234; set_state xray_port 20443
  printf '\nFlowPw123456\n' | trojanx_enable >/dev/null 2>&1
  echo "FLOW_EN=$(get_state trojanx_enabled)"
  tx_inspect "$XRAY_CONFIG" /tmp/vps-tools-txflow-on.inspect
  ls /tmp/vps-tools-txflow/clients/trojanx-example.com.txt >/dev/null 2>&1 && echo FLOW_LINK_OK || echo FLOW_LINK_BAD
  printf 'y\n' | trojanx_disable >/dev/null 2>&1
  echo "FLOW_OFF_EN=$(get_state trojanx_enabled)"
  tx_inspect "$XRAY_CONFIG" /tmp/vps-tools-txflow-off.inspect
  ls /tmp/vps-tools-txflow/clients/trojanx-example.com.txt >/dev/null 2>&1 && echo FLOW_LINK_DEL_BAD || echo FLOW_LINK_DEL_OK
) >/tmp/vps-tools-txflow.out 2>&1
check "菜单流开启：状态记 1 且入站密码落点正确" "grep -q '^FLOW_EN=1$' /tmp/vps-tools-txflow.out && grep -q '^TX_PW=FlowPw123456$' /tmp/vps-tools-txflow-on.inspect"
check "菜单流开启：链接文件已生成" "grep -q FLOW_LINK_OK /tmp/vps-tools-txflow.out"
check "菜单流关闭：状态记 0、入站消失、链接文件删掉" "grep -q '^FLOW_OFF_EN=0$' /tmp/vps-tools-txflow.out && grep -q '^TX_COUNT=0$' /tmp/vps-tools-txflow-off.inspect && grep -q FLOW_LINK_DEL_OK /tmp/vps-tools-txflow.out"
# 未开启/缺密码时拒绝生成链接
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-txnone VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-txnone-backup
  rm -rf /tmp/vps-tools-txnone /tmp/vps-tools-txnone-backup; mkdir -p /tmp/vps-tools-txnone
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-txnone/config.json
  set_state trojanx_enabled 1; set_state trojanx_domain example.com; set_state trojanx_port 10443
  trojanx_client_config "" "" ""
) >/tmp/vps-tools-txnone.out 2>&1
check "缺密码时拒绝生成 trojan-x 链接" "grep -q '已拒绝生成' /tmp/vps-tools-txnone.out && grep -q '密码' /tmp/vps-tools-txnone.out && ! ls /tmp/vps-tools-txnone/clients/trojanx-*.txt >/dev/null 2>&1"

# 19. VPNGate 住宅网关（第一步：守护进程本体 + 脚本集成）：拉取只走 HTTPS 验签、.ovpn 先剥危险指令、只留住宅、SOCKS 只绑回环
check "vpngate.py 语法" "python3 -c \"import py_compile; py_compile.compile('lib/vpngate.py', cfile='/tmp/vpngate-test.pyc', doraise=True)\""
check "守护进程拉节点只走 HTTPS 且无不验签降级" "grep -q 'API_URL = \"https://www.vpngate.net/api/iphone/\"' lib/vpngate.py && grep -q 'create_default_context' lib/vpngate.py && ! grep -q 'CERT_NONE\|_create_unverified_context\|verify=False' lib/vpngate.py"
check "守护进程 SOCKS 只绑 127.0.0.1 且出站绑设备" "grep -q 'bind((\"127.0.0.1\", port))' lib/vpngate.py && grep -q 'SO_BINDTODEVICE' lib/vpngate.py"
check "守护进程 SOCKS 域名路径不用 AF_UNSPEC 建 socket" "! grep -q 'AF_UNSPEC' lib/vpngate.py"
check "网关默认端口 17928 两处一致" "grep -q 'DEFAULT_PORT = 17928' lib/vpngate.py && grep -q 'VPNGATE_DEFAULT_PORT=\"17928\"' lib/vpngate.sh"
check "vpngate 函数齐全" "grep -q '^vpngate_install()' lib/vpngate.sh && grep -q '^vpngate_uninstall()' lib/vpngate.sh && grep -q '^vpngate_manage_menu()' lib/vpngate.sh && grep -q '^vpngate_write_settings()' lib/vpngate.sh"
check "菜单与子命令入口齐全" "grep -q 'source \"\$SCRIPT_DIR/lib/vpngate.sh\"' vps-tools.sh && grep -q '安装 VPNGate 住宅网关' vps-tools.sh && grep -q '管理 VPNGate 网关' vps-tools.sh && grep -q 'vpngate) vpngate_manage_menu' vps-tools.sh"
check "systemd 单元名 vpngate-gw" "grep -q 'VPNGATE_SERVICE=\"vpngate-gw\"' lib/vpngate.sh"
# 守护进程纯函数单测：.ovpn 过滤 / 列表解析 / 住宅筛选 / 国家过滤 / 设置解析（fixture 数据，不联网）
cat > /tmp/vpngate-unit.py <<'PYEOF'
import base64, importlib.util, json, os, tempfile
spec = importlib.util.spec_from_file_location("vpngate", "lib/vpngate.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
raw = "\n".join([
    "client", "dev tun", "proto udp", "remote 203.0.113.1 1194",
    "cipher AES-128-GCM",
    "up /etc/openvpn/up.sh", "down /etc/openvpn/down.sh",
    "plugin /usr/lib/auth.so", "script-security 2",
    "route-up /tmp/x", "route-pre /tmp/x", "ipchange /tmp/x",
    "client-connect /tmp/x", "client-disconnect /tmp/x",
    "management 127.0.0.1 7505", "learn-address /tmp/x",
    "route 0.0.0.0 0.0.0.0", "redirect-gateway def1", "dhcp-option DNS 8.8.8.8",
    "route-nopull", "auth-nocache",
    "<ca>", "-----BEGIN CERTIFICATE-----", "up-is-block-data", "-----END CERTIFICATE-----", "</ca>",
    "",
])
out = m.sanitize_ovpn(raw)
bad = ["up /etc", "down /etc", "plugin ", "script-security", "route-up", "route-pre",
       "ipchange", "client-connect", "client-disconnect", "management 127",
       "learn-address", "route 0.0.0.0", "redirect-gateway", "dhcp-option"]
assert not any(b in out for b in bad), out
for keep in ["client", "dev tun", "proto udp", "remote 203.0.113.1 1194", "cipher AES-128-GCM", "up-is-block-data"]:
    assert keep in out, keep
assert out.count("route-nopull") == 1 and out.count("auth-nocache") == 1
print("VG_SANITIZE_OK")
assert m.ovpn_remote(out) == ("203.0.113.1", 1194, "udp")
print("VG_REMOTE_OK")
def row(host, ip, score, cc, long_):
    cfg = base64.b64encode(("client\ndev tun\nproto udp\nremote %s 1194\n" % ip).encode()).decode()
    return ",".join([host, ip, str(score), "10", "1000", long_, cc, "1", "100", "1", "1000", "2days", "op", "msg", cfg])
csv_text = "*vpn_servers\n#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions,Uptime,TotalUsers,TotalTraffic,LogType,Operator,Message,OpenVPN_ConfigData_Base64\n" + "\n".join([
    row("jp-a", "198.51.100.1", 50, "JP", "Japan"),
    row("jp-b", "198.51.100.2", 90, "JP", "Japan"),
    row("kr-c", "198.51.100.3", 80, "KR", "Korea"),
    row("us-d", "198.51.100.4", 99, "US", "United States"),
]) + "\n*\n"
nodes = m.parse_vpngate_csv(csv_text)
assert len(nodes) == 4 and nodes[0]["country_code"] == "JP" and nodes[2]["hostname"] == "kr-c"
print("VG_PARSE_OK")
RES = {"proxy": False, "hosting": False}
types = {
    "198.51.100.1": dict(RES),
    "198.51.100.2": {"proxy": False, "hosting": True},
    "198.51.100.3": dict(RES),
    "198.51.100.4": {"proxy": True, "hosting": False},
}
jp = m.filter_nodes(nodes, types, "JP")
assert [n["hostname"] for n in jp] == ["jp-a"]
print("VG_FILTER_JP_OK")
allr = m.filter_nodes(nodes, types, "")
assert [n["hostname"] for n in allr] == ["kr-c", "jp-a"]
print("VG_FILTER_ALL_OK")
assert m.pool_by_country(nodes, types) == {"JP": 1, "KR": 1}
print("VG_POOL_OK")
assert m.is_residential(RES) and not m.is_residential({"proxy": False, "hosting": True}) and not m.is_residential({}) and not m.is_residential(None)
print("VG_RESIDENTIAL_OK")
tmp = tempfile.mkdtemp()
p = os.path.join(tmp, "settings.json")
assert m.load_settings(p) == {"country": "JP", "port": 17928, "enabled": True}
json.dump({"country": "kr"}, open(p, "w"))
s = m.load_settings(p); assert s["country"] == "KR" and s["port"] == 17928 and s["enabled"] is True
json.dump({"country": "", "port": 6101, "enabled": False}, open(p, "w"))
s = m.load_settings(p); assert s["country"] == "" and s["port"] == 6101 and s["enabled"] is False
json.dump({"port": 70000}, open(p, "w"))
assert m.load_settings(p)["port"] == 17928
open(p, "w").write("{not json")
assert m.load_settings(p)["country"] == "JP"
print("VG_SETTINGS_OK")
# --- lookup_types 回归（cc2 真机 bug）：batch 不带 fields 时 ip-api 不返回 proxy/hosting，
# 全部节点被 fail-closed 判成非住宅；且坏条目进缓存后 6 小时内不得当命中 ---
import time as _time
import urllib.request as _ureq
_cap = {}
class _FakeResp:
    def __init__(self, rows): self._rows = rows
    def read(self): return json.dumps(self._rows).encode()
    def __enter__(self): return self
    def __exit__(self, *exc): return False
def _fake_urlopen(req, timeout=0):
    _cap["body"] = req.data
    want = [o["query"] for o in json.loads(req.data.decode())]
    return _FakeResp([{"query": ip, "status": "success", "country": "Japan",
                       "countryCode": "JP", "isp": "isp", "org": "org", "as": "AS0",
                       "mobile": False, "proxy": False, "hosting": False} for ip in want])
m.TYPE_CACHE_PATH = os.path.join(tmp, "ip-types.json")
_real_urlopen = _ureq.urlopen
_ureq.urlopen = _fake_urlopen
try:
    res = m.lookup_types(["203.0.113.9"], {})
    body = json.loads(_cap["body"].decode())
    assert isinstance(body, list) and isinstance(body[0], dict), body
    assert body[0]["query"] == "203.0.113.9", body
    _fields = body[0].get("fields", "")
    assert "proxy" in _fields and "hosting" in _fields, _fields
    assert res["203.0.113.9"]["proxy"] is False and res["203.0.113.9"]["hosting"] is False
    print("VG_LOOKUP_FIELDS_OK")
    _cap.clear()
    bad = {"203.0.113.10": {"ts": _time.time(), "info": {"proxy": None, "hosting": None, "mobile": None}}}
    res = m.lookup_types(["203.0.113.10"], bad)
    assert "body" in _cap, "proxy=None 的坏缓存被当成命中"
    assert res["203.0.113.10"]["proxy"] is False and res["203.0.113.10"]["hosting"] is False
    _cap.clear()
    good = {"203.0.113.11": {"ts": _time.time(), "info": {"proxy": False, "hosting": True}}}
    res = m.lookup_types(["203.0.113.11"], good)
    assert "body" not in _cap, "字段完整的新鲜缓存应直接命中"
    assert res["203.0.113.11"]["hosting"] is True
    print("VG_LOOKUP_CACHE_OK")
finally:
    _ureq.urlopen = _real_urlopen
# --- SOCKS 域名路径回归（cc2 真机 bug 2）：ATYP=0x03 曾把 family 设成未指定地址族，
# 建出的 socket connect 必败、域名目标全部回 0x05；IP 字面量路径不受影响 ---
import socket as _sock
_created = []
_connected = []
class _FakeSock:
    def __init__(self, family, type_):
        _created.append(family)
    def setsockopt(self, *a): pass
    def settimeout(self, *a): pass
    def connect(self, sockaddr): _connected.append(sockaddr)
    def close(self): pass
def _fake_getaddrinfo(host, port, family=0, type=0, *a, **kw):
    return [(_sock.AF_INET, _sock.SOCK_STREAM, 6, "", ("203.0.113.20", port)),
            (_sock.AF_INET6, _sock.SOCK_STREAM, 6, "", ("2001:db8::20", port, 0, 0))]
_srv = m.SocksServer(lambda: "tun0")
_real_socket = _sock.socket
_real_gai = _sock.getaddrinfo
_sock.socket = _FakeSock
_sock.getaddrinfo = _fake_getaddrinfo
try:
    _srv._connect_remote("example.com", 443, 0x03, None, "tun0")
    assert _sock.AF_UNSPEC not in _created, _created
    assert _created[0] == _sock.AF_INET and _connected[0] == ("203.0.113.20", 443), (_created, _connected)
    print("VG_SOCKS_DOMAIN_OK")
    _created.clear(); _connected.clear()
    class _FlakySock(_FakeSock):
        def connect(self, sockaddr):
            if sockaddr[0] == "203.0.113.20":
                raise OSError("refused")
            _connected.append(sockaddr)
    _sock.socket = _FlakySock
    _srv._connect_remote("example.com", 443, 0x03, None, "tun0")
    assert _connected == [("2001:db8::20", 443, 0, 0)], _connected
    print("VG_SOCKS_FALLBACK_OK")
finally:
    _sock.socket = _real_socket
    _sock.getaddrinfo = _real_gai
# --- 漂移冷却误伤回归（cc2 真机 bug 3）：openvpn 被 kill 后 proc 对象还在，
# 旧判活只认对象存在、冷却对一切失败一视同仁，尸体要留满 300 秒才漂移 ---
class _FakeProc:
    def __init__(self, rc): self._rc = rc
    def poll(self): return self._rc
    def terminate(self): pass
    def wait(self, timeout=None): return self._rc
    def kill(self): pass
_t = m.Tunnel()
assert _t.alive() is False
_t.proc = _FakeProc(0)
assert _t.alive() is False
_t.proc = _FakeProc(None)
assert _t.alive() is True
print("VG_TUNNEL_ALIVE_OK")
def _mk_gw():
    g = m.Gateway()
    g.settings = {"country": "JP", "port": 17928, "enabled": True}
    g.last_switch = _time.time()  # 刚切换过：正处在冷却期内
    g.calls = {"ensure": 0, "rebuild": 0}
    def _ensure():
        g.calls["ensure"] += 1
        return True
    g.ensure_tunnel = _ensure
    g.rebuild_candidates = lambda: g.calls.__setitem__("rebuild", g.calls["rebuild"] + 1)
    g.publish_status = lambda: None
    g.tunnel.dev = "tun0"
    g.tunnel.node = {"ip": "203.0.113.30", "country_code": "JP", "hostname": "fake"}
    g.health_fails = 0
    return g
# 冷却期内 proc 已死（确凿死亡）-> 无视冷却立即漂移
_gw = _mk_gw()
_gw.tunnel.proc = _FakeProc(0)
_gw.health_once()
assert _gw.calls["ensure"] == 1 and _gw.calls["rebuild"] == 1, _gw.calls
print("VG_HEALTH_DEAD_OK")
# 冷却期内出口查得到但国家不符（活着但不对）-> 只累加失败数，达阈值也被冷却拦住
_real_check_exit = m.check_exit
m.check_exit = lambda dev: {"ip": "203.0.113.31", "country_code": "KR",
                            "country": "Korea", "isp": "isp", "residential": True}
try:
    _gw2 = _mk_gw()
    _gw2.tunnel.proc = _FakeProc(None)
    _gw2.health_once()
    assert _gw2.health_fails == 1 and _gw2.calls["ensure"] == 0, (_gw2.health_fails, _gw2.calls)
    _gw2.health_fails = m.HEALTH_FAIL_THRESHOLD - 1
    _gw2.health_once()
    assert _gw2.health_fails >= m.HEALTH_FAIL_THRESHOLD and _gw2.calls["ensure"] == 0, (_gw2.health_fails, _gw2.calls)
    print("VG_HEALTH_WRONG_OK")
finally:
    m.check_exit = _real_check_exit
PYEOF
PYTHONDONTWRITEBYTECODE=1 python3 /tmp/vpngate-unit.py >/tmp/vps-tools-vpngate-unit.out 2>&1
check "单测 .ovpn 过滤：危险指令被剥、正常指令与内联块保留、强制两项各一份" "grep -q VG_SANITIZE_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 .ovpn remote 解析" "grep -q VG_REMOTE_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 节点列表解析" "grep -q VG_PARSE_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 国家过滤只留目标国住宅" "grep -q VG_FILTER_JP_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 不限国家时住宅全留且按分排序" "grep -q VG_FILTER_ALL_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 各国住宅池计数" "grep -q VG_POOL_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 住宅判定（缺字段不算住宅）" "grep -q VG_RESIDENTIAL_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 设置解析（默认 17928/部分覆盖/非法回退）" "grep -q VG_SETTINGS_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 类型查询请求体带 fields（含 proxy/hosting）" "grep -q VG_LOOKUP_FIELDS_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 坏缓存（proxy=None）不命中重查、好缓存命中" "grep -q VG_LOOKUP_CACHE_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 SOCKS 域名路径：解析后用具体 family 建连（不用 AF_UNSPEC）" "grep -q VG_SOCKS_DOMAIN_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 SOCKS 域名路径：首个地址失败按序试下一个" "grep -q VG_SOCKS_FALLBACK_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 隧道判活：死进程被识别（不认对象存在）" "grep -q VG_TUNNEL_ALIVE_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 健康检查：确凿死亡冷却期内立即漂移" "grep -q VG_HEALTH_DEAD_OK /tmp/vps-tools-vpngate-unit.out"
check "单测 健康检查：活着但国家不符冷却期内不漂移只累加" "grep -q VG_HEALTH_WRONG_OK /tmp/vps-tools-vpngate-unit.out"
check "主循环判活走 alive() 而非对象存在" "grep -q 'if not self.tunnel.alive():' lib/vpngate.py && ! grep -q 'if not self.tunnel.proc:' lib/vpngate.py"
# 脚本侧干跑：安装写 settings/state、改国家、改端口（DRY_RUN，不碰 systemd 与系统目录）
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-vpngate VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-vpngate-backup VPS_TOOLS_LOG=/tmp/vps-tools-vpngate.log
  rm -rf /tmp/vps-tools-vpngate /tmp/vps-tools-vpngate-backup; mkdir -p /tmp/vps-tools-vpngate
  source lib/core.sh; source lib/vpngate.sh
  vpngate_install
  echo "VG_ST_EN=$(get_state vpngate_enabled)"
  echo "VG_ST_CC=$(get_state vpngate_country)"
  echo "VG_ST_PORT=$(get_state vpngate_port)"
  python3 -c "
import json
d = json.load(open('/tmp/vps-tools-vpngate/vpngate/settings.json'))
print('VG_SET_CC=' + str(d['country'])); print('VG_SET_PORT=' + str(d['port'])); print('VG_SET_EN=' + str(d['enabled']))
"
  vpngate_set_country KR
  python3 -c "
import json
d = json.load(open('/tmp/vps-tools-vpngate/vpngate/settings.json'))
print('VG_SET_CC2=' + str(d['country']))
"
  vpngate_set_country ""
  vpngate_set_port 17929
  python3 -c "
import json
d = json.load(open('/tmp/vps-tools-vpngate/vpngate/settings.json'))
print('VG_SET_PORT2=' + str(d['port']))
"
) >/tmp/vps-tools-vpngate.out 2>&1
check "干跑安装：state 记 enabled/国家/端口" "grep -q '^VG_ST_EN=1$' /tmp/vps-tools-vpngate.out && grep -q '^VG_ST_CC=JP$' /tmp/vps-tools-vpngate.out && grep -q '^VG_ST_PORT=17928$' /tmp/vps-tools-vpngate.out"
check "干跑安装：settings.json 落点正确（JP/17928/启用）" "grep -q '^VG_SET_CC=JP$' /tmp/vps-tools-vpngate.out && grep -q '^VG_SET_PORT=17928$' /tmp/vps-tools-vpngate.out && grep -q '^VG_SET_EN=True$' /tmp/vps-tools-vpngate.out"
check "干跑安装：单元内容指向守护进程且服务名对" "grep -q 'ExecStart=/usr/bin/python3' /tmp/vps-tools-vpngate.out && grep -q 'lib/vpngate.py' /tmp/vps-tools-vpngate.out && grep -q 'enable --now vpngate-gw' /tmp/vps-tools-vpngate.out"
check "干跑改国家：settings 与 state 同步 KR" "grep -q '^VG_SET_CC2=KR$' /tmp/vps-tools-vpngate.out"
check "干跑改端口：settings 更新为新端口" "grep -q '^VG_SET_PORT2=17929$' /tmp/vps-tools-vpngate.out && grep -q '^vpngate_port=17929' /tmp/vps-tools-vpngate/state.conf"
check "干跑 vpngate 子命令：未安装时先提示安装" "printf 'n\n' | VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-vpngate3 bash vps-tools.sh vpngate 2>/dev/null | grep -q '还没安装'"
check "干跑 --help 带 vpngate" "bash vps-tools.sh --help | grep -q vpngate"

# 20. VPNGate 网关第二步（核心接线）：route_all 总开关——开 = 客户端全量经 SOCKS 走住宅出口，关 = 两边配置逐字节不变（回归红线）；逐条规则是 v2、本步不实现
check "接线函数齐全（xray/hy2/vpngate 三侧）" "grep -q '^xray_vpngate_apply()' lib/xray.sh && grep -q '^hy2_vpngate_apply()' lib/hysteria2.sh && grep -q '^vpngate_apply()' lib/vpngate.sh && grep -q '^vpngate_route_all_set()' lib/vpngate.sh"
check "逐条规则已回退干净（无 rules/规则引擎/ACL 表达式映射）" "! grep -q 'rules\.json' lib/vpngate.sh lib/xray.sh lib/hysteria2.sh && ! grep -q 'vpngate_rules_engine' lib/vpngate.sh && ! grep -q 'suffix(' lib/hysteria2.sh && ! grep -q 'vpngate_rules_menu' lib/vpngate.sh"
check "接线不带 sniffing（全量靠入站兜底路由、域名走 SOCKS 远端解析）" "! grep -q '\"sniffing\"' lib/xray.sh"
check "route_all 投影与菜单开关齐全" "grep -q 'route_all' lib/vpngate.sh && grep -q '全部流量走住宅出口' lib/vpngate.sh && grep -q '8) vpngate_route_all_toggle' lib/vpngate.sh"
check "Hy2 接线无直连兜底（隧道断了宁可失败不回落）" "grep -q 'outbound: vpngate' lib/hysteria2.sh && ! grep -q 'outbound: direct' lib/hysteria2.sh"
# 开关存储：settings.json 的 route_all 默认 false、set 写入口同步 state+settings、其他设置改动不丢这个键
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-gw2a VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-gw2a-backup VPS_TOOLS_LOG=/tmp/vps-tools-gw2a.log
  rm -rf /tmp/vps-tools-gw2a /tmp/vps-tools-gw2a-backup; mkdir -p /tmp/vps-tools-gw2a
  source lib/core.sh; source lib/vpngate.sh
  vpngate_write_settings JP 17928 1
  python3 -c "
import json
d = json.load(open('/tmp/vps-tools-gw2a/vpngate/settings.json'))
print('RA_DEFAULT=' + repr(d.get('route_all')))
"
  vpngate_route_all_set 1 >/dev/null
  echo "RA_STATE1=$(get_state vpngate_route_all)"
  python3 -c "
import json
d = json.load(open('/tmp/vps-tools-gw2a/vpngate/settings.json'))
print('RA_SET1=' + repr(d.get('route_all')))
"
  vpngate_set_country KR >/dev/null
  python3 -c "
import json
d = json.load(open('/tmp/vps-tools-gw2a/vpngate/settings.json'))
print('RA_AFTER_CC=' + repr(d.get('route_all')) + '/' + str(d.get('country')))
"
  vpngate_route_all_set 0 >/dev/null
  echo "RA_STATE0=$(get_state vpngate_route_all)"
  python3 -c "
import json
d = json.load(open('/tmp/vps-tools-gw2a/vpngate/settings.json'))
print('RA_SET0=' + repr(d.get('route_all')))
"
) >/tmp/vps-tools-gw2a.out 2>&1
check "route_all 默认 false 落进 settings.json" "grep -q '^RA_DEFAULT=False$' /tmp/vps-tools-gw2a.out"
check "route_all 开：state 与 settings 同步为开" "grep -q '^RA_STATE1=1$' /tmp/vps-tools-gw2a.out && grep -q '^RA_SET1=True$' /tmp/vps-tools-gw2a.out"
check "route_all 改国家后不丢（投影保留）" "grep -q '^RA_AFTER_CC=True/KR$' /tmp/vps-tools-gw2a.out"
check "route_all 关：state 与 settings 同步为关" "grep -q '^RA_STATE0=0$' /tmp/vps-tools-gw2a.out && grep -q '^RA_SET0=False$' /tmp/vps-tools-gw2a.out"
# Xray 接线（非干跑真写临时配置，systemctl 与 xray 本体打桩；fixture 照安装模板：VLESS 无 tag + trojan-x-in + 既有 routing 规则）
vg_xray_inspect() { # vg_xray_inspect <config.json> <输出文件>：打印 vpngate-out 出站/兜底规则/VLESS tag 落点（验结构不验文本）
  python3 - "$1" > "$2" <<'VGXPYEOF'
import json, sys
cfg = json.load(open(sys.argv[1]))
tag = "vpngate-out"
obs = [o for o in (cfg.get("outbounds") or []) if o.get("tag") == tag]
print("VG_OUT_N=" + str(len(obs)))
if obs:
    s = (obs[0].get("settings") or {}).get("servers") or [{}]
    print("VG_OUT_ADDR=" + str(s[0].get("address")) + ":" + str(s[0].get("port")))
rules = (cfg.get("routing") or {}).get("rules") or []
mine = [r for r in rules if r.get("outboundTag") == tag]
print("VG_CATCH_N=" + str(len(mine)))
if mine:
    print("VG_CATCH_NET=" + str(mine[0].get("network")))
    print("VG_CATCH_TAGS=" + ",".join(sorted(mine[0].get("inboundTag") or [])))
    print("VG_CATCH_FIRST=" + ("1" if rules and rules[0].get("outboundTag") == tag else "0"))
pre = [r for r in rules if r.get("outboundTag") == "blocked"]
print("VG_PRE=" + ("1" if pre else "0"))
vl = [ib for ib in (cfg.get("inbounds") or []) if ib.get("protocol") == "vless"]
print("VG_VLESS_TAG=" + (str(vl[0].get("tag")) if vl and vl[0].get("tag") else ""))
VGXPYEOF
}
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-gw2b VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-gw2b-backup VPS_TOOLS_LOG=/tmp/vps-tools-gw2b.log
  rm -rf /tmp/vps-tools-gw2b /tmp/vps-tools-gw2b-backup; mkdir -p /tmp/vps-tools-gw2b
  source lib/core.sh; source lib/xray.sh; source lib/vpngate.sh
  XRAY_CONFIG=/tmp/vps-tools-gw2b/config.json
  XRAY_BIN=/tmp/vps-tools-gw2b/xray-stub; printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"
  systemctl() { echo "SYSTEMCTL $*" >> /tmp/vps-tools-gw2b/systemctl.log; return 0; }
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    { "port": 20443, "protocol": "vless",
      "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
      "streamSettings": { "network": "tcp", "security": "reality",
        "realitySettings": { "show": false, "dest": "www.microsoft.com:443", "xver": 0, "serverNames": ["www.microsoft.com"], "privateKey": "dummypriv", "shortIds": ["abcd1234abcd1234"] } } },
    { "tag": "trojan-x-in", "port": 10443, "protocol": "trojan",
      "settings": { "clients": [{ "password": "txpw123" }], "fallbacks": [{ "dest": "127.0.0.1:80", "xver": 0 }] },
      "streamSettings": { "network": "tcp", "security": "tls",
        "tlsSettings": { "certificates": [{ "certificateFile": "/tmp/vps-tools-gw2b/certs/example.com.crt", "keyFile": "/tmp/vps-tools-gw2b/certs/example.com.key" }], "alpn": ["http/1.1"] } } }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" }, { "protocol": "blackhole", "tag": "blocked" } ],
  "routing": { "domainStrategy": "IPIfNonMatch", "rules": [ { "type": "field", "domain": ["domain:blocked.example"], "outboundTag": "blocked" } ] }
}
JSON
  sha0=$(sha256sum "$XRAY_CONFIG" | cut -d' ' -f1)
  set_state vpngate_enabled 0; set_state vpngate_route_all 1
  vpngate_apply >/dev/null
  sha1=$(sha256sum "$XRAY_CONFIG" | cut -d' ' -f1)
  [[ "$sha0" = "$sha1" ]] && echo OFF_DISABLED_OK || echo OFF_DISABLED_BAD
  set_state vpngate_enabled 1; set_state vpngate_route_all 0
  vpngate_apply >/dev/null
  sha2=$(sha256sum "$XRAY_CONFIG" | cut -d' ' -f1)
  [[ "$sha0" = "$sha2" ]] && echo OFF_SWITCH_OK || echo OFF_SWITCH_BAD
  set_state vpngate_route_all 1
  vpngate_apply >/dev/null
  vg_xray_inspect "$XRAY_CONFIG" /tmp/vps-tools-gw2b-on.inspect
  sha3=$(sha256sum "$XRAY_CONFIG" | cut -d' ' -f1)
  vpngate_apply >/dev/null
  sha4=$(sha256sum "$XRAY_CONFIG" | cut -d' ' -f1)
  [[ "$sha3" = "$sha4" ]] && echo IDEMPOTENT_OK || echo IDEMPOTENT_BAD
  set_state vpngate_route_all 0
  vpngate_apply >/dev/null
  vg_xray_inspect "$XRAY_CONFIG" /tmp/vps-tools-gw2b-off.inspect
) >/tmp/vps-tools-gw2b.out 2>&1
check "Xray 红线：网关未启用时（route_all 开）配置逐字节不变" "grep -q OFF_DISABLED_OK /tmp/vps-tools-gw2b.out"
check "Xray 红线：route_all 关时（网关启用）配置逐字节不变" "grep -q OFF_SWITCH_OK /tmp/vps-tools-gw2b.out"
check "Xray 接线：vpngate-out 出站唯一且指向 127.0.0.1:17928" "grep -q '^VG_OUT_N=1$' /tmp/vps-tools-gw2b-on.inspect && grep -q '^VG_OUT_ADDR=127.0.0.1:17928$' /tmp/vps-tools-gw2b-on.inspect"
check "Xray 接线：兜底规则唯一、tcp,udp、覆盖两入站且排最前" "grep -q '^VG_CATCH_N=1$' /tmp/vps-tools-gw2b-on.inspect && grep -q '^VG_CATCH_NET=tcp,udp$' /tmp/vps-tools-gw2b-on.inspect && grep -q '^VG_CATCH_TAGS=trojan-x-in,vless-in$' /tmp/vps-tools-gw2b-on.inspect && grep -q '^VG_CATCH_FIRST=1$' /tmp/vps-tools-gw2b-on.inspect"
check "Xray 接线：VLESS 补 tag vless-in、既有规则保留" "grep -q '^VG_VLESS_TAG=vless-in$' /tmp/vps-tools-gw2b-on.inspect && grep -q '^VG_PRE=1$' /tmp/vps-tools-gw2b-on.inspect"
check "Xray 接线：重复 apply 幂等（字节不变）" "grep -q IDEMPOTENT_OK /tmp/vps-tools-gw2b.out"
check "Xray 撤线：出站/兜底规则/VLESS tag 全清、既有规则保留" "grep -q '^VG_OUT_N=0$' /tmp/vps-tools-gw2b-off.inspect && grep -q '^VG_CATCH_N=0$' /tmp/vps-tools-gw2b-off.inspect && grep -q '^VG_VLESS_TAG=$' /tmp/vps-tools-gw2b-off.inspect && grep -q '^VG_PRE=1$' /tmp/vps-tools-gw2b-off.inspect"
# Hy2 接线（非干跑真写临时配置，systemctl 与 hysteria 本体打桩；fixture 照安装模板：绑定 listen + 微软伪装 + Salamander）
vg_hy2_inspect() { # vg_hy2_inspect <config.yaml> <输出文件>：打印 vpngate 出站/ACL 兜底与既有设置落点
  python3 - "$1" > "$2" <<'VGHYPYEOF'
import sys
try:
    import yaml
except Exception:
    print("HY_YAML_MISSING")
    sys.exit(0)
c = yaml.safe_load(open(sys.argv[1]))
obs = c.get("outbounds") or []
vg = [o for o in obs if isinstance(o, dict) and o.get("name") == "vpngate"]
print("HY_OUT_N=" + str(len(vg)))
if vg:
    print("HY_OUT_ADDR=" + str((vg[0].get("socks5") or {}).get("addr")))
rules = ((c.get("acl") or {}).get("rules")) or []
print("HY_RULES_N=" + str(len(rules)))
print("HY_CATCH=" + (str(rules[0].get("outbound")) if rules else ""))
print("HY_CATCH_MATCH=" + (str(rules[0].get("match")) if rules else ""))
print("HY_AUTHPW=" + str((c.get("auth") or {}).get("password")))
print("HY_MASQ=" + str(((c.get("masquerade") or {}).get("proxy") or {}).get("url")))
print("HY_OBFSPW=" + str(((c.get("obfs") or {}).get("salamander") or {}).get("password")))
print("HY_LISTEN=" + str(c.get("listen")))
VGHYPYEOF
}
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-gw2c VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-gw2c-backup VPS_TOOLS_LOG=/tmp/vps-tools-gw2c.log
  rm -rf /tmp/vps-tools-gw2c /tmp/vps-tools-gw2c-backup; mkdir -p /tmp/vps-tools-gw2c
  source lib/core.sh; source lib/hysteria2.sh; source lib/vpngate.sh
  HY2_CONFIG=/tmp/vps-tools-gw2c/config.yaml
  HY2_BIN=/tmp/vps-tools-gw2c/hy2-stub; cat > "$HY2_BIN" <<'STUB'
#!/bin/sh
# 桩要学真二进制两点：server 起得来就留进程（探针冒烟靠这个判活）；hysteria 靠扩展名判配置格式—— -c 文件不以 .yaml/.yml 结尾启动即失败（真机 Unsupported Config Type 实证）
if [ "$1" = "server" ]; then
  prev=""
  for a in "$@"; do
    if [ "$prev" = "-c" ]; then
      case "$a" in *.yaml|*.yml) ;; *) exit 1 ;; esac
    fi
    prev="$a"
  done
  exec sleep 30
fi
exit 0
STUB
  chmod +x "$HY2_BIN"
  systemctl() { echo "SYSTEMCTL $*" >> /tmp/vps-tools-gw2c/systemctl.log; return 0; }
  cat > "$HY2_CONFIG" <<'YAML'
listen: 10.0.0.173:30443
tls:
  cert: /tmp/vps-tools-gw2c/certs/example.com.crt
  key: /tmp/vps-tools-gw2c/certs/example.com.key
auth:
  type: password
  password: 'hy2pw123456'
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
    # 伪装站默认微软
    url: https://www.microsoft.com
    rewriteHost: true
obfs:
  type: salamander
  salamander:
    password: 'obfspw123456'
YAML
  set_state hy2_obfs_enabled 1
  sha0=$(sha256sum "$HY2_CONFIG" | cut -d' ' -f1)
  set_state vpngate_enabled 1; set_state vpngate_route_all 0
  vpngate_apply >/dev/null
  sha1=$(sha256sum "$HY2_CONFIG" | cut -d' ' -f1)
  [[ "$sha0" = "$sha1" ]] && echo OFF_SWITCH_OK || echo OFF_SWITCH_BAD
  set_state vpngate_route_all 1
  vpngate_apply >/dev/null
  vg_hy2_inspect "$HY2_CONFIG" /tmp/vps-tools-gw2c-on.inspect
  sha2=$(sha256sum "$HY2_CONFIG" | cut -d' ' -f1)
  vpngate_apply >/dev/null
  sha3=$(sha256sum "$HY2_CONFIG" | cut -d' ' -f1)
  [[ "$sha2" = "$sha3" ]] && echo IDEMPOTENT_OK || echo IDEMPOTENT_BAD
  set_state vpngate_route_all 0
  vpngate_apply >/dev/null
  vg_hy2_inspect "$HY2_CONFIG" /tmp/vps-tools-gw2c-off.inspect
) >/tmp/vps-tools-gw2c.out 2>&1
check "Hy2 红线：route_all 关时 apply 后配置逐字节不变" "grep -q OFF_SWITCH_OK /tmp/vps-tools-gw2c.out"
check "Hy2 接线：vpngate 出站唯一且指向 127.0.0.1:17928" "grep -q '^HY_OUT_N=1$' /tmp/vps-tools-gw2c-on.inspect && grep -q '^HY_OUT_ADDR=127.0.0.1:17928$' /tmp/vps-tools-gw2c-on.inspect"
check "Hy2 接线：默认出口为 vpngate（acl 单条无 match 兜底）" "grep -q '^HY_RULES_N=1$' /tmp/vps-tools-gw2c-on.inspect && grep -q '^HY_CATCH=vpngate$' /tmp/vps-tools-gw2c-on.inspect && grep -q '^HY_CATCH_MATCH=None$' /tmp/vps-tools-gw2c-on.inspect"
check "Hy2 接线：既有设置全保留（密码/伪装/混淆/绑定 listen）" "grep -q '^HY_AUTHPW=hy2pw123456$' /tmp/vps-tools-gw2c-on.inspect && grep -q '^HY_MASQ=https://www.microsoft.com$' /tmp/vps-tools-gw2c-on.inspect && grep -q '^HY_OBFSPW=obfspw123456$' /tmp/vps-tools-gw2c-on.inspect && grep -q '^HY_LISTEN=10.0.0.173:30443$' /tmp/vps-tools-gw2c-on.inspect"
check "Hy2 接线：重复 apply 幂等（字节不变）" "grep -q IDEMPOTENT_OK /tmp/vps-tools-gw2c.out"
check "Hy2 撤线：outbounds/acl 全清、既有设置仍保留" "grep -q '^HY_OUT_N=0$' /tmp/vps-tools-gw2c-off.inspect && grep -q '^HY_RULES_N=0$' /tmp/vps-tools-gw2c-off.inspect && grep -q '^HY_AUTHPW=hy2pw123456$' /tmp/vps-tools-gw2c-off.inspect && grep -q '^HY_MASQ=https://www.microsoft.com$' /tmp/vps-tools-gw2c-off.inspect && grep -q '^HY_OBFSPW=obfspw123456$' /tmp/vps-tools-gw2c-off.inspect && grep -q '^HY_LISTEN=10.0.0.173:30443$' /tmp/vps-tools-gw2c-off.inspect"
# apply 干跑：开关开时两边都只打印计划、不动配置
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-gw2d VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-gw2d-backup VPS_TOOLS_LOG=/tmp/vps-tools-gw2d.log
  rm -rf /tmp/vps-tools-gw2d /tmp/vps-tools-gw2d-backup; mkdir -p /tmp/vps-tools-gw2d
  source lib/core.sh; source lib/xray.sh; source lib/hysteria2.sh; source lib/vpngate.sh
  XRAY_CONFIG=/tmp/vps-tools-gw2d/config.json; printf '{}\n' > "$XRAY_CONFIG"
  HY2_CONFIG=/tmp/vps-tools-gw2d/config.yaml; printf 'listen: :30443\n' > "$HY2_CONFIG"
  set_state vpngate_enabled 1; set_state vpngate_route_all 1
  sha0=$(sha256sum "$XRAY_CONFIG" "$HY2_CONFIG" | sha256sum | cut -d' ' -f1)
  vpngate_apply
  sha1=$(sha256sum "$XRAY_CONFIG" "$HY2_CONFIG" | sha256sum | cut -d' ' -f1)
  [[ "$sha0" = "$sha1" ]] && echo DRY_BYTES_OK || echo DRY_BYTES_BAD
) >/tmp/vps-tools-gw2d.out 2>&1
check "apply 干跑：Xray 与 Hy2 都打印接线计划（mode=on）" "grep -q '干跑] Xray 接线：mode=on' /tmp/vps-tools-gw2d.out && grep -q '干跑] Hysteria2 接线：mode=on' /tmp/vps-tools-gw2d.out"
check "apply 干跑：两边配置都没动" "grep -q DRY_BYTES_OK /tmp/vps-tools-gw2d.out"
# 原生校验闸回归（cc2 真机实证三坑：xray run -test 靠扩展名判格式、无后缀临时文件必失败；hysteria 2.13.0 没有 acl test 子命令；Hy2 探针自己的临时文件同样靠扩展名判格式、无 .yaml 后缀启动即 Unsupported Config Type 秒退）：
# PATH 桩二进制模拟真二进制的脾气并记录 argv，让「二进制在才跑」的两道闸在本地也被真正执行到，而不是被跳过
check "Xray 原生闸口径：校验临时文件带 .json 后缀" "grep -q 'mktemp --suffix=.json' lib/xray.sh"
check "Hy2 原生闸口径：acl test 已删除、改探针冒烟校验" "! grep -q 'acl test' lib/hysteria2.sh && grep -q '^hy2_vpngate_probe_ok()' lib/hysteria2.sh"
check "Hy2 探针口径：探针临时文件带 .yaml 后缀" "grep -q 'mktemp --suffix=.yaml' lib/hysteria2.sh"
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-gw2e VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-gw2e-backup VPS_TOOLS_LOG=/tmp/vps-tools-gw2e.log
  rm -rf /tmp/vps-tools-gw2e /tmp/vps-tools-gw2e-backup /tmp/vps-tools-gw2e-bin; mkdir -p /tmp/vps-tools-gw2e /tmp/vps-tools-gw2e-bin
  cat > /tmp/vps-tools-gw2e-bin/xray <<'STUB'
#!/bin/sh
# 桩 xray：记录 argv；run -test 学真二进制靠扩展名判格式—— -config 不以 .json 结尾就失败
echo "XRAY $*" >> /tmp/vps-tools-gw2e/stub.log
if [ "$1" = "run" ]; then
  prev=""
  for a in "$@"; do
    if [ "$prev" = "-config" ]; then
      case "$a" in *.json) exit 0 ;; *) exit 1 ;; esac
    fi
    prev="$a"
  done
  exit 1
fi
exit 0
STUB
  cat > /tmp/vps-tools-gw2e-bin/hysteria <<'STUB'
#!/bin/sh
# 桩 hysteria：记录 argv；学真二进制（2.13.0）没有 acl 子命令、且靠扩展名判配置格式（-c 文件不以 .yaml/.yml 结尾启动即失败，真机 Unsupported Config Type 实证）；server 起得来就留进程（exec sleep 顶替），HY2_STUB_FAIL=1 时起不来
echo "HY2 $*" >> /tmp/vps-tools-gw2e/stub.log
case "$1" in
  acl) exit 2 ;;
  server)
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-c" ]; then
        case "$a" in *.yaml|*.yml) ;; *) exit 1 ;; esac
      fi
      prev="$a"
    done
    echo "$$" >> /tmp/vps-tools-gw2e/server.pids
    if [ -n "${HY2_STUB_FAIL:-}" ]; then exit 1; fi
    exec sleep 30 ;;
esac
exit 0
STUB
  chmod +x /tmp/vps-tools-gw2e-bin/xray /tmp/vps-tools-gw2e-bin/hysteria
  export PATH="/tmp/vps-tools-gw2e-bin:$PATH"
  source lib/core.sh; source lib/xray.sh; source lib/hysteria2.sh; source lib/vpngate.sh
  XRAY_CONFIG=/tmp/vps-tools-gw2e/config.json; XRAY_BIN="$(command -v xray)"
  HY2_CONFIG=/tmp/vps-tools-gw2e/config.yaml; HY2_BIN="$(command -v hysteria)"
  systemctl() { echo "SYSTEMCTL $*" >> /tmp/vps-tools-gw2e/systemctl.log; return 0; }
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    { "port": 20443, "protocol": "vless",
      "settings": { "clients": [{ "id": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision" }], "decryption": "none" },
      "streamSettings": { "network": "tcp", "security": "reality",
        "realitySettings": { "show": false, "dest": "www.microsoft.com:443", "xver": 0, "serverNames": ["www.microsoft.com"], "privateKey": "dummypriv", "shortIds": ["abcd1234abcd1234"] } } },
    { "tag": "trojan-x-in", "port": 10443, "protocol": "trojan",
      "settings": { "clients": [{ "password": "txpw123" }], "fallbacks": [{ "dest": "127.0.0.1:80", "xver": 0 }] },
      "streamSettings": { "network": "tcp", "security": "tls",
        "tlsSettings": { "certificates": [{ "certificateFile": "/tmp/vps-tools-gw2e/certs/example.com.crt", "keyFile": "/tmp/vps-tools-gw2e/certs/example.com.key" }], "alpn": ["http/1.1"] } } }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" }, { "protocol": "blackhole", "tag": "blocked" } ],
  "routing": { "domainStrategy": "IPIfNonMatch", "rules": [ { "type": "field", "domain": ["domain:blocked.example"], "outboundTag": "blocked" } ] }
}
JSON
  cat > "$HY2_CONFIG" <<'YAML'
listen: 10.0.0.173:30443
tls:
  cert: /tmp/vps-tools-gw2e/certs/example.com.crt
  key: /tmp/vps-tools-gw2e/certs/example.com.key
auth:
  type: password
  password: 'hy2pw123456'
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
    # 伪装站默认微软
    url: https://www.microsoft.com
    rewriteHost: true
obfs:
  type: salamander
  salamander:
    password: 'obfspw123456'
YAML
  set_state hy2_obfs_enabled 1
  set_state vpngate_enabled 1; set_state vpngate_route_all 1
  vpngate_apply >/dev/null; echo "APPLY_RC=$?"
  vg_xray_inspect "$XRAY_CONFIG" /tmp/vps-tools-gw2e-xray.inspect
  vg_hy2_inspect "$HY2_CONFIG" /tmp/vps-tools-gw2e-hy2.inspect
  clean=1
  if [[ -f /tmp/vps-tools-gw2e/server.pids ]]; then
    while read -r spid; do kill -0 "$spid" 2>/dev/null && clean=0; done < /tmp/vps-tools-gw2e/server.pids
  fi
  [[ "$clean" = "1" ]] && echo PROBE_CLEAN_OK || echo PROBE_CLEAN_BAD
) >/tmp/vps-tools-gw2e.out 2>&1
check "原生闸在场：apply 返回成功" "grep -q '^APPLY_RC=0$' /tmp/vps-tools-gw2e.out"
check "原生闸在场：接线照样落点（Xray 出站 + Hy2 出站都在）" "grep -q '^VG_OUT_N=1$' /tmp/vps-tools-gw2e-xray.inspect && grep -q '^HY_OUT_N=1$' /tmp/vps-tools-gw2e-hy2.inspect"
check "Xray 闸真被执行：桩收到 run -test 且临时文件带 .json 后缀" "grep -qE 'run -test -config [^ ]*\.json' /tmp/vps-tools-gw2e/stub.log"
check "Hy2 探针真被执行：桩收到 server 实起、且没走 acl" "grep -q '^HY2 server -c ' /tmp/vps-tools-gw2e/stub.log && ! grep -q '^HY2 acl' /tmp/vps-tools-gw2e/stub.log"
check "Hy2 探针真被执行：桩收到的探针配置带 .yaml 后缀（桩已学扩展名判格式，无后缀会被 APPLY_RC 等断言测出）" "grep -qE '^HY2 server -c [^ ]*\.yaml' /tmp/vps-tools-gw2e/stub.log"
check "Hy2 探针进程已清理干净（无残留）" "grep -q PROBE_CLEAN_OK /tmp/vps-tools-gw2e.out"
# 负向：探针里 server 起不来（桩模拟配置坏）时，Hy2 闸必须拦住 apply、旧配置逐字节不动
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-gw2f VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-gw2f-backup VPS_TOOLS_LOG=/tmp/vps-tools-gw2f.log HY2_STUB_FAIL=1
  rm -rf /tmp/vps-tools-gw2f /tmp/vps-tools-gw2f-backup; mkdir -p /tmp/vps-tools-gw2f
  export PATH="/tmp/vps-tools-gw2e-bin:$PATH"
  source lib/core.sh; source lib/hysteria2.sh; source lib/vpngate.sh
  HY2_CONFIG=/tmp/vps-tools-gw2f/config.yaml; HY2_BIN="$(command -v hysteria)"
  systemctl() { echo "SYSTEMCTL $*" >> /tmp/vps-tools-gw2f/systemctl.log; return 0; }
  cat > "$HY2_CONFIG" <<'YAML'
listen: 10.0.0.173:30443
tls:
  cert: /tmp/vps-tools-gw2f/certs/example.com.crt
  key: /tmp/vps-tools-gw2f/certs/example.com.key
auth:
  type: password
  password: 'hy2pw123456'
masquerade:
  type: proxy
  proxy:
    url: https://www.microsoft.com
    rewriteHost: true
YAML
  set_state hy2_obfs_enabled 0
  set_state vpngate_enabled 1; set_state vpngate_route_all 1
  sha0=$(sha256sum "$HY2_CONFIG" | cut -d' ' -f1)
  rc=0; vpngate_apply >/dev/null || rc=$? # 子壳带 set -e（lib/core.sh），失败调用必须用 || 接住，否则断言行跑不到
  sha1=$(sha256sum "$HY2_CONFIG" | cut -d' ' -f1)
  [[ "$rc" != "0" && "$sha0" = "$sha1" ]] && echo HY2_GATE_BLOCK_OK || echo "HY2_GATE_BLOCK_BAD rc=$rc"
) >/tmp/vps-tools-gw2f.out 2>&1
check "Hy2 闸真拦得住：server 起不来时 apply 失败且配置逐字节不变" "grep -q HY2_GATE_BLOCK_OK /tmp/vps-tools-gw2f.out"

# 21. Xray 配置序列化统一（用户定案 round trip 逐字节）：模板与 apply 共用 xray_json_dump 一个序列化出口；
# fixture 必须用模板路径实际生成（不是 apply 自家写出的）——cc2 实证老模板手写紧凑格式、apply 重排成缩进格式，开->关对不齐
check "序列化唯一出口：indent 字面只在 xray_json_dump 里出现一次" "[ \"$(grep -c 'indent=2' lib/xray.sh)\" = '1' ] && grep -q '^xray_json_dump()' lib/xray.sh"
check "四条写路径（模板/heal/trojanx/接线变换）都经 xray_json_dump 收口" "[ \"$(grep -c 'xray_json_dump \"' lib/xray.sh)\" -ge 4 ]"
# 形态一：纯 VLESS 模板
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-ser21a VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-ser21a-backup VPS_TOOLS_LOG=/tmp/vps-tools-ser21a.log
  rm -rf /tmp/vps-tools-ser21a /tmp/vps-tools-ser21a-backup; mkdir -p /tmp/vps-tools-ser21a
  source lib/core.sh; source lib/xray.sh
  detect_os_arch
  xray_install example.com 20443 >/dev/null 2>&1
  cp /tmp/xray-config.json /tmp/vps-tools-ser21a/fixture.json
) >/dev/null 2>&1
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-ser21a VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-ser21a-backup VPS_TOOLS_LOG=/tmp/vps-tools-ser21a.log
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-ser21a/config.json
  cp /tmp/vps-tools-ser21a/fixture.json "$XRAY_CONFIG"
  XRAY_BIN=/tmp/vps-tools-ser21a/xray-stub; printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"
  systemctl() { return 0; }
  xray_json_dump /tmp/vps-tools-ser21a/fixture.json /tmp/vps-tools-ser21a/canon.json && cmp -s /tmp/vps-tools-ser21a/fixture.json /tmp/vps-tools-ser21a/canon.json && echo RT_CANON_OK || echo RT_CANON_BAD
  sha_fx=$(sha256sum /tmp/vps-tools-ser21a/fixture.json | cut -d' ' -f1)
  xray_vpngate_apply on 17928 >/dev/null
  vg_xray_inspect "$XRAY_CONFIG" /tmp/vps-tools-ser21a-on.inspect
  sha_on=$(sha256sum "$XRAY_CONFIG" | cut -d' ' -f1)
  [[ "$sha_on" != "$sha_fx" ]] && echo RT_ON_CHANGED_OK || echo RT_ON_CHANGED_BAD
  xray_vpngate_apply off 17928 >/dev/null
  cmp -s /tmp/vps-tools-ser21a/fixture.json "$XRAY_CONFIG" && echo RT_PLAIN_OK || echo RT_PLAIN_BAD
) >/tmp/vps-tools-ser21a.out 2>&1
check "round trip（纯 VLESS）：模板产物本身即统一序列化格式" "grep -q RT_CANON_OK /tmp/vps-tools-ser21a.out"
check "round trip（纯 VLESS）：接线开真改动且落点对（出站+兜底、只覆盖 vless-in）" "grep -q RT_ON_CHANGED_OK /tmp/vps-tools-ser21a.out && grep -q '^VG_OUT_N=1$' /tmp/vps-tools-ser21a-on.inspect && grep -q '^VG_CATCH_N=1$' /tmp/vps-tools-ser21a-on.inspect && grep -q '^VG_CATCH_TAGS=vless-in$' /tmp/vps-tools-ser21a-on.inspect"
check "round trip（纯 VLESS）：开->关后与模板逐字节一致" "grep -q RT_PLAIN_OK /tmp/vps-tools-ser21a.out"
# 形态二：trojan-x 开的模板（密码带特殊字符，顺带验 JSON 转义往返不丢字节）
( export VPS_TOOLS_DRY_RUN=1 VPS_TOOLS_DIR=/tmp/vps-tools-ser21b VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-ser21b-backup VPS_TOOLS_LOG=/tmp/vps-tools-ser21b.log
  rm -rf /tmp/vps-tools-ser21b /tmp/vps-tools-ser21b-backup; mkdir -p /tmp/vps-tools-ser21b
  source lib/core.sh; source lib/xray.sh
  detect_os_arch
  xray_install example.com 20443 1 'txpw$!x"y' 10443 >/dev/null 2>&1
  cp /tmp/xray-config.json /tmp/vps-tools-ser21b/fixture.json
) >/dev/null 2>&1
( export VPS_TOOLS_DRY_RUN=0 VPS_TOOLS_DIR=/tmp/vps-tools-ser21b VPS_TOOLS_BACKUP_DIR=/tmp/vps-tools-ser21b-backup VPS_TOOLS_LOG=/tmp/vps-tools-ser21b.log
  source lib/core.sh; source lib/xray.sh
  XRAY_CONFIG=/tmp/vps-tools-ser21b/config.json
  cp /tmp/vps-tools-ser21b/fixture.json "$XRAY_CONFIG"
  XRAY_BIN=/tmp/vps-tools-ser21b/xray-stub; printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"
  systemctl() { return 0; }
  xray_json_dump /tmp/vps-tools-ser21b/fixture.json /tmp/vps-tools-ser21b/canon.json && cmp -s /tmp/vps-tools-ser21b/fixture.json /tmp/vps-tools-ser21b/canon.json && echo RT_CANON_OK || echo RT_CANON_BAD
  xray_vpngate_apply on 17928 >/dev/null
  vg_xray_inspect "$XRAY_CONFIG" /tmp/vps-tools-ser21b-on.inspect
  xray_vpngate_apply off 17928 >/dev/null
  cmp -s /tmp/vps-tools-ser21b/fixture.json "$XRAY_CONFIG" && echo RT_TX_OK || echo RT_TX_BAD
) >/tmp/vps-tools-ser21b.out 2>&1
check "round trip（trojan-x 开）：模板产物本身即统一序列化格式" "grep -q RT_CANON_OK /tmp/vps-tools-ser21b.out"
check "round trip（trojan-x 开）：接线开落点对（兜底覆盖 trojan-x-in 与 vless-in）" "grep -q '^VG_OUT_N=1$' /tmp/vps-tools-ser21b-on.inspect && grep -q '^VG_CATCH_TAGS=trojan-x-in,vless-in$' /tmp/vps-tools-ser21b-on.inspect"
check "round trip（trojan-x 开）：开->关后与模板逐字节一致" "grep -q RT_TX_OK /tmp/vps-tools-ser21b.out"

echo "----"
echo "通过 $PASS，失败 $FAIL"
[[ "$FAIL" -eq 0 ]]
