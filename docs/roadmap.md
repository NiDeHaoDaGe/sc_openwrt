# sc_openwrt roadmap

跟 sc_linux 一样 5 个 phase。每 phase 标 acceptance criteria。这个文件
随每 phase 完成 update。

## Decisions snapshot (2026-05-26)

| Decision | Choice | Why |
|---|---|---|
| Target priority | OpenWRT first, 梨鲜 后做 | OpenWRT 开源 SDK + opkg + LuCI 工具链完整, CI 上 Docker 跑 SDK 出 .ipk 直接 work. 梨鲜 闭源 Asus SDK + Entware /opt/ + user-scripts 钩子, 完全不同 stack, 留 phase 5 单独 sc_merlin repo |
| Architecture | 从零写 brand-neutral | 跟 sc_*/client 保持 brand 一致, 用户看着像一套. fork OpenClash / luci-app-mihomo 有 GPL 传染 + brand leak Clash 上游 |
| Install path | Web UI 上传 .ipk | LuCI "系统 → 软件包 → 上传" 用户不用 SSH, 跟普通 OpenWRT 第三方插件流程一致 |
| Multi-brand | 是 (scloud / mantouyun) | 跟其他 client 一致, 一个 repo CI matrix 出多个 .ipk |
| Core | mihomo (Meta) | 跟 sc_*/client 复用, Linux build 直接拿过来 (arm / aarch64 / x86_64 / mipsel) |
| UI tech | LuCI Lua (controller + CBI) + JS (htdocs) | OpenWRT 标准, 跟 OpenClash / luci-app-mihomo 一致, 用户操作熟悉 |
| 透明代理 | TPROXY (cgroup-aware) 优先, fw_mark + iptables 兼容老 kernel | TPROXY 是 nftables 现代方案, ipv4+ipv6 都支持, 老 kernel/iptables fallback fw_mark |
| 配置存储 | UCI (`/etc/config/sc-station`) | OpenWRT 标准, LuCI CBI 直接绑定 UCI, 持久化 + 升级保留 |

## Phase 0 — scaffold (this commit) ✓

* `stations/<slug>/station.json` + `icon.png` schema (跟 sc_linux 一致,
  字段名 `brand` / `name` / `ossUrls` / `apiEndpoints` / `panelEndpoints` /
  `secPassword` / `crispWebsiteId`)
* `package/sc-station/Makefile` — OpenWRT package Makefile, build 时
  替换 `PKG_NAME` / `PKG_VERSION` / `PKG_DESCRIPTION` 跟 station 走
* `package/sc-station/files/sc-station.config` — UCI 默认配置
* `package/sc-station/files/sc-station.init` — procd init script (启停
  mihomo, 透明代理 iptables 添加 / 撤销)
* `package/sc-station/luasrc/controller/sc-station.lua` — LuCI menu
  entry + dispatch
* `package/sc-station/luasrc/model/cbi/sc-station/overview.lua` — 概览
  CBI (订阅 / 节点 / 启停)
* `tools/build-station.sh` — Docker OpenWRT SDK 跑 build, 出
  `sc-station-<slug>_<version>_<arch>.ipk`
* `.github/workflows/build.yml` — manual dispatch, matrix arch + station

**Doesn't build yet** — phase 1 才填 mihomo wire-up + LuCI 实际功能.
这个 commit 只立结构.

## Phase 1 — LuCI 主功能

把 phase 0 的 stub 填上实质:

* `model/cbi/sc-station/overview.lua` 填功能:
  * "订阅链接" 文本框 — 粘贴 OSS manifest URL (跟 desktop client 同
    一格式), UCI 存 `sc-station.config.subscription_url`
  * "刷新订阅" 按钮 — 调 mihomo controller `/configs` (类似 desktop
    端 `subscription.dart`) 拉节点列表
  * "节点选择" 下拉 — 显示节点 + 国旗 + 延迟
  * "启动 / 停止" 大按钮 — procd `start sc-station` / `stop`
  * 当前状态行 (running / stopped / connecting)
