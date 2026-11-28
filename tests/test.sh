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
check "节点名规则" "grep -q 'node_name Trojan' lib/trojan.sh && grep -q 'node_name VLESS-Reality' lib/xray.sh && grep -q 'node_name Hysteria2' lib/hysteria2.sh"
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

echo "----"
echo "通过 $PASS，失败 $FAIL"
[[ "$FAIL" -eq 0 ]]
