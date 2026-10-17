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
| 配置存储 | UCI (`/etc/config/sc-station`) | OpenWRT 标准, LuCI CBI 直接绑定 UCI。**用户态** (auth_token/enabled/selected_node) 升级保留 (conffile); **站点 identity** (端点/加密) 由 postinst 从非-conffile `station.env` 每次 (重)装刷新 (见 5.1.2-9) |

## 实测后对 decisions 的修正 (2026-06)

| 原计划 | 实际 | 原因 |
|---|---|---|
| CI 用 Docker OpenWRT SDK | **原生 SDK**(下 `openwrt-sdk-23.05.5`, 非 Docker) | CI runner 直接拉 SDK + feeds 更简单; feeds update 需带重试 + 显式查 `feeds/luci`(单 feed clone 失败照返 0) |
| TPROXY 用 inline nft redirect 示例 | **自建 `table inet sc_station`** 完整 TPROXY + DNS 劫持 | 照搬 OpenClash: 独立表 fw4 reload 冲不掉、start/stop 一句删干净; DNS 只劫 LAN 设备(prerouting), 本机 DNS(output)留真实上游不污染 |
| dnsmasq forward `*` 到 mihomo | **nft prerouting redirect** LAN :53 → mihomo :1053 | dnsmasq 全局转发会把本机 DNS 也劫成 fake-ip → 本机断网; nft 只劫 LAN 转发流量更干净 |
| x86_64 用 amd64 / v2 | **amd64-compatible** | 软路由 / VM 的 x86_64 可能没 v3/v2 微架构 → `v3 microarchitecture` 崩; compatible(v1 baseline)最稳 |
| login 同步拉订阅 | 登录只存 token, **节点改概览页 AJAX 后台拉** | 同步拉 YAML 走中间件慢几秒~十几秒, 登录页会"卡死" |
| 新版 ucode LuCI 兼容 | 一串坑: SimpleForm 要 `form()` 不能 `cbi()`; CSRF 用 `L.env.token` 不用 `context.urltoken`; `post()` 第一参必须**字符串方法名**不能传函数值(否则 ucodebridge `method=nil` 500); CBI `<button>` 必须 `type="button"`(否则提交表单整页重载打断 AJAX) | 23.05+ 是 ucode LuCI, 旧 Lua CBI 经 luci-compat 桥接, 多处旧写法在桥上是 nil/报错 |
| login 不走加密(Lua AES-GCM 太重)| **可选加密: Go 小工具 `sc-crypto` + sc-api `x-salt` 路径**(5.1.1-5) | cu.k 这种 `ENCRYPTED_REQUEST_ONLY=true` 的反扫描中间件对明文请求返 404,必须加密才能登录/拉订阅。busybox 无 GCM CLI → 按 arch 交叉编译**纯 stdlib** Go 助手(PBKDF2+AES-128-GCM,与 client/middleware 同套密钥),只为 `encryptRequests:true` 站点编,明文站点行为不变。crypto 已本地双向 + 同 IV 字节级验证 |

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

## Phase 1 — LuCI 主功能 + 登录式订阅获取 ✓

跟桌面 / 手机 client 流程对齐, **用户输账号密码自动拉订阅**, 不让用户
手动粘贴 OSS URL (用户记不住, UX 差).

* `model/cbi/sc-station/login.lua` (新增) — 登录页:
  * 用户名 / 密码 / 验证码 (panel 有 captcha 的话) 输入框
  * "登录" 按钮 → 调 `panelEndpoints[0]/api/v1/passport/auth/login` →
    拿 token → 调 `/api/v1/user/getSubscribe` 拿订阅 URL →
    写 UCI `sc-station.config.subscription_url` + `auth_token`
  * panel API 直连 **不走 AES-128-GCM 中间件加密** (Lua 实现 AES-GCM
    太重, 加密在中间件那一跳, panel API 是 plain HTTPS), 用 busybox
    `curl` + `jq` 即可
  * 登出按钮 → 清 UCI token