* `controller/sc-station.lua` 加 admin auth + menu position
* `files/sc-station.init`:
  * `start_service` — 起 mihomo 子进程, redirect log 到
    `/tmp/log/sc-station/mihomo.log`
  * `stop_service` — SIGTERM mihomo
  * 不接管路由表 (phase 2 才做透明代理), 默认走 sidecar 模式: mihomo
    监听 `7890/tcp` mixed-port, 用户路由器上别的设备手动设代理 (或
    者 LAN 用户在 phone/laptop 上设 system proxy → 路由 IP:7890).

Acceptance: 装 .ipk 在一台 x86_64 OpenWRT 23.05 VM, LuCI 菜单出现, 粘
订阅链接 + 启动, 用 phone 设代理 = 路由 IP 7890, 能 google.com.

## Phase 2 — 透明代理 + 分流

* `files/sc-station.init` 加 nftables / iptables hook:
  * 启动时 add TPROXY rule:
    `nft add rule inet sc-station mark set 1 meta mark 1 redirect to :7893`
    (mihomo tproxy port)
  * 停止时 rev 全删
  * uci option `tproxy_mode = 'redir'` / `'tproxy'` / `'off'` 让用户选
* CN 直连分流: mihomo config 加 `rule-providers` 拉 geoip-cn (Loyalsoldier
  /geoip release), CN IP 段全 DIRECT
* LAN 白名单 (uci list `bypass_macs` / `bypass_ips`) — 某些设备 (TV box
  / 智能家居) 不走代理
* DNS 劫持 — mihomo dns 模式 fake-ip, dnsmasq forward `*` 到 mihomo
  `:1053` (跟 GFW 环境一致, 让 dns-hijack 截获)

Acceptance: LAN 内任意设备 (不设代理) 访问 google.com 都走 VPN, CN IP
直连不绕道; LAN 白名单设备 (智能音箱 / TV) 不影响, 走 ISP 直连.

## Phase 3 — 多 arch CI + Release

* `.github/workflows/build.yml` matrix:
  * `x86_64` (x86/64 — 软路由 / 工控机 / VM)
  * `aarch64_cortex-a53` (R2S / R4S / 红米 AX6 / 等大多数 ARM 软路由)
  * `arm_cortex-a9_neon` (老 Marvell / Broadcom ARM)
  * `mipsel_24kc` (老 MTK / Atheros 4MB/16MB 廉价路由, 但 OpenWRT 23.05
    内存不一定够 mihomo, 实测了再说)
* Tag push `v*` 自动 attach .ipk 到 Release
* Mirror 给 immortalwrt / x-wrt 之类 fork (popular 中国社区) — 把 .ipk
  放他们的 third-party feed 让用户直接 `opkg install`

Acceptance: GitHub Release 页有 N×M 份 .ipk (N stations × M arches), 用
户去 Releases 选自己路由器 arch + brand 下来装.

## Phase 4 — 实测 + 用户文档

* x86_64 OpenWRT 23.05 软路由实测 (用 VirtualBox 跑 OpenWRT VM 当软
  路由,LAN 接物理 host)
* aarch64 R2S / 红米 AX6 等代表性硬件实测 (借朋友机器 / 自己买二手)
* 文档:
  * 装机指南 (LuCI 截图)
  * 故障排查 ("启动失败" / "无法连接订阅" / "LAN 设备没出口")
  * uci CLI 操作 (给 power user)
* 已知问题:
  * 老固件 (OpenWRT 21.02 以前) kernel 不支持 nftables TPROXY → 自动
    fallback iptables-legacy + REDIRECT (功能等价但配置不同)
  * 4/32MB 路由器内存不够 mihomo, 拒装 + 提示用户升级硬件

Acceptance: 三个不同硬件 + 至少一个用户社区 (V2EX / TG 群) 反馈 "装
上能用 + 速度对", 标 phase 4 done.

## Phase 5 (deferred) — Asuswrt-Merlin (梨鲜)

完全独立 repo `sc_merlin`,不在本 repo。Asus 闭源 SDK + Entware `/opt/`
分发 + user-scripts (nat-start / wan-event) 钩子。在 sc_openwrt phase 4
完工 + 拿到用户反馈之后启动。

预估工作量: 4-6 周 (跟 sc_openwrt 类似但 + Asus 兼容性测试 + 用户群
overlap 小一些不能直接复用反馈)。
