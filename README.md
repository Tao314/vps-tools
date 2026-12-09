# vps-tools v3.0.0

一个入口，统一管理 Trojan、Xray、Hysteria2，外加 BBR、WARP、接管、备份恢复。

## 一键运行

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Tao314/vps-tools/main/vps-tools.sh)
```

首次一键运行会自动把整包下到 `/usr/local/share/vps-tools` 再执行（进程替换下入口旁边没有 `lib/`，不下整包会报找不到 `lib/core.sh`），之后直接用已下载的包。

或下载后本地运行：

```bash
sudo bash vps-tools.sh
```

## 主菜单（11 项）

| # | 菜单 | 说明 |
|---|---|---|
| 1 | 查看状态与客户端配置 | 各协议运行状态、端口、域名、证书到期；URI、二维码只在主动进本页时显示 |
| 2 | 安装协议 | 安装向导 6 步：系统检查 → 域名 → 密码 → SSL → 端口 → 确认，确认前不改任何配置 |
| 3 | 管理已安装协议 | 启停、重启、改密码/域名/端口、客户端配置、检查修复、卸载 |
| 4 | 接管已安装工具 | 检测列出已安装的工具，能认出的直接接管，认不出的先报再选，坏了的进诊断 |
| 5 | 域名与 SSL | 域名校验、证书查找/申请/到期、端口三层检查 |
| 6 | 备份与恢复 | 立即备份、恢复、下载备份，保留最新 10 份 |
| 7 | BBR 网络优化 | 启用推荐算法、选算法、回 Cubic、详细状态、队列调度、网络诊断 |
| 8 | WARP 出站 | 安装/卸载、开/关、全局切换、IPv4/IPv6 优先、换 IP、状态、Xray 联动 |
| 9 | 全局设置 | 改域名（三个协议客户端配置一起重新生成）、改默认端口 |
| 10 | 日志与诊断 | 各协议状态、端口检查、日志、诊断损坏的安装 |
| 11 | 更新 vps-tools | 脚本本体更新和协议核心更新分开，更新前备份、失败回滚 |
| 0 | 退出 | |

## 三个协议

| 协议 | 版本 | 默认端口 | 说明 |
|---|---|---|---|
| Trojan | Trojan-GFW 1.16.0 | 10443/TCP | 回落 127.0.0.1:80，用自己的 SSL 证书 |
| Xray | v26.11.9 | 20443/TCP | VLESS + Reality + Vision（默认最安全也最省 CPU） |
| Hysteria2 | v2.14.0 | 30443/UDP | 弱网、丢包场景，带 UDP 优化 |

三个都下官方预编译版、架构没包才编译兜底；上游提供 SHA256 的做校验。三个协议独立装/卸/启停，互不影响。

**注意 Reality：** Reality 不用用户自己的证书——它借用真实站点的 TLS 握手/SNI，所以“SSL 由我们匹配/生成/续期”只适用于 Trojan / VLESS+TLS，不适用于 Xray-Reality。连接地址仍是客户域名。

**trojan-x（可选）：** Xray 核心内置的 Trojan 入站，与 VLESS+REALITY 共用同一个 Xray 进程和配置，不是上面那个独立 Trojan-GFW 二进制。装 Xray 时向导会问是否同时开启（默认关，也可在 Xray 管理菜单 10) 里随时开关）；开启后多一个 Trojan 入站（默认 10443/TCP，真 TLS，证书与 Trojan/Hy2 共用同一套；本机 80 有 web 服务时回落 127.0.0.1:80），老 Trojan 客户端可直接连，客户端文件是 `clients/trojanx-<域名>.txt/.png`，节点名仍是 `Trojan-<域名>`。

## 域名、密码、SSL

- 域名用户自解析到本机，脚本校验 A/AAAA 必须含本机 IP，不许绕过。
- 三个协议的客户端连接地址都用客户域名，不用 IP；换域名后三个协议的客户端配置一起重新生成。
- 密码各协议独立，12 位起、建议 16 位；留空默认 **16 个 0**，弱密码提醒一次、确认后继续，不硬拦。
- SSL 先找宝塔 / letsencrypt / acme.sh 的匹配证书，找不到再 acme.sh / certbot HTTP-01 申请；证书统一放 `/opt/vps-tools/certs/`，systemd timer 续期、只重载受影响服务。

## 二维码与节点名

- 三个协议都有二维码：客户端配置页里终端直接扫，同时存一份 PNG 在 `/opt/vps-tools/clients/` 下，权限 0600；改密码、改端口、改域名后重新生成；只在用户主动进客户端配置时显示，不打到日志里。
- 节点名统一，协议名在前：`Trojan-域名`、`VLESS-Reality-域名`、`Hysteria2-域名`。

## 端口检查（三层）

1. 本机监听：`ss` 查 TCP/UDP 有没有在听，装之前查占用、装之后查有没有起来；
2. 本机防火墙：ufw / firewalld / iptables 看端口放没放行，没放行就提示、问用户要不要帮忙放行，不自动改；
3. 云厂商安全组：本机查不到，提示用户去控制台放行，并给外部检测方法；80 端口也是，申请证书前先查。

## BBR

独立入口，不随协议安装自动开。只管 `tcp_congestion_control` + `default_qdisc`，写 `/etc/sysctl.d/99-vps-tools-bbr.conf`，备份到 `/var/backups/vps-tools/bbr/`；不调 rmem/wmem、不换内核、不重启，改完只对新连接生效。算法只看内核注册列表，不凭版本号推断；能可靠识别 v3 才推荐 v3，否则默认 v1，v2 不进自动推荐。队列 4 个都做：FQ（默认）、FQ-Codel、FQ-PIE、CAKE，不支持的按本机实际检测灰掉。BBR 只影响 TCP，Hysteria2（UDP）不受影响，也不保证提速。

## WARP

独立菜单，不跟协议安装绑定，不自动开。运行时现从官方下载 warp-go.sh（fscarmen），不抄代码。菜单：安装/卸载、开/关、全局与非全局切换、IPv4/IPv6 优先、换 IP、看状态。联动：Xray 用原生出站路由；Trojan/Hysteria2 v1 靠全局走 WARP——**切全局前会先提示：整机其他出站流量也会走 WARP，不只是代理流量**。

## 接管已安装工具

能认出的旧安装（`/usr/local/bin/trojan`、`/usr/local/bin/hysteria`、`/etc/trojan/config.json`、`/etc/hysteria/config.yaml`、systemd 服务）：直接接管不重装，先备份，再把域名、端口、密码、证书读进来登记到 `/opt/vps-tools/`，服务保持原样运行。认不出的：不覆盖、不删配置，先报出来让用户选接管、备份后重装、跳过。装一半/坏了的进诊断，选修复还是干净重装，重装前先备份。密码读不到让用户重输，不自动生成；端口被占不自动杀进程。

## 备份与恢复

备份 `/opt/vps-tools/` 及各协议配置，`.tar.gz`，保留最新 10 份；恢复前自动备一份 pre-restore，恢复后跑检查、提示重启服务。

## 卸载与更新

- 卸单个协议只删该协议自己的服务、配置和二进制；共享证书、`/opt/vps-tools/` 公共目录、其他协议在用的文件一律不删；卸载前默认先备份该协议配置。
- 脚本本体更新和协议核心更新分开，各自独立入口；更新前先备份，下载后校验，更新完验证能跑，失败自动回滚；配置格式变了先备份后迁移再校验。

## 文件结构

```text
vps-tools.sh          # 入口，主菜单 11 项 + 安装向导 6 步
lib/core.sh           # 日志/状态/备份/原子写/下载校验/端口/域名/密码/二维码
lib/domain_ssl.sh     # 域名校验、证书搜索/申请/续期
lib/trojan.sh         # P1 Trojan
lib/xray.sh           # P2 Xray
lib/hysteria2.sh      # P3 Hysteria2
lib/bbr.sh            # BBR 管理
lib/warp.sh           # WARP
lib/takeover.sh       # 接管已安装工具
lib/backup.sh         # 备份恢复 / 诊断 / 升级 / 全局设置 / 客户端汇总
tests/test.sh         # 干跑测试（不真装协议、不联网下载）
VERSION               # 版本号 + 发布日期（两行）
```

## 测试

```bash
bash tests/test.sh
```

干跑：`bash -n` 全过、主菜单 11 项、向导 6 步、关键函数与定稿规则、干跑 `--version`/`status`/`backup`。

## 不在 v3.0.0 里

- hetrix：不加入集成版。
- reinstall.sh 系统重装：搁置，以后再说。
- lookbusy：攒着，以后再做。