* `model/cbi/sc-station/overview.lua` — 已登录用户的主配置页:
  * 显示登录状态 (用户名 / 套餐到期 / 流量余量), 调 `/api/v1/user/info`
  * "刷新订阅" 按钮 — 重 fetch `/api/v1/user/getSubscribe`
  * "节点选择" 下拉 — 显示节点 + 国旗 + 延迟 (拉 mihomo `/proxies`)
  * "启动 / 停止" 大按钮 — procd `start sc-station` / `stop`
  * 当前状态行 (running / stopped / connecting)
  * **"高级模式: 手动粘贴 URL"** 折叠区 — 企业 / OSS manifest 直连
    场景兜底, 普通用户看不到 (跟登录互斥)
* `controller/sc-station.lua` — 加 admin auth + menu position +
  dispatch: 未登录 → 登录页, 已登录 → overview
* `files/sc-station.init` (procd):
  * `start_service` — 起 mihomo, redirect log to `/tmp/log/sc-station/
    mihomo.log`, respawn on crash
  * `stop_service` — SIGTERM mihomo
  * 不接管路由 (phase 2 才做透明代理), 默认 sidecar: mihomo 监听
    `7890/tcp` mixed-port, LAN 设备手动设代理 = 路由 IP:7890
* `files/sc-api.sh` (新增 shell 库) — `login()` / `get_subscribe()` /
  `refresh_user_info()` 调 panelEndpoints + token, LuCI Lua 通过
  `io.popen` 调它. 单独 shell file 方便手动 CLI 调试.
* mihomo binary fetch — build-station.sh 在 docker SDK 容器内 `curl -fL`
  下 mihomo Linux-<arch>, 复制进 package files/.

Acceptance: 装 .ipk 在 x86_64 OpenWRT 23.05 VM → LuCI 菜单出现 →
**输 SCloud 账号密码**登录 (跟桌面端用同一组), 看到节点列表 → 启动 →
LAN 设备手动设代理 = 路由 IP:7890, 浏览器能访问 google.com.

## Phase 2 — 透明代理 + 分流 ✓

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

**增强 (5.1.5-2) — 规则模式 / 全局模式切换**: 加 mihomo `mode` 切换。概览页
「代理模式」两个按钮热切换 (`PATCH mihomo /configs` 即时生效, 不重启 mihomo) +
UCI `proxy_strategy` 持久化 (冷启动 `prepare_config` 读它注入 `config.yaml`
`mode:`, 原来硬编码 `mode: rule`)。**规则模式** = 国内直连 / 国外走代理 (默认);
**全局模式** = 所有流量 (含国内) 都走代理, 并把内置 `GLOBAL` 选择器指到主节点组
(`controller set_mode` / `select_node` + `init restore_selected_node` 三处对齐),
使全局流量走用户选中的节点组。`action_status` 加 `strategy` 字段 (实时读 mihomo
mode) 供按钮高亮。纯 UI / 配置层, 数据平面 (tproxy/redirect/tun) 不变。

## Phase 3 — 多 arch CI + Release ✓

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

## Phase 4 — 实测 + 用户文档 ⏳ (进行中: CucuCloud VM 主链路已跑通)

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
  * **SNAPSHOT 固件装包报 "cannot find dependency jq / kmod-nft-tproxy /
    kmod-nft-socket"** (2026-06-07, 客户 rockchip/armv8 实例)。两个独立症状
    同一根因 = 依赖拉不到:
    - *登录失败 (空错误)* = **jq 没装**。sc-api.sh 全靠 jq 解析登录响应
      (`.data.auth_data`), 没 jq → 取空 → 误报 "登录失败:" (连 `.message`
      也是 jq 取的 → 错误信息也空)。
    - *三个依赖 cannot find* = 客户跑 **23.05-SNAPSHOT**, 我们按 **23.05.5
      stable** SDK 编。snapshot 的 **kmod feed 按内核版本轮换**, 客户装的旧
      snapshot 内核 (02.21.2024) 对应的 kmod 已从当前镜像删掉 → opkg 拉不到。
      (ca-bundle/curl/luci-*/ip-full 没报错 = 客户已装过, 不需重拉; 只有未装的
      jq + 2 kmod 要拉才暴露 feed 失配。)
    - **不是 arch 问题** —— rockchip/armv8 跟我们编译的 armsr/armv8 同 ABI
      (`aarch64_generic`), mihomo 也是 arm64, 都对。
    - **根治 = 让客户刷 OpenWRT 23.05.x stable** (跟我们编译目标一致, stable
      feed 不轮换, `opkg update && opkg install` 三个依赖都能装上)。留 snapshot
      的话只能 sysupgrade 到**最新** snapshot 让内核跟 feed 对齐再 opkg。
    - 代码侧改动 (5.1.1-2): **去掉 kmod-nft-socket 依赖** —— tproxy.nft 实测
      没用 `socket` 匹配 (只代理 LAN prerouting 转发, 无 output 链防环路),
      纯属多余依赖, 去掉省一个 kmod blocker。
    - **(5.1.2-2) 去掉 jq + kmod-nft-tproxy 两个硬依赖**: ① jq → 当时换
      `jsonfilter` 解析登录响应; ② kmod-nft-tproxy 从 DEPENDS 拿掉, 改 **运行时
      检查** (sc-station.init `service_started` 加载 nft 表后判 `nft list table
      inet sc_station` 在不在, 缺了 fail-open + 明确提示用户自己 `opkg install
      kmod-nft-tproxy`)。代理专用固件多半已把 nft_tproxy 编进内核, 不该让一个
      snapshot 上常拉不到的 kmod 把整个 .ipk 卡在装不上。
    - **(5.1.2-3) 再去掉 jsonfilter, JSON 解析改纯 busybox grep/sed** (2026-06-10,
      客户 Kmlab "LuCI Master" 自编固件 git-23.125 报 `login failed: unknown`)。
      根因: **精简/自编 snapshot 固件连 jsonfilter 都没装** → sc-api 取不到
      auth_data 也取不到 message → 回落 "unknown"。改: 加 `_sc_json_str` (sed 取
      字符串字段) + OSS/probe 用 `grep`, **jq 和 jsonfilter 都不依赖** —— busybox
      grep/sed 任何 OpenWrt 一定有。登录失败错误也从 "unknown" 改成给线索
      (空响应 / 贴响应头 80 字节)。本地样本 JSON 验过提取逻辑全对, bash -n 过。
    - **最终 DEPENDS = `+ca-bundle +curl +luci-base +luci-compat +ip-full`** ——
      无 jq、无 jsonfilter、无任何 kmod, 任何 OpenWrt (官方/snapshot/自编) 都能
      装上, 不再被依赖卡死。
    - 唯一残留 jq: sc-station.init 冷启动恢复 selected node 的 `/proxies` 查询
      (`to_entries | max_by` 找成员最多的 Selector + `@uri` 编码, grep/sed 做不了
      max)。**这条非核心路径** —— jq 没装时 group 取空 → 直接 return 静默跳过,
      不影响登录/连接/接管。动它有前科 (影响 LAN 连通), 留着安全降级。
    - ⚠️ 真机未验: 需在客户那种精简固件上验证装得上 + 登录 (grep/sed 解析) +
      连得通 + 接管流量。
    - **(5.1.2-4 ~ -8) 加密站点 / 接管模式 / apk**: -4 sc-crypto wrong-arch 报人话
      不喷 ELF 乱码; -5/-6 无 nft 回退 iptables REDIRECT (兼容模式, 不动默认路由)
      + kmlab 补 `encryptRequests:true` (km.k 加密中间件); -8 刷新订阅失败真因不再
      被 `2>/dev/null` 吞 + **aarch64_cortex-a53 apk 支持** (ImmortalWRT snapshot
      rockchip/armv8) + **GitHub Actions 手动构建 CI** (`.github/workflows/
      build.yml` 矩阵版, Actions 页选 station+arch 点构建, apk SDK 装
      `python3-pyelftools`; 产物**发 Release** 不用 artifact——artifact 占账号存储
      配额高频构建会塞满; `build.yml` 升级成 apk+ipk 矩阵后删了临时的
      `build-openwrt.yml`)。
    - **(5.1.2-9) 升级 conffile 保留 → identity 不刷新的修复** ⭐: `/etc/config/
      sc-station` 是 conffile, 用户登录 (写 auth_token) 后 opkg/apk 升级**保留旧
      值** → 新 build 烧的端点 / `encrypt_requests` **在升级机器上不生效**。最坑
      的是 kmlab: 5.1.2-6 才给它加 `encrypt_requests=1`, 老用户升级保留旧 conffile
      → 登录仍走明文 → km.k 加密中间件反扫描返 **404** (用户报 "5.1.2-7 还是
      404")。修: build-station.sh 另写**非 conffile** `files/station.env` (identity:
      brand/端点/sec_password/encrypt_requests), Makefile 装到 `/usr/lib/sc-station/
      station.env` (每次升级必覆盖), **postinst 每次 (重)装 source 它 `uci set`
      刷新 identity 到 UCI**, 保留用户态。已 404 客户装这版即自愈。附带:
      sc-station.init 生命周期/状态信息 `echo>&2` → `logger` (`sc_log`), 不再在装包
      时被包管理器当 "错误" 显示 (用户报装 69cloud 弹 "disabled in UCI" /
      "controller 未就绪", 其实是正常状态 / fail-open, 现进 `logread`)。
    - ⚠️ 真机未验 (5.1.2-9): 需验**升级**场景 (老 conffile + 装新包 → `uci show
      sc-station` 里 encrypt_requests/端点已刷新成当前 build 值 + auth_token 仍在) +
      kmlab 升级后登录不再 404 + 装包对话框不再弹 "错误"。
    - **(5.1.2-10) 节点选择器要多次刷新页面才出现节点的修复**: overview.lua 初次进
      页面 `scLoadNodes()` 用 retriesLeft=0 (一拉 /proxies 到空就显示"无可选节点"),
      但登录 / "保存并应用" / 启动后页面重载时 mihomo 才刚 (重)启动, /proxies 要几秒~
      十几秒才 ready → 用户得反复刷新页面碰运气 (用户报"已获取但刷新没节点")。改初次
      `scLoadNodes(15)` 带 30s 轮询 (重试逻辑早有, 刷新按钮就用 15, 只初次加载漏了)。
      ⚠️ 若节点**始终**不出现 (非"慢") = mihomo 没稳定起来 (查 `logread -e sc-station`,
      多半架构不符 / 配置炸 / 端口占用)。
    - **69cloud (及同款) `encryptRequests` 缺失**: 服务端 `ENCRYPTED_REQUEST_ONLY=true`
      但 station.json 没 `encryptRequests:true` → 客户端明文请求被反扫描 404 (跟 kmlab
      5.1.2-6 同款漏配, 用户实测关掉服务端加密即可登录)。决策待定: 加 encryptRequests
      (全端重 build, 保留服务端反扫描) vs 服务端保持关 (省事, 失反扫描)。

Acceptance: 三个不同硬件 + 至少一个用户社区 (V2EX / TG 群) 反馈 "装
上能用 + 速度对", 标 phase 4 done.

## Phase 5 — Asuswrt-Merlin (梨鲜) → 独立 repo `sc_merlin` (已启动)

完全独立 repo `sc_merlin`,不在本 repo。Asus/Merlin 闭源固件: nvram 而非 UCI、
`/jffs/scripts/` user-script(`nat-start` / `services-start` / `firewall-start`)
钩子、iptables 而非 nftables、Entware `/opt/` 分发、ASUS web UI addon 框架而非
LuCI。复用本 repo 的 `sc-api.sh` 登录/订阅逻辑 + station schema,数据平面(iptables
TPROXY)与 UI 层重做。phase 0 设计见 `sc_merlin/docs/design.md`。

预估工作量: 4-6 周 (跟 sc_openwrt 类似但 + Asus 兼容性测试 + 用户群
overlap 小一些不能直接复用反馈)。
