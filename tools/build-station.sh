#!/usr/bin/env bash
# Build sc-station-<slug>_<version>_<arch>.ipk for one (station, arch).
#
# 跑 OpenWRT SDK Docker 容器, fetch mihomo binary, sed Makefile 替换
# brand/station, 然后 make package/sc-station/compile. 出来的 .ipk
# copy 到 release/.
#
# Usage:
#   tools/build-station.sh <slug> <arch>
#
# Examples:
#   tools/build-station.sh scloud x86_64
#   tools/build-station.sh mantouyun aarch64_cortex-a53
#
# Pre-req: docker + jq. CI ubuntu-22.04 runner 都自带, 本地装 docker
# 跟 `apt install jq`.

set -euo pipefail

if [ $# -lt 2 ]; then
    echo "Usage: $0 <station-slug> <arch>" >&2
    echo "  station-slug: scloud / mantouyun / ..." >&2
    echo "  arch: x86_64 / aarch64_cortex-a53 / arm_cortex-a9_neon / ..." >&2
    exit 2
fi

STATION="$1"
ARCH="$2"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

JSON="stations/$STATION/station.json"
[ -f "$JSON" ] || { echo "stations/$STATION/station.json not found" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq not found" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl not found" >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { echo "tar not found" >&2; exit 1; }

BRAND="$(jq -er .brand "$JSON")"
NAME="$(jq -er .name "$JSON")"
# **用 apiEndpoints (中间件) 而不是 panelEndpoints (panel 直连)** —— panel
# 直连地址(如 11.mantouyun.xyz)的 /api/v1 被 nginx 挡返 404(实测确认), 真正
# 的 Xboard API 走中间件(如 nmt.api.97nr.com, 实测明文转发 JSON 200)。跟
# Flutter 桌面/手机客户端一致(它们也是用 OSS-discovered/apiEndpoints, 从不
# 直连 panelEndpoints 调 API)。变量名沿用 PANEL_URL 但实际是 API base。
PANEL_URL="$(jq -er '.apiEndpoints[0]' "$JSON")"
# ossUrls (逗号分隔) — sc-api.sh 运行时拉 OSS manifest 动态发现端点 (跟
# Flutter OssManifestResolver 一致): 运营方换中间件地址只更新 OSS 上的
# hi.json, 不用重发 .ipk。OSS 全挂才 fallback 到 panel_url (apiEndpoints[0])。
OSS_URLS="$(jq -er '.ossUrls | join(",")' "$JSON" 2>/dev/null || echo '')"
# apiEndpoints / panelEndpoints 全部 (逗号分隔) — sc_api_resolve_panel 的候选链
# (OSS → api → panel)。panel 直连作 last resort: 加密中间件 (要 x-salt) sc-api.sh
# 明文用不了时, 回落到明文 panel。
API_ENDPOINTS="$(jq -er '.apiEndpoints | join(",")' "$JSON" 2>/dev/null || echo '')"
PANEL_ENDPOINTS_CSV="$(jq -er '.panelEndpoints | join(",")' "$JSON" 2>/dev/null || echo '')"
# 加密支持 (cu.k 这种只认 x-salt 的反扫描中间件): station.json encryptRequests=true
# 的站点烧 sec_password + encrypt_requests=1 进 UCI, 并交叉编译 sc-crypto 助手。
# 明文站点 encryptRequests 不设/false → encrypt_requests=0, 不编译助手。
ENCRYPT_REQUESTS="$(jq -er '.encryptRequests // false' "$JSON" 2>/dev/null || echo false)"
SEC_PASSWORD="$(jq -er '.secPassword // ""' "$JSON" 2>/dev/null || echo '')"
# phase 1 — global version. phase 3 改读 root VERSION file 或 git tag.
VERSION="${VERSION:-5.1.6}"
# RELEASE 每次改完重 build 都 +1, 不然 opkg 看同版本号 (VERSION 还是 5.0.0)
# 会拒绝覆盖 ("已是最新"), 用户得 --force-reinstall。bump 后 opkg / LuCI 软件页
# 正常识别升级。
#   1 = 初版 / 2 = form() 修表单令牌 + sc-api auth_data
#   3 = overview 页 urltoken nil 崩溃修复 (新版 ucode LuCI 兼容)
#   4 = sc-api OSS 端点发现 (修烧死 apiEndpoints 失效就登不了)
#   5 = probe 改看 body .data 不看状态码 (Xboard 变种 404 也算成功的反扫描坑)
#       + 候选加 panelEndpoints (加密中间件用不了时回落明文 panel 直连)
#   6 = _sc_api_curl 去 -f (login/订阅实际请求也别被 404 反扫描误杀, 这是
#       login HTTP failed 真因) + resolve fallback 回第一个候选 (不是死的
#       apiEndpoints[0]) + 修 login.lua cmd_sub panel nil 崩
#   7 = controller 顶层改动态 dispatch (action_main 每次读 auth_token redirect),
#       修 indexcache 缓存导致"登录成功也跳回登录页"
#   8 = mihomo amd64→amd64-compatible (修 x86_64 v3 微架构"can only run on v3"崩)
#       + 订阅逻辑重写 (取稳定 subscribe token 不取 5 分钟过期 url, clash.meta UA
#       拉 YAML 存本地缓存, 启动读本地不再拉网络 → 修 403) + TUN 透明代理默认
#       (auto-route 接管全 LAN 零配置) + 点启动自动 enabled=1 + brand 标题 + 隐藏订阅 URL
#   9 = Makefile +ip-full (auto-route 用 ip rule/route 配策略路由, busybox ip
#       功能不全会静默失败 = TUN 接口在但不接管流量; 调研 OpenClash/nikki 发现)
#  10 = 登录失败也进概览页(手动刷新, 不卡登录页) + overview"已获取"判断改看
#       subscribe.yaml 文件(不看废弃 subscription_url) + logout 改 call 接受
#       GET(修点退出跳 405)
#  11 = 修 mihomo 起不来真因: prepare_config strip panel 重复 top-level key
#       (否则我们的 override + panel config 同名 key 重复, mihomo yaml.v3 报
#       "mapping key already defined" 启动即崩日志空), 用 panel 的 fake-ip dns
#       不再注入自己的; fetch_yaml 改 curl -o 文件 + grep (busybox ash case 大
#       body 假阴性 = "no proxies" 误报真因)
#  12 = phase 2 完全照搬 OpenClash: 自写 nft TPROXY (table inet sc_station) +
#       dnsmasq DNS 劫持 (不用 mihomo 内置 TUN) + 完整 fake-ip DNS 国内外分流
#       + ship geodata (修 MMDB invalid 国内卡) + 依赖换 kmod-nft-tproxy/socket
#  13 = login/fetch 共享一次 resolve (login 输出 token+panel, fetch/refresh 复用
#       resolved_panel) — 修二次 resolve 偶发 fallback 加密 cu.k 导致节点间歇
#       "未获取"/刷新无用 (非 5 分钟校验)
#  14 = dnsmasq drop-in 去掉 cache-size (跟主配置 UCI cachesize 重复, dnsmasq 报
#       "illegal repeated keyword" 整个起不来 = 全屋 DNS 挂), 改 UCI 设 cachesize=0
#  15 = action_status 改 controller 端口探测 (pgrep 在 respawn 间隙误判"已停止",
#       端口被 listen 才是 mihomo 真在跑; 真机实测 pgrep 空但 9090 被占)
#  16 = fetch_to_file 重试 3 次 (panel 新登录后订阅有几秒生成延迟, 第一次
#       getSubscribe/client/subscribe 拿空 → 节点"未获取", 退出重登才好)
#  17 = start_service 先 killall 残留 mihomo (手动跑测试/上次没退干净占端口 →
#       新实例 controller 撞 9090 起不来 → service_started fail-open 跳过装规则)
#  18 = overview UI 简化 (去无效接管模式选项 + 端口) + 节点选择器 (JS 拉 mihomo
#       /proxies 经 controller action_proxies 中转, 下拉切换 PUT /proxies/<group>)
#  19 = 刷新节点先停 mihomo 恢复 DNS 再拉 (mihomo 跑着时 dnsmasq 把中间件域名也
#       fake-ip 劫持 → 本机 curl 拉不到 = 刷新失败), 拉完重启
#  20 = 节点选择冷启动恢复 (init service_started 读 UCI selected_node, 找 Selector
#       group PUT 切回, 否则 mihomo/路由器重启回默认节点)
# === VERSION 5.0.0 → 5.1.0, RELEASE 重置 1 ===
#   5.1.0-1 = 5.0.0-20 基础 + 三增强: LAN bypass 白名单 (nft set + DynamicList UI)
#       + 节点延迟显示 (group/delay 测速, 选择器 option 显示 ms) + 路由器本机走代理
#       开关 (route_self → nft output 链 + mihomo routing-mark 0x163 防环路)
#   5.1.0-2 = bypass DNS 修复 (bypass 设备 53 DNAT 到真实 DNS 223.5.5.5, 否则流量
#       直连了但 DNS 还 fake-ip → 连假地址断网) + action_status pgrep -x→-f
#       (busybox pgrep -x 拿 /usr/bin/sccore 全路径比, 匹配不上 "sccore" 误判已停止)
#   5.1.0-3 = 修关"启用"开关后 LAN 全断网真 bug: LuCI reload 时 procd 停 mihomo 但
#       不调 stop_service → nft/ip rule 残留, 流量被死规则抓去 tproxy 到没了的 mihomo
#       → 断网。修: start_service enabled=0 时强制 cleanup + 加 service_stopped 钩子兜底
#   5.1.0-4 = DNS 劫持改用 **nft 重定向** (dns_nat 链只劫持 LAN 设备 53→mihomo,
#       本机 DNS 是 output 流量不经 prerouting、走 dnsmasq 真实上游不动) — 修
#       route_self=0 时本机也被 dnsmasq 全局转发劫持成 fake-ip 而断网 (用户点破)。
#       去掉 dnsmasq drop-in 那套 (cleanup_dnsmasq 只清旧版残留); mihomo dns listen
#       0.0.0.0 (让 redirect 的包能到)
#   5.1.0-5 = 节点选择器健壮性 + 真机诊断修正。**实测真相**(CucuCloud VM):
#       ① 节点组名就叫 "CucuCloud"(47 成员), 排序在 GLOBAL 前, 切换 API 手测
#          PUT 204 + now 真变 = mihomo/命令格式本来就对; 所谓"切了又弹回自动选择"
#          多半是旧 UI 不刷新下拉 + 用 ping 域名测(fake-ip 下 ping 必失败)的错觉。
#       ② "加白名单后 LAN 断网"同样是 ping 错觉: 开代理时域名被 fake-ip 解析成
#          198.18.x.x, ping(ICMP 不走 tproxy)必失败但 TCP 正常; 关启用走真实 DNS
#          ping 才通 → "开断关通"跟白名单无关。
#       本版改动(防御性 + UX, 非"修一个崩"): a) scLoadNodes/restore 取**成员最多的
#       非 GLOBAL Selector**(防某品牌主组名排 GLOBAL 之后时"取第一个"误命中内置
#       GLOBAL); b) 下拉框**过滤 Xboard 订阅信息/广告假节点**(剩余流量/套餐到期/
#       官网频道, all[3..5] 实测就是这些, 选了连不通); c) select_node 拿真实
#       http_code 判成败(失败不存 selected_node, UI 显码); d) 切换成功后自动刷新
#       下拉确认 now 真变(不再静默"回弹")。
#   5.1.0-6 = **修所有 POST 按钮 500 (start/stop/refresh/select_node/group_delay)**。
#       真机 500 报错锁定 `ucodebridge.lua:46: attempt to concatenate 'method' (nil)`:
#       新版 ucode LuCI(23.05+) 把 Lua action 经 ucodebridge 按**字符串名**桥接
#       (lcall.call(modname, method, ...)), 而这些 entry 写成 `post(action_xxx)`
#       传的是**函数值**不是名 → method=nil → 500, 动作根本没执行 (服务在跑是开机
#       自启, 不是 UI 启动的)。GET 的 status/proxies 用 `call("action_status")` 字符串
#       名所以一直正常。修: 5 个 `post(函数)` → `post("函数名")` 跟 call 对齐。这是从
#       phase 1 就潜伏的 bug, 旧纯 Lua LuCI 容忍函数值、ucode 版必须字符串名才暴露。
#   5.1.0-7 = **修按钮点了页面瞬间重载打断 AJAX**。RELEASE 6 修好 POST 后, 客户实测
#       测延迟"测速中一瞬间没反应, 中断加载反而显示完成"——经典坑: overview 的 5 个
#       `<button onclick=...>` 都在 CBI 的 <form> 里, 不写 type 默认 type=submit, 一点
#       就**提交表单→页面重载**, 把正在跑的 fetch 打断 (15s 的 group_delay 必被打断),
#       按 Esc 中断重载反而让 fetch 跑完显示。修: 5 个 button 全加 `type="button"`
#       (刷新节点/切换/测延迟/启动/停止), 只跑 onclick 不提交表单。login.lua 的提交
#       按钮是 SimpleForm 真提交、不动。
#   5.1.0-8 = 登录提速 + UI 体验 (客户反馈):
#       ① **登录不再卡死**: login.lua 原来同步 io.popen 拉节点 YAML (走中间件慢几秒~
#          十几秒) 才 redirect → 登录页"卡死无反应"。改成登录只存 token+resolved_panel
#          立即进 overview; 节点改由 overview 进页面后**自动 AJAX 调 refresh_subscribe**
#          拉 (复用已存 panel+token, 不再二次 resolve), 页面显示"正在获取节点…"拉完翻
#          "已获取" (action_status 加 has_nodes 字段供轮询)。subscribe_token 不再存
#          (本来没人读)。② 去掉"启用"开关的"关闭后 mihomo 退出 (无需卸载)"说明文字。
#          ③ **测延迟结果 localStorage 持久化** (按组存), 刷新页面后 scLoadNodes 读回
#          继续显示各节点 ms, 不用重测; 测速完成即存。
# === VERSION 5.1.0 → 5.1.1, RELEASE 重置 1 (跟全家桶统一版本号) ===
#   5.1.1-1 = 统一版本号 5.1.1, sc_openwrt 本身无功能改动 (跟 client/android/mac/
#       win7/linux 对齐)。opkg 看 5.1.1 > 5.1.0 正常识别升级。
#   5.1.1-2 = **去掉没用的 kmod-nft-socket 依赖** (2026-06-07)。客户
#       rockchip/armv8 在 23.05-SNAPSHOT 上装包报 "cannot find dependency jq /
#       kmod-nft-tproxy / kmod-nft-socket" + 登录失败 (空错误)。诊断:
#       ① 登录失败 = jq 没装 (sc-api.sh 用 jq 解析登录响应 .data.auth_data,
#          没 jq → 取空 → 误报"登录失败:");
#       ② 三个依赖装不上 = 客户跑 snapshot, 我们按 23.05.5 stable SDK 编;
#          snapshot 的 kmod feed 按内核轮换, 旧 snapshot 内核 (02.21.2024) 对应
#          的 kmod 已从当前镜像删掉 → cannot find。**根治 = 客户刷 23.05.5
#          stable** (跟我们编译目标一致, feed 不轮换, 三个依赖都能 opkg 装)。
#       本次代码改动: tproxy.nft 实测**没用** `socket` 匹配 (只代理 LAN
#       prerouting 转发, 无 output 链防环路), 所以 kmod-nft-socket 是多余依赖,
#       去掉省一个 kmod blocker。jq + kmod-nft-tproxy 仍是必需 (jq→jsonfilter
#       去 jq 依赖另议, 涉及 init 的 /proxies 节点选择复杂查询, 要真机测)。
#   5.1.1-3 = **修登录失败错误信息一片空白** (2026-06-07)。login.lua 用
#       io.popen 跑 sc-api, 只抓 stdout; sc-api 错误走 stderr, 加上 `&&` 链
#       在 printf 前就断了, 失败时 result 空 → UI 永远 "登录失败:" 后面空白,
#       真因全丢, 没法排错。改成 `{ 整条链; } 2>&1` 把 stderr 并进 stdout,
#       失败时 result 带上 "sc-api: ..." 真因。**这只是让错误可见, 不是修
#       登录本身** —— 客户有 jq 还登录失败, 真因要等这版把错误显示出来
#       (或 SSH 手动跑 sc_api_login 看 stderr) 才能定位。
#   5.1.1-4 = **修两个 DNS bug** (2026-06-08, CucuCloud 客户真机日志确诊)。
#       ① 停服务后 baidu 等国内站打不开: 国内域名走了 fake-ip, LAN 设备缓存
#          的 198.18.x 假 IP 在停服务 (tproxy 规则删掉) 后没了路由就废 →
#          打不开。修: fake-ip-filter 加 geosite:cn + geosite:private, 国内
#          域名解析真实 IP (它们本来就 DIRECT), 停服务后照常能连 (对齐 OpenClash)。
#       ② 运行时国外 DIRECT 域名 "dns resolve failed: couldn't find ip"
#          (日志里 microsoft.com 等): nameserver-policy 的 geolocation-!cn
#          用了 1.1.1.1 / 8.8.8.8 DoH, 在国内被墙 mihomo 直连超时。改用国内
#          可达的 doh.pub / alidns DoH。
#       ⚠️ DNS 改动敏感, 必须真机验 (国内站直连 + 国外站走代理 + 停服务不断网)。
#   5.1.1-5 = **两件** (2026-06-08):
#       ① 节点选择器刷新后自动出现 (overview scLoadNodes 加重试轮询)。刷新节点
#          后 mihomo 后台重启 (start&) 要几秒~十几秒, /proxies 这期间空, 之前
#          scLoadNodes 拉一次空就显示"无可选节点"要用户手动刷新页面。改成刷新成功
#          后 scLoadNodes(15) 轮询 (2s 一次, 最多 30s), 等内核起来自动填充节点。
#       ② **加密请求支持** (cu.k 这种 ENCRYPTED_REQUEST_ONLY=true 的反扫描中间件):
#          新增 Go 小工具 sc-crypto (tools/sc-crypto, 纯 stdlib PBKDF2 内联 +
#          AES-128-GCM, 跟 middleware/client 同套 key=PBKDF2(pw,pw,10000,16))。
#          按 arch 交叉编译静态二进制 (跟 mihomo 一样, 只为 encryptRequests=true
#          站点编), Makefile 条件 install /usr/bin/sc-crypto。sc-api.sh 加密路径:
#          每个请求带 x-salt (随机 IV), POST body AES-128-GCM 加密, 真实 path,
#          query 明文 (中间件容忍), 不发 x-encrypt-response → 响应明文照旧解析。
#          login.lua / controller(refresh) 读 UCI encrypt_requests=1 时调
#          sc_api_enable_crypto。build 烧 sec_password + encrypt_requests 进 UCI。
#          **crypto 已本地双向验证: helper 加密 middleware 能解、middleware 加密
#          helper 能解、同 IV 密文字节一致** (verify-before-build)。**真机未验**:
#          需对 cu.k 设 ENCRYPTED_REQUEST_ONLY=true 后 op 客户端登录/拉节点全通。
#          明文站点 encrypt_requests=0 不编译 sc-crypto, 行为完全不变。
# === VERSION 5.1.1 → 5.1.2, RELEASE 重置 1 (跟全家桶统一版本号) ===
#   5.1.2-1 = 统一版本号到 5.1.2 (跟 client/android/mac/win7/linux 对齐),
#       sc_openwrt 本身无功能改动。opkg 看 5.1.2 > 5.1.1 正常识别升级。
#   5.1.2-2 = **去掉 jq + kmod-nft-tproxy 硬依赖, 修 snapshot/自编固件装不上**
#       (2026-06-09, 客户 Kiddin' 自编固件 NanoPi R4SE 内核 5.15.148)。snapshot
#       的 kmod 源按内核版本轮换, 旧内核的 kmod-nft-tproxy 从当前镜像删了 →
#       "cannot find dependency kmod-nft-tproxy"; jq 也因 liboniguruma 装不上。
#       这俩硬依赖把 .ipk 整个卡在装不上。改: ① sc-api.sh 全部 jq → jsonfilter
#       (OpenWrt base 自带); ② Makefile DEPENDS 去掉 +jq +kmod-nft-tproxy;
#       ③ kmod-nft-tproxy 改 init service_started 运行时检查 (加载 nft 表后查表
#       在不在, 缺了 fail-open + 报错让用户自己装)。代理专用固件 tproxy 一般已
#       编进内核, 直接能用。init restore_selected_node 还留 jq (jsonfilter 做不
#       了 max + @uri), jq 没装时静默跳过冷启动恢复 (可接受降级)。
#       ⚠️ 真机未验: 需在该客户固件上验证装得上 + 登录 + 连得通 + 接管流量。
#   5.1.2-3 = **JSON 解析从 jsonfilter 换成纯 busybox grep/sed** (2026-06-10,
#       客户 LuCI Master 自编固件 Kmlab 报 "login failed: unknown")。5.1.2-2 用
#       jsonfilter 替 jq, 但**精简/snapshot 固件连 jsonfilter 都没装** → sc-api
#       取不到 auth_data 也取不到 message → "unknown"。改: 加 _sc_json_str (sed
#       取字符串字段) + OSS/probe 用 grep, **jq 和 jsonfilter 都不依赖**, busybox
#       grep/sed 任何 OpenWrt 一定有。附带: 登录失败错误从 "unknown" 改成给线索
#       (空响应 / 贴响应头 80 字节), 方便排错。本地用样本 JSON 验过提取逻辑全对。
#   5.1.2-4 = **sc-crypto wrong-arch 失败给人话, 不喷 ELF 乱码** (2026-06-14,
#       CucuCloud 客户 LuCI Master R9.12.31 登录页满屏 "/usr/bin/sc-crypto: line N:
#       ELF...not found ... unterminated quoted string")。根因: 装的 .ipk 是给别的
#       CPU 架构编的 (sc-crypto 是 wrong-arch ELF, execve ENOEXEC → busybox 把 ELF
#       字节当 shell 脚本跑 → 乱码喷进 LuCI)。PKGARCH:=all 让 opkg 不查 CPU 架构,
#       所以装得上但跑不了。改: sc_api_enable_crypto 在 `-x` 之外**实跑 `sc-crypto
#       salt` 探一下能否执行**, 不行就报 "架构不符, 按 opkg print-architecture 重
#       build", crypto 保持关 (回落明文); encrypt 调用也加 2>/dev/null 兜底。**注意:
#       这只把乱码变人话 —— 真正的修法是按客户设备 CPU 架构重 build 整个包** (mihomo
#       同样 wrong-arch 起不来)。build-station SDK 现仅支持 x86_64 + aarch64_generic。
#   5.1.2-5 = **无 nft 内核自动回退 mihomo 内置 TUN (照搬 OpenClash)** (2026-06-17,
#       kmlab 客户 iptables 系老固件: `nft: command not found` → 我们的 nft TPROXY
#       表加载失败 fail-open 不接管流量; 但他装了 kmod-tun + /dev/net/tun 在,
#       OpenClash 在这种内核上跑 Fake-IP TUN 正常)。根因: 我们**只实现了 nft
#       TPROXY**, 硬依赖 nft(_tproxy); OpenClash 有 TUN/REDIRECT 退路。修:
#       sc-station.init 加 sc_tproxy_supported() 启动前探测 (nft 命令在 + tproxy
#       表达式内核接受); 不支持 → prepare_config 注入 mihomo `tun.enable:true +
#       auto-route + auto-redirect:false(它要 nft) + dns-hijack`, service_started
#       跳过 nft, 靠 mihomo auto-route(iproute2) 接管 LAN。支持 → 原 nft TPROXY 路
#       径不变。⚠️ 真机未验: 需在该 iptables 固件上验 TUN 起来 + LAN 设备出网 +
#       停服务路由清干净 (mihomo SIGTERM 自清 auto-route)。
#   5.1.2-6 = kmlab 补 encryptRequests:true (2026-06-18)。kmlab 的 km.k 是加密
#       中间件 (跟 cucucloud 的 cu.k 同款), 但 sc_openwrt 的 station.json 当初
#       **漏了 encryptRequests** → build 不编 sc-crypto → OpenWrt 客户端只能明文
#       → 服务端 ENCRYPTED_REQUEST_ONLY=true 时被 km.k 反扫描 404。补上后**必须带
#       Go 重 build** 才会编 sc-crypto (没 Go → exit 1), OpenWrt 才能加密登录。
#       **只 OpenWrt 端需要这个字段** —— Flutter 端 (Win/Mac/Linux/Win7/Android)
#       **不读 encryptRequests**, 靠 xboard_client.dart `_probeEncrypted` 探测端点
#       自动决定加不加密 (cucucloud 同样没这字段却能加密)。所以 Flutter 端 kmlab
#       **早就能跟 ENCRYPTED_REQUEST_ONLY=true 工作, 无需改、无需重 build**。
#       ⚠️ 部署: **只重 build + 部署 OpenWrt 这一端** (带 Go); 桌面/手机端不动。
#       全端都加密后 (OpenWrt 部署完即可) 再把服务端 ENCRYPTED_REQUEST_ONLY 调回
#       true; 测试期服务端先保持 false (km.k 同时收明文+加密, 不影响在用客户端)。
#   5.1.2-7 = **无 nft 回退改 iptables REDIRECT (兼容模式), 不再用 TUN; 加可选模式**
#       (2026-06-18, kmlab 客户实测 5.1.2-5 的 TUN 回退不行: 选了节点也连不上网、
#       节点列表一会显示一会不显示 —— TUN 的 auto-route 改默认路由, mihomo 在这老
#       内核上 TUN stack 不稳 → controller 飘 → 整机断网)。客户 OpenClash 用的就是
#       Redir-Host 兼容模式 (iptables REDIRECT)。改: ① 数据平面三选一 tproxy /
#       redirect / tun, UCI proxy_mode + LuCI「接管模式」下拉可选; ② proxy_mode=auto
#       (默认) = 有 nft tproxy 用 tproxy, 否则用 **redirect** (绝不自动 tun); ③ 新增
#       setup_redirect/cleanup_redirect (iptables nat: PREROUTING 把 LAN TCP 重定向
#       到 redir-port、:53 重定向到 mihomo DNS; 私网/保留网段 bypass; 只动 nat 自建
#       链不碰默认路由, 失败/停服务不整机断网); prepare_config 按模式注入
#       redir-port/tproxy-port/tun 块。tun 仍保留但只在用户显式选时用。
#       ⚠️ 真机未验: 需在该 iptables 固件验 redirect 下 LAN 设备 TCP 出网 + 节点列表
#       稳定 + 停服务恢复直连。
#   5.1.2-8 = 刷新订阅失败的真因终于能看到: controller action_refresh_subscribe 的
#       fetch 链原来 `2>/dev/null` 吞掉 sc-api stderr + 失败只回 502 空消息 → 客户
#       卡"获取节点中"看不到真因 (login.lua 早改 {...} 2>&1, refresh 漏了同款)。改:
#       cmd 整链 {...} 2>&1 捕获错误 + 失败回 JSON {ok:false,error}; overview scRefreshSub
#       JS 读 j.ok/j.error 显示真因; sc-api fetch_yaml 区分"空 body(端点/DNS/token)"
#       vs"有 body 无 proxies(套餐/订阅为空)"。(诊断 kmlab rockchip/armv8 登录OK 但无
#       subscribe.yaml: 内核装在 /usr/bin/sccore 没缺, km.k 加密不背锅, 是订阅数据链
#       静默失败 + 错误被吞看不到。真因待客户重 build 5.1.2-8 后看 LuCI 提示。)
#   5.1.2-9 = **kmlab 升级后仍 404 的真因 = conffile 保留**: /etc/config/sc-station
#       是 conffile, 用户登录写过 auth_token 后, opkg|apk 升级**保留旧 conffile** →
#       5.1.2-6 给 kmlab 新加的 encrypt_requests=1 在升级机器上不生效 → 登录仍走明文
#       → km.k 加密中间件反扫描返 404 (用户报 "5.1.2-7 还是 404")。修: build-station.sh
#       另写**非 conffile** 的 files/station.env (identity: brand/端点/sec_password/
#       encrypt_requests), Makefile 装到 /usr/lib/sc-station/station.env (每次升级必
#       覆盖), postinst 每次 (重)装 source 它 uci set 刷新 identity 到 UCI, 保留用户态
#       (auth_token/enabled/selected_node)。已 404 的客户装这版即自愈。
#       附带: sc-station.init 生命周期/状态信息 echo>&2 → logger (sc_log), 不再在装包
#       时被包管理器当 "错误" 显示 (用户报装 69cloud 弹 "disabled in UCI"/"controller
#       未就绪", 其实是正常状态/fail-open, 现进 logread 不污染装包对话框)。
#   5.1.2-10 = **节点选择器进页面要多次刷新才出现节点的修复**: overview.lua 初次
#       进页面调 scLoadNodes() 用的 retriesLeft=0 (一拉 /proxies 到空就放弃显示
#       "无可选节点")。但登录 / "保存并应用" / 启动后页面重载时 mihomo 才刚被
#       (重)启动, controller /proxies 要几秒~十几秒才 ready → 用户得反复刷新页面
#       碰运气才看到节点 (用户报"显示已获取但刷新没节点, 多次刷新才出现")。改: 初次
#       scLoadNodes(15) 带 15×2s=30s 轮询 (重试逻辑早有, 刷新按钮 scRefreshSub 就用
#       15, 只是初次加载漏了带)。ready 立即显示, 不用手动刷。
#   5.1.2-11 = **client/subscribe 间歇空 → 拉节点重试 3→6 次 + 超时 25→40s**: kmlab
#       客户真机诊断 (sh 复现, 绕开 zsh): getSubscribe 稳、节点 YAML 也能拉到 (24KB
#       真节点), 但 client/subscribe (经 km.k 加密中间件) **间歇性返回空** —— 第一次空、
#       重试即成功。客户卡"正在获取节点"= 连续撞空 + 旧版 fetch_to_file 只重试 3 次不够
#       → subscribe.yaml 一直没写成 → 服务起不来。改 6 次 (空响应是快速返回非超时, 最坏
#       ~20s, LuCI 刷新扛得住) + fetch_yaml curl --max-time 25→40 (兜底慢生成)。
#       临时解法 (不重装): 手动 `sh -c '. sc-api.sh; ...fetch_to_file ... /tmp/t.yaml'`
#       拉到后 cp 到 /etc/sc-station/subscribe.yaml 再 restart。
#
#   ===== 5.1.3 (VERSION 5.1.2→5.1.3, RELEASE 重置 1) =====
#   5.1.3-1 = **登录错误信息解码 \uXXXX → 中文** + 新增 66jsq 站点。Xboard/PHP
#       json_encode 默认把中文 message 转义成 \uXXXX, login.lua 之前原样拼进 m.message
#       → 登录页显示 "登录失败: " + 一串反斜杠转义码而非 "用户名或密码错误"。login.lua
#       加 decode_unicode (gsub \uXXXX → UTF-8, 仅 BMP) 解码后再显示。66jsq =
#       kmlab rebrand (身份改 66JSQ, OSS/端点/秘钥/加密全用 kmlab)。
#   5.1.3-2 = **开代理时自动禁用 LAN IPv6 (节点 IPv4-only)**: kmlab 客户真机实测
#       "服务正常有节点但外网不通" 真因 = LAN 设备走 IPv6, 其 IPv6 DNS 绕过 IPv4-only
#       的 DNS 劫持 (iptables/nft v4/v6 两套) 拿 GFW 污染结果 + IPv6 流量节点不支持出不
#       去。手动关 LAN IPv6 立刻好。改: init service_started 数据平面装好后 sc_ipv6_disable
#       (存原值 → 禁 dhcp.lan.ra/dhcpv6/ndp + 删 ip6assign/ula_prefix → odhcpd/network
#       reload), 真停 (enabled=0)/卸载时 sc_ipv6_restore 还原 (restart/reload enabled=1
#       不抖)。UCI disable_ipv6 默认 1, 将来 IPv6 节点设 0 关。
#   5.1.3-3 = **节点切换/测延迟卡"切换中…"修复 (ucode LuCI 读 POST body 卡死)**:
#       kmlab/66jsq 客户真机 (LuCI Master git-23.125 ucode 版): 节点能加载但切换/测速
#       一直卡。直测 mihomo PUT /proxies 204 秒回、/group/delay 3s 出结果 → mihomo 没事。
#       真因: 这个 ucode LuCI 下 Lua action 走 post() 一旦读 luci.http.formvalue (解析
#       POST body) 就整个挂住无响应; 不读 body 的 POST (refresh/start/stop 读 UCI) 不受
#       影响。修: controller select_node/group_delay post()→call() + overview JS 改 GET
#       走 URL query (formvalue 读 query 不碰 body)。附带: select_node 的 PUT body 改
#       -d @临时文件 (节点名含单引号不再卡 io.popen 的 shell)。
#   5.1.3-4 = **refresh/start/stop 也 post()→call() (GET)**: 跟 5.1.3-3 同根因 ——
#       这个 ucode LuCI 下 post() 的 CSRF 校验读 POST body 就卡死, 不止 select/delay,
#       refresh/start/stop 也中 (客户首屏"正在获取节点…"一直转 = refresh 的 POST 卡死,
#       根本没跑到 sc-api; 之前误以为是 client/subscribe 慢)。这三个不读参数 (读 UCI),
#       GET 直接能用。至此 LuCI UI 所有 action 全是 call()/GET, ucode LuCI 上不再卡。
#   5.1.3-5 = **登录后概览页标题显示版本号** (如 "Kmlab — 概览  v5.1.3-5"): 客户报
#       问题时一眼知道装的哪版。build-station.sh 把版本写进 station.env (SC_VERSION),
#       postinst uci set 进 UCI, overview.lua 读 UCI 拼进标题; 升级也刷新 (非 conffile)。
#   5.1.3-6 = **网站访问检查 (页面下方) + 延迟打折**: 概览页加「网站访问检查」区, 点
#       按钮经 mixed-port 代理测 GitHub/Google/百度/哔哩哔哩 可达性+延迟 (action_conncheck
#       并行 curl)。**延迟打折**: 拉中间件 /api/v1/scloud/display 的 latency_discount +
#       latency_floor_ms (跟桌面/手机端 display_config.dart 一致, 运营方在中间件 .env 配),
#       按 max(round(real*discount), floor) 显示; 节点测速 + 网站检查的延迟都套用。新增
#       sc_api_display_config + action_display/action_conncheck (call/GET) + JS scApplyDisc。
#   5.1.3-7 = **postinst 清 LuCI dispatch 缓存 (修升级后 action 405/404)**: 客户装
#       5.1.3-6 后 停止 返 405、切换/测速 失败、网站检查 404, 但 SSH 直接 start mihomo
#       完全正常 (sccore RUNNING + controller 200 + redirect 接管 + 外网通)。真因:
#       5.1.3-3/-4 控制器路由 post()→call() + 5.1.3-6 加 display/conncheck, 但 LuCI 把
#       旧路由缓存在 /tmp/luci-indexcache, 升级后 GET 改过的 action 命中缓存里还是 post
#       → 405; 新 action 不在缓存 → 404; 没变的 status(call) 正常。这个 ucode LuCI
#       Master mtime 失效不可靠。修: postinst rm /tmp/luci-indexcache* + luci-modulecache。
#       临时解(已装的): ssh rm 缓存 + 强刷页面。
#   5.1.3-8 = **回退暴力关 IPv6, 改 OpenClash 式温和处理 (不关 IPv6)**: 之前 5.1.3-2
#       为 IPv4-only 节点防泄漏直接禁 LAN IPv6 (改 dhcp/network RA/DHCPv6), 但会影响
#       需要 IPv6 的客户, 用户要求回退。改: ① 删 sc_ipv6_disable/restore + disable_ipv6
#       UCI + prerm enabled=0; ② mihomo DNS 双栈 listen [::]:1053 + ipv6:true; ③ 新增
#       sc_dns6_setup —— nft ip6 nat 把 LAN 的 IPv6 :53 重定向进 mihomo (不需要
#       ip6tables-mod-nat)。效果: 国内域名 mihomo 返真 AAAA → IPv6 直连(客户的 IPv6
#       照常); 国外域名返 fake-ip → happy-eyeballs 回落 IPv4 走代理; IPv6 DNS 不再绕过
#       劫持拿污染结果(仍修 "有节点但外网不通"); 完全不动客户 dhcp/network 配置。
#       (旁路由设备在主路由那侧的 IPv6 仍需主路由处理 —— op 只能管直连它的设备。)
#   ===== 5.1.4 (VERSION 5.1.3→5.1.4 对齐全家桶, RELEASE 重置 1) =====
#   5.1.4-1 = **修 tproxy 模式打断端口转发/UPnP (客户实测: 转发失效+直连IP设备断网)**:
#       ① prerouting 加 `ct status dnat accept` (OpenClash 同款) —— 之前外网→内网
#       的 DNAT 转发流量, 内网设备回包 (设备→外网IP) 被 tproxy 抓给 mihomo, mihomo
#       没这条流的 socket → 回包死 → 握手完不成 = 手动转发+UPnP 映射全灭; mihomo 层
#       "直连"规则救不了 (中途回包根本到不了规则)。iptables redirect 模式天然没事
#       (nat 只看首包 + DNAT 终结)。② fake-ip 198.18/16 的 tproxy 挪到 LAN 白名单
#       **之前** —— 刚加直连白名单的设备还缓存着 fake-ip, 这些流量被白名单 accept
#       后按默认路由发 WAN 黑洞 = "加了直连IP反而断网"; 现在送回 mihomo 优雅收尾。
#       ③ dns_nat 的真实 DNS 豁免补上 MAC 白名单 (原来只豁免 IP 白名单, 按 MAC 直连
#       的设备拿 fake-ip 又不进 mihomo = 黑洞)。④ sc_dns6_setup 的 v6 DNS 劫持跳过
#       MAC 白名单设备 (同理; bypass_ips 是 v4 管不到 v6 包, 直连设备建议按 MAC 填)。
#       ⑤ route_self 的 output 链加 ct status dnat accept (本机访问自己的端口转发)。
#   5.1.4-2 = **修 mihomo 崩溃时路由器循环死机 + 全网黑洞 (客户实测: 一下午循环死机)**:
#       procd respawn retry 原为 0 = **无限重启**。低内存路由器重度 P2P/UDP 把 mihomo
#       OOM 打挂 → 无限重启, 每次重载 geoip/geosite.dat 内存尖峰 → 再 OOM → 死循环,
#       整机被 OOM killer 反复捶 = 循环死机; 且每个宕机窗口 nft tproxy 规则仍在把整个
#       LAN 黑洞掉 = 全网断。改 respawn retry=8: 连崩 8 次后 procd 放弃 → service_stopped
#       → cleanup_rules → fail-open 直连, 路由器自愈。**注: 这是安全网, 不是根因** ——
#       若客户路由器内存太小 (128M) 跑不动 mihomo+geodata+P2P conntrack, 治本要么换大
#       内存设备、要么该设备只走直连。需 logread/dmesg 确认 OOM 才能定深层方案。
#   ===== 5.1.5 (VERSION 5.1.4→5.1.5, RELEASE 重置 1) =====
#   5.1.5-1 = 版本号跟全家桶对齐 (桌面/移动端 5.1.5: 深色模式跟随系统)。openwrt 无
#       UI 主题概念, 本次仅版本对齐, 无功能改动。
#   5.1.5-2 = **新增 规则模式 / 全局模式 切换** (mihomo mode)。概览页「代理模式」两个
#       按钮即时切换 (PATCH mihomo /configs 热生效, 不重启 mihomo, 跟 Clash 仪表盘一样)
#       + 写 UCI proxy_strategy 持久化; init prepare_config 冷启动读它注入 config.yaml
#       的 mode: (原来硬编码 mode: rule)。规则模式 = 国内直连 / 国外走代理 (默认);
#       全局模式 = 所有流量 (含国内) 都走代理, 并把内置 GLOBAL 选择器指到主节点组
#       (controller set_mode/select_node + init restore_selected_node 三处对齐),
#       使全局流量走用户选中的节点组。action_status 加 strategy 字段 (实时读 mihomo
#       mode) 供按钮高亮。纯 UI/配置层改动, 数据平面 (tproxy/redirect/tun) 不变。
#   5.1.5-3 = **勾「启用」后服务自动启动** (客户反馈: 勾了启用+保存并应用不启动, 得手点
#       启动才出节点)。根因: "保存并应用"靠 procd reload 触发器, 而触发器只在服务向
#       procd 注册过才存在 —— ① 新装 postinst 只 enable 不 start, procd 直到重启都不知道
#       这个服务; ② 点"停止"走 rc.common stop → ubus service delete, 连触发器一起删。
#       修: a) overview「启用」checkbox 挂 change 事件, 勾上直接调 start、取消调 stop,
#       即时生效不再依赖保存并应用; 启动后 scLoadNodes(20) 轮询, 节点自动出现; 启停
#       按钮同步勾选状态。b) action_stop 改 enabled=0 + restart (start 半程把服务+触发器
#       重新注册回 procd)。c) postinst enable 后 start 一次 (enabled=0 只注册不起 mihomo;
#       升级且原本启用则恢复运行)。d) service_started 在 enabled=0 / 无节点时直接 return,
#       不再白等 15s controller (否则停止按钮 / 装包会卡 15s + 误导日志)。
#   5.1.5-4 = 两件:
#       ① **登录 / 覆盖安装后强制刷新节点, 拉不到回退已保存节点**。原来本地有
#          subscribe.yaml 就不拉 (一直旧节点); 且 sc_api_fetch_yaml curl -o 直写正式
#          文件、失败 rm -f —— 刷新一失败已保存节点就没了, 服务起不来。改: fetch 先写
#          <file>.new, 校验有 proxies 才 mv 原子替换, 失败只删临时文件; login.lua /
#          postinst 打 UCI pending_refresh=1, overview 见标记无条件 refresh_subscribe
#          (action 开头清标记, 只强刷一次); 失败且旧文件在 → 回 {fallback:true}, UI 提示
#          "已回退使用已保存的节点"(不被 5s 轮询覆盖), 内核用旧节点重启。
#       ② **cleanup_dnsmasq 只清本插件旧版自己写的配置**: 旧版只写过 drop-in
#          /tmp/dnsmasq.d/sc-station.conf + cachesize=0 + rebind_protection=0, 从没写过
#          dhcp.@dnsmasq[0].server, 但清理却删 server 且 server 有值就触发 = 每次启停把
#          用户自配的 dnsmasq 上游清掉 + 重启 dnsmasq。改: 只在 drop-in 存在时动手; 删它;
#          cachesize/rebind 仅当仍是 0/0 才恢复; server 永不碰。
#   5.1.5-5 = **迅雷 / BT 磁力下载在插件开启时全挂** (客户实测, 同节点 OpenClash 正常;
#       节点限 BT)。对照 OpenClash 源码: 它的 upnp_exclude 把 UPnP 映射端口发出的 UDP
#       直连 —— 迅雷 / BT 的 DHT、uTP 就从这个端口发, 进 mihomo 源端口会被换 (对端回不来,
#       打洞失败), 发到限 BT 的节点还会被拒。① tproxy.nft 加 set upnp_udp (内网IP.端口),
#       放在 fake-ip 之后 (按域名的 tracker 仍走代理); init 起第二个 procd instance
#       upnp_loop, 每 15s 从 miniupnpd 租约 (upnpd.config.upnp_lease_file) 同步, flush+add
#       同一个 nft 事务。② 新增「P2P 直连」开关 (UCI p2p_direct, 默认关): 去真实 IP 且非常用
#       端口 (OpenClash common_ports 列表) 的 TCP/UDP 不进 mihomo; 兼容模式用 multiport 分批,
#       装不全就不生效 (防止所有 TCP 变直连)。TUN 模式两者都不适用。
#   ===== 5.1.6 (VERSION 5.1.5→5.1.6, RELEASE 重置 1) =====
#   5.1.6-1 = 版本号升 5.1.6。包含 5.1.5-5 的 BT/迅雷修复 (UPnP 端口 UDP 直连 + P2P 直连开关),
#       另: SDK 下载加镜像回退 (CI 实测 downloads.openwrt.org 连续 503, 同时刻镜像正常),
#       依次试 官方 / archive / mirror-03 / USTC, ImmortalWRT 试 官方 / NJU。
#   5.1.6-2 = **概览页参照 OpenClash 重做** (跟 sc_merlin 一致)。上半仪表盘 (新增
#       luasrc/view/sc-station/dashboard.htm, CBI SimpleSection 模板): 运行状态四格 (服务 /
#       代理模式 / 接管方式 / 当前节点) + 启用开关、模式分段按钮、节点卡片网格 (延迟绿/橙/红,
#       点卡片切换, 策略组单独标注)、访问检查四格; 全走已有的 GET 接口即时生效。下半保留标准
#       CBI「设置」(接管模式 / 本机代理 / P2P 直连 / 直连设备)。「启用」只留仪表盘开关 (调
#       start/stop action)。status 接口加 enabled / proxy_mode / dp (init 装规则时写
#       /tmp/sc-station.dp, 显示 auto 实际选中的接管方式)。postinst 多清 luci-templatecache。
RELEASE="${RELEASE:-2}"

# mihomo binary 命名: GitHub MetaCubeX/mihomo release 用 arch tag.
# build-linux.yml (sc_linux) v1.19.24 实测过, 我们用同款.
MIHOMO_VERSION="${MIHOMO_VERSION:-v1.19.24}"

# Arch 映射 — OpenWRT 给 mihomo 的 arch label 不同, 需要 mapping table.
# OpenWRT arch (build-station.sh 输入) → mihomo asset arch (download URL).
case "$ARCH" in
    # **amd64-compatible 不是 amd64**: MetaCubeX 的 mihomo-linux-amd64 是
    # GOAMD64=v3 (要 AVX2 等新指令集), 软路由/老 CPU/VM 不支持 → 一跑就报
    # "can only be run on AMD64 processors with v3 microarchitecture"。
    # compatible = v1 baseline, 所有 x86_64 都能跑 (跟 Win7 同款决策)。
    x86_64|x86_64_apk)   MIHOMO_ARCH=amd64-compatible ;;
    aarch64_*)           MIHOMO_ARCH=arm64 ;;
    arm_cortex-a9_neon|arm_cortex-a15_neon-vfpv4)
                         MIHOMO_ARCH=armv7 ;;
    arm_cortex-a7_neon-vfpv4|arm_cortex-a7)
                         MIHOMO_ARCH=armv7 ;;
    mipsel_24kc)         MIHOMO_ARCH=mipsle-softfloat ;;
    mips_24kc)           MIHOMO_ARCH=mips-softfloat ;;
    *) echo "未知 arch $ARCH — 加 mapping 到 build-station.sh" >&2; exit 1 ;;
esac

# OpenWRT SDK 版本 + target subdir mapping. 官方下载站结构:
#   https://downloads.openwrt.org/releases/<version>/targets/<target>/<subtarget>/
#     openwrt-sdk-<version>-<arch>_<gcc>_musl.Linux-x86_64.tar.xz
#
# arch (用户传入) → target subdir + SDK 文件名各组成部分 的 mapping.
# OpenWRT target 不是按 arch 1:1, 跟实际 SoC / board family 走 — 这里
# 选最通用的:
OPENWRT_RELEASE="${OPENWRT_RELEASE:-23.05.5}"

# OpenWRT SDK tarball 命名公式 (实测 23.05.5):
#   openwrt-sdk-<release>-<target_dash>_<gcc>.Linux-x86_64.tar.xz
# target_dash = target directory 用 `-` 连接 (e.g. `x86/64` → `x86-64`,
# `armsr/armv8` → `armsr-armv8`). 跟 ARCH label (binary 编译的 toolchain
# arch label) 不一定一致 — 比如 armsr/armv8 SDK 编译的 ABI 是
# `aarch64_generic`, 不是 `armsr-armv8` 或 `aarch64_cortex-a53`.
# IS_APK=1 → 产 apk 包 (新版 OpenWrt/ImmortalWRT snapshot 用 apk 不用 opkg),
# SDK 换 ImmortalWRT snapshot (.tar.zst), make 出 .apk。默认 0 = opkg .ipk。
IS_APK=0
case "$ARCH" in
    x86_64)
        TARGET_DIR="x86/64"
        TARGET_DASH="x86-64"
        GCC_VER="gcc-12.3.0_musl"
        ;;
    aarch64_generic)
        # OpenWRT armsr/armv8 = ARMv8 通用 (Raspberry Pi 4, MT7986, RK3566
        # 等所有 ARMv8 路由的标准 target). 主流 ARM 软路由都用这个.
        TARGET_DIR="armsr/armv8"
        TARGET_DASH="armsr-armv8"
        GCC_VER="gcc-12.3.0_musl"
        ;;
    aarch64_cortex-a53)
        # ImmortalWRT rockchip/armv8 (RK33xx/RK35xx 软路由) snapshot —— 包管理器
        # 是 **apk** 不是 opkg, 包 arch = aarch64_cortex-a53。SDK 走 ImmortalWRT
        # snapshot (downloads.immortalwrt.org, .tar.zst, gcc-14), make 产 .apk。
        # 装机: `apk add --allow-untrusted <pkg>.apk` —— 我们的包用 SDK 自带 key
        # 签名, 不在固件信任链里, 必须 --allow-untrusted (否则 UNTRUSTED signature)。
        TARGET_DIR="rockchip/armv8"
        TARGET_DASH="rockchip-armv8"
        GCC_VER="gcc-14.3.0_musl"
        IS_APK=1
        ;;
    x86_64_apk)
        # ImmortalWRT x86/64 snapshot —— 包管理器是 **apk** (新版 OpenWrt 24.x /
        # snapshot 用 apk 不用 opkg)。x86 软路由 / VM 刷了 snapshot 的用这个。SDK 走
        # ImmortalWRT snapshot (.tar.zst), make 产 .apk; 装机 apk add --allow-untrusted。
        # 跟上面 x86_64 (opkg 23.05 .ipk) 同 CPU, 区别只是包管理器 / 固件版本。
        TARGET_DIR="x86/64"
        TARGET_DASH="x86-64"
        GCC_VER="gcc-14.3.0_musl"   # fallback; 实际从 sha256sums 发现
        IS_APK=1
        ;;
    *) echo "unknown arch $ARCH — 加 mapping (见 build-station.sh case)" >&2; exit 1 ;;
esac

if [ "$IS_APK" = "1" ]; then
    # ImmortalWRT snapshot SDK (.tar.zst, apk-based) —— snapshot 无版本号目录。
    # snapshot 的 gcc 版本会随快照变 (x86/64 与 rockchip 可能不同, 也会定期 bump),
    # 写死 SDK 文件名迟早 404 → **从该 target 的 sha256sums 发现实际 SDK 文件名**;
    # 发现失败 (网络) 才回落写死名 (GCC_VER)。
    SDK_BASE="https://downloads.immortalwrt.org/snapshots/targets/${TARGET_DIR}"
    SDK_TARBALL=$(curl -fsSL --max-time 20 "${SDK_BASE}/sha256sums" 2>/dev/null \
        | grep -oE 'immortalwrt-sdk-[^ ]+\.Linux-x86_64\.tar\.zst' | head -1)
    [ -n "$SDK_TARBALL" ] || SDK_TARBALL="immortalwrt-sdk-${TARGET_DASH}_${GCC_VER}.Linux-x86_64.tar.zst"
    SDK_URL="${SDK_BASE}/${SDK_TARBALL}"
else
    SDK_TARBALL="openwrt-sdk-${OPENWRT_RELEASE}-${TARGET_DASH}_${GCC_VER}.Linux-x86_64.tar.xz"
    SDK_URL="https://downloads.openwrt.org/releases/${OPENWRT_RELEASE}/targets/${TARGET_DIR}/${SDK_TARBALL}"
fi

echo "[sc_openwrt] station=$STATION ($BRAND) arch=$ARCH mihomo=$MIHOMO_ARCH"
echo "[sc_openwrt] panel_url=$PANEL_URL"
echo "[sc_openwrt] SDK=$SDK_URL"

# ---- Fetch mihomo binary --------------------------------------------------
mkdir -p "$REPO_ROOT/_mihomo_cache"
MIHOMO_GZ="$REPO_ROOT/_mihomo_cache/mihomo-linux-${MIHOMO_ARCH}-${MIHOMO_VERSION}.gz"
MIHOMO_BIN="$REPO_ROOT/_mihomo_cache/mihomo-linux-${MIHOMO_ARCH}-${MIHOMO_VERSION}"
if [ ! -f "$MIHOMO_BIN" ]; then
    echo "[mihomo] fetching $MIHOMO_VERSION/$MIHOMO_ARCH"
    curl -fL --retry 3 -o "$MIHOMO_GZ" \
        "https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VERSION}/mihomo-linux-${MIHOMO_ARCH}-${MIHOMO_VERSION}.gz"
    gunzip -f "$MIHOMO_GZ"
    chmod +x "$MIHOMO_BIN"
fi

# ---- Prep package source: sed Makefile + UCI defaults ---------------------
# Docker 容器内 mount 的 source 是 immutable, 我们 cp 一份到 build/ 再
# sed, 避免改 commit-controlled file.
BUILD_DIR="$REPO_ROOT/build/sc-station-${NAME}"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
cp -r "$REPO_ROOT/package/sc-station/." "$BUILD_DIR/"

# Makefile: PKG_NAME → sc-station-<slug>
sed -i -E "s/^(PKG_NAME:=).*/\1sc-station-${NAME}/" "$BUILD_DIR/Makefile"
sed -i -E "s/^(PKG_VERSION:=).*/\1${VERSION}/" "$BUILD_DIR/Makefile"
sed -i -E "s/^(PKG_RELEASE:=).*/\1${RELEASE}/" "$BUILD_DIR/Makefile"

# Makefile Package/$(PKG_NAME) 也要跟着改, 但我们用 $(PKG_NAME) 引用所以
# 自动同步. 只 TITLE 加 brand 显示名.
sed -i -E "s|^  TITLE:=.*|  TITLE:=${BRAND} VPN (mihomo + LuCI)|" "$BUILD_DIR/Makefile"

# UCI config 默认值: brand / station / panel_url (login 页面用).
sed -i -E \
    -e "s|^(\toption brand ').*'|\1${BRAND}'|" \
    -e "s|^(\toption station ').*'|\1${NAME}'|" \
    "$BUILD_DIR/files/sc-station.config"
# panel_url UCI 字段 phase 0 没 declare, 加进去.
if ! grep -q '^\toption panel_url ' "$BUILD_DIR/files/sc-station.config"; then
    sed -i "/^\toption station '/a\\
\toption panel_url '${PANEL_URL}'" "$BUILD_DIR/files/sc-station.config"
fi
# oss_urls / api_endpoints / panel_endpoints UCI 字段 — sc_api_resolve_panel
# 的候选链 (OSS → api → panel), 跟 Flutter OssManifestResolver + _pickEndpoint
# 一致。login / refresh 先拉 OSS + probe 选活端点。
if ! grep -q '^\toption oss_urls ' "$BUILD_DIR/files/sc-station.config"; then
    sed -i "/^\toption station '/a\\
\toption oss_urls '${OSS_URLS}'" "$BUILD_DIR/files/sc-station.config"
fi
if ! grep -q '^\toption api_endpoints ' "$BUILD_DIR/files/sc-station.config"; then
    sed -i "/^\toption station '/a\\
\toption api_endpoints '${API_ENDPOINTS}'" "$BUILD_DIR/files/sc-station.config"
fi
if ! grep -q '^\toption panel_endpoints ' "$BUILD_DIR/files/sc-station.config"; then
    sed -i "/^\toption station '/a\\
\toption panel_endpoints '${PANEL_ENDPOINTS_CSV}'" "$BUILD_DIR/files/sc-station.config"
fi
# sec_password + encrypt_requests — 加密中间件 (cu.k) 用。encrypt_requests=1 时
# login.lua / controller 调 sc_api_enable_crypto, sc-api.sh 给每个请求加 x-salt +
# 加密 POST body。明文站点 encrypt_requests=0, sec_password 可空, 行为不变。
ENCRYPT_FLAG=0; [ "$ENCRYPT_REQUESTS" = "true" ] && ENCRYPT_FLAG=1
if ! grep -q '^\toption sec_password ' "$BUILD_DIR/files/sc-station.config"; then
    sed -i "/^\toption station '/a\\
\toption sec_password '${SEC_PASSWORD}'" "$BUILD_DIR/files/sc-station.config"
fi
if ! grep -q '^\toption encrypt_requests ' "$BUILD_DIR/files/sc-station.config"; then
    sed -i "/^\toption station '/a\\
\toption encrypt_requests '${ENCRYPT_FLAG}'" "$BUILD_DIR/files/sc-station.config"
fi

# 站点身份 (identity) 再写一份**非 conffile** 的 station.env → /usr/lib/sc-station/。
# /etc/config/sc-station 是 conffile: opkg|apk 升级时若用户改过它 (登录写 auth_token
# / 改设置), 包管理器**保留旧的**, 上面 sed 进 conffile 的新 identity (尤其
# encrypt_requests / 端点) 在升级机器上**不生效** → 加密站点 (kmlab km.k) 升级后仍
# 按明文登录, 被反扫描中间件 404 (用户实测 5.1.2-7 还是 404)。station.env 非 conffile
# 每次升级必覆盖; Makefile postinst 每次 (重)装都 source 它 `uci set` 刷新 identity,
# 同时保留用户态。单引号包值 (URL/hex/中文 brand 均不含单引号, 安全)。
cat > "$BUILD_DIR/files/station.env" <<EOF
# 自动生成 (build-station.sh) — 站点身份, **非 conffile**, postinst 据此刷新 UCI。
SC_BRAND='${BRAND}'
SC_STATION='${NAME}'
SC_PANEL_URL='${PANEL_URL}'
SC_OSS_URLS='${OSS_URLS}'
SC_API_ENDPOINTS='${API_ENDPOINTS}'
SC_PANEL_ENDPOINTS='${PANEL_ENDPOINTS_CSV}'
SC_SEC_PASSWORD='${SEC_PASSWORD}'
SC_ENCRYPT_REQUESTS='${ENCRYPT_FLAG}'
SC_VERSION='${VERSION}-${RELEASE}'
EOF

# 复制 mihomo binary 到 package files/ (Makefile Build/Compile 验证 +
# install copy 到 /usr/bin/sccore).
cp "$MIHOMO_BIN" "$BUILD_DIR/files/sccore"
chmod +x "$BUILD_DIR/files/sccore"

# ---- Fetch geodata (geoip.dat + geosite.dat) ------------------------------
# mihomo GEOIP/GEOSITE 分流 (rules 里的 GEOIP,CN / GEOSITE,cn 直连) 需要。
# geodata-mode: true 用 .dat。从 MetaCubeX/meta-rules-dat latest 下载打进 .ipk
# —— **不让 mihomo 启动时下载** (真机实测 "MMDB invalid, remove and download"
# 国内卡死)。OpenClash 也是 ship + 定期更新这俩。
mkdir -p "$REPO_ROOT/_geodata_cache" "$BUILD_DIR/files/geodata"
for gf in geoip.dat geosite.dat; do
    GF_CACHE="$REPO_ROOT/_geodata_cache/$gf"
    if [ ! -f "$GF_CACHE" ]; then
        echo "[geodata] fetching $gf"
        curl -fL --retry 3 -o "$GF_CACHE" \
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/$gf"
    fi
    cp "$GF_CACHE" "$BUILD_DIR/files/geodata/$gf"
done

# ---- Build sc-crypto helper (加密站点用) ----------------------------------
# encryptRequests=true 的站点 (cu.k 这种只认 x-salt 的中间件) 需要 sc-crypto 做
# PBKDF2 + AES-128-GCM (busybox openssl 不带 GCM CLI, 纯 shell 实现 PBKDF2 不现实)。
# 跟 mihomo 一样按 arch 交叉编译**静态** Go 二进制 (CGO 关 → musl 上能跑), Makefile
# 条件 install 到 /usr/bin/sc-crypto。明文站点不编译 (Makefile wildcard 跳过)。
# 纯 stdlib (PBKDF2 内联), go build 不下载任何 module。
rm -f "$BUILD_DIR/files/sc-crypto"
if [ "$ENCRYPT_REQUESTS" = "true" ]; then
    command -v go >/dev/null 2>&1 || {
        echo "ERROR: 站点 $STATION 要加密 (encryptRequests=true) 但本机没装 Go," >&2
        echo "       无法编译 sc-crypto 加密助手。装 Go (apt install golang-go) 后重 build。" >&2
        exit 1
    }
    # OpenWRT arch → Go GOARCH/GOARM/GOMIPS。
    case "$ARCH" in
        x86_64|x86_64_apk) CRYPTO_GOARCH=amd64;  CRYPTO_GOARM=''; CRYPTO_GOMIPS='' ;;
        aarch64_*)         CRYPTO_GOARCH=arm64;  CRYPTO_GOARM=''; CRYPTO_GOMIPS='' ;;
        arm_cortex-a9_neon|arm_cortex-a15_neon-vfpv4|arm_cortex-a7_neon-vfpv4|arm_cortex-a7)
                           CRYPTO_GOARCH=arm;    CRYPTO_GOARM=7;  CRYPTO_GOMIPS='' ;;
        mipsel_24kc)       CRYPTO_GOARCH=mipsle; CRYPTO_GOARM=''; CRYPTO_GOMIPS=softfloat ;;
        mips_24kc)         CRYPTO_GOARCH=mips;   CRYPTO_GOARM=''; CRYPTO_GOMIPS=softfloat ;;
        *) echo "未知 arch $ARCH — 加 CRYPTO_GOARCH mapping 到 build-station.sh sc-crypto 段" >&2; exit 1 ;;
    esac
    echo "[sc-crypto] cross-compile GOARCH=$CRYPTO_GOARCH${CRYPTO_GOARM:+ GOARM=$CRYPTO_GOARM}${CRYPTO_GOMIPS:+ GOMIPS=$CRYPTO_GOMIPS}"
    ( cd "$REPO_ROOT/tools/sc-crypto" && \
      CGO_ENABLED=0 GOOS=linux GOARCH="$CRYPTO_GOARCH" GOARM="$CRYPTO_GOARM" GOMIPS="$CRYPTO_GOMIPS" \
        go build -trimpath -ldflags="-s -w" -o "$BUILD_DIR/files/sc-crypto" . )
    chmod +x "$BUILD_DIR/files/sc-crypto"
    echo "[sc-crypto] built ($(stat -c '%s' "$BUILD_DIR/files/sc-crypto" 2>/dev/null || echo '?') bytes)"
fi

# ---- Native SDK build (no Docker) -----------------------------------------
# 之前 phase 1 试用 openwrtorg/sdk Docker image — 实际 image 不可靠
# publish 到 Docker Hub (报 'repository does not exist'). 改用 OpenWRT
# 官方 downloads.openwrt.org 拉 SDK tarball, native install 在 CI runner
# 上 build. ubuntu-22.04 自带 build-essential + gcc 满足 SDK requirements.
#
# SDK 解压后~500MB, GitHub Actions runner 有 14GB free, 没压力.
mkdir -p "$REPO_ROOT/release"

SDK_CACHE="$REPO_ROOT/_openwrt_sdk_cache"
mkdir -p "$SDK_CACHE"

if [ ! -f "$SDK_CACHE/$SDK_TARBALL" ]; then
    # 官方下载站偶发 503 (CI 实测: 23.05.5 armsr SDK 连续 4 次 503, 同一时间镜像正常),
    # 一个站挂了整个构建就挂。按顺序换镜像, 每个站也多重试几次。
    if [ "$IS_APK" = "1" ]; then
        SDK_MIRRORS="$SDK_URL ${SDK_URL/downloads.immortalwrt.org/mirror.nju.edu.cn\/immortalwrt}"
    else
        SDK_MIRRORS="$SDK_URL ${SDK_URL/downloads.openwrt.org/archive.openwrt.org} ${SDK_URL/downloads.openwrt.org/mirror-03.infra.openwrt.org} ${SDK_URL/downloads.openwrt.org/mirrors.ustc.edu.cn\/openwrt}"
    fi
    SDK_OK=0
    for url in $SDK_MIRRORS; do
        echo "[sdk] fetching $url"
        if curl -fL --retry 4 --retry-delay 5 -o "$SDK_CACHE/$SDK_TARBALL.part" "$url"; then
            mv -f "$SDK_CACHE/$SDK_TARBALL.part" "$SDK_CACHE/$SDK_TARBALL"
            SDK_OK=1
            break
        fi
        echo "[sdk] $url 下载失败, 换下一个镜像"
    done
    rm -f "$SDK_CACHE/$SDK_TARBALL.part"
    [ "$SDK_OK" = 1 ] || { echo "ERROR: SDK 所有镜像都下载失败" >&2; exit 1; }
fi

# 解压到 build/ 旁边. 每次 fresh extract — SDK 占 ~500MB 不复用, 避免
# 跨 build 状态污染.
SDK_WORK="$REPO_ROOT/build/sdk-${ARCH}"
rm -rf "$SDK_WORK"
mkdir -p "$SDK_WORK"
echo "[sdk] extracting $SDK_TARBALL"
case "$SDK_TARBALL" in
    *.tar.zst)
        # snapshot SDK 是 zstd 压缩 — 确保 zstd 在 (tar --zstd 要它)。
        command -v zstd >/dev/null 2>&1 || sudo apt-get install -y zstd || true
        tar --zstd -xf "$SDK_CACHE/$SDK_TARBALL" -C "$SDK_WORK" --strip-components=1
        ;;
    *)
        tar xJf "$SDK_CACHE/$SDK_TARBALL" -C "$SDK_WORK" --strip-components=1
        ;;
esac

# OpenWRT SDK 需要 host 装 build deps. ubuntu-22.04 GitHub runner 大多
# 自带, 装个 fallback list 防漏.
if ! command -v ccache >/dev/null 2>&1; then
    echo "[sdk] installing host build deps"
    sudo apt-get install -y \
        build-essential ccache ecj fastjar file g++ gawk \
        gettext git java-propose-classpath libelf-dev libncurses5-dev \
        libncursesw5-dev libssl-dev python3 python3-distutils \
        python3-setuptools python3-pyelftools rsync subversion swig time \
        xsltproc zlib1g-dev unzip zstd || true
fi

cd "$SDK_WORK"

# 把我们的 package 丢进 SDK package/ tree.
mkdir -p package/sc-station-stage
cp -r "$BUILD_DIR/." package/sc-station-stage/

# 拉所有 feeds (luci-base / luci-compat 是我们 DEPENDS 的 luci feed)。
# **feeds update 带重试 + 硬保证 luci feed 存在** —— git.openwrt.org 偶发慢,
# luci.git 仓库大 (几百 MB) 比 routing/telephony 更容易 clone timeout 失败;
# 而 `feeds update -a` **吞掉单个 feed 失败照样 return 0**, 后续 feeds install /
# make 才报 "find: 'feeds/luci': No such file" 整个崩 (sc-station 依赖
# luci-base + luci-compat)。observed CI: routing/telephony 成功但 luci 缺。
echo "[sdk] feeds update + install"
for i in 1 2 3; do
    ./scripts/feeds update -a && break
    echo "[sdk] feeds update -a 第 $i 次失败, 5s 后重试"
    sleep 5
done
# update -a 即使 luci clone 失败也可能 return 0 → 显式检查目录, 缺则单独硬拉。
if [ ! -d feeds/luci ]; then
    echo "[sdk] luci feed 缺失, 单独重试拉取 (最多 3 次)"
    for i in 1 2 3; do
        ./scripts/feeds update luci && [ -d feeds/luci ] && break
        echo "[sdk] feeds update luci 第 $i 次失败, 5s 后重试"
        sleep 5
    done
fi
if [ ! -d feeds/luci ]; then
    echo "ERROR: luci feed 拉取失败 (git.openwrt.org 不可达?) — sc-station 依赖 luci-base/luci-compat, 无法继续" >&2
    exit 1
fi
./scripts/feeds install -a

# defconfig 用 SDK 自带 .config (针对这个 target build 好的最小集),
# 我们只 build 我们这一个 package, 不动 image config.
make defconfig

echo "[sdk] make package/sc-station-stage/compile"
# **明确 set +e block** 跑 make. set -e + || 在某些 bash 版本 / shell
# context (subshell / function / pipefail interaction) 下行为微妙,
# 之前 || MAKE_EXIT=$? 仍然让 step exit 2 — 用最 explicit 的 set +e /
# set -e 块排除所有 edge case.
set +e
make package/sc-station-stage/compile V=s -j1
MAKE_EXIT=$?
set -e

echo "[sdk] make exit code: $MAKE_EXIT"

# 产物扩展名: opkg=.ipk, apk(snapshot)=.apk。
PKG_EXT="ipk"; [ "$IS_APK" = "1" ] && PKG_EXT="apk"

# 包在 bin/packages/<arch>/base/. 不在 → make 真 failed.
PKG_FILES=$(find bin/packages -name "sc-station-*.${PKG_EXT}" 2>/dev/null)
if [ -z "$PKG_FILES" ]; then
    echo "ERROR: 没找到 .${PKG_EXT} 产物 (make exit=$MAKE_EXIT)" >&2
    find bin -name "*.${PKG_EXT}" 2>/dev/null >&2 || echo "  (bin/ 下没任何 .${PKG_EXT})" >&2
    exit 1
fi

# 产物出来了, build 算 success. make 返非零是 sub-step warning 误报.
if [ "$MAKE_EXIT" != "0" ]; then
    echo "[sdk] note: make returned exit=$MAKE_EXIT but .${PKG_EXT} produced — treating as success"
fi

echo "[sdk] copying .${PKG_EXT} to release/"
cp $PKG_FILES "$REPO_ROOT/release/"
ls -la "$REPO_ROOT/release/"
cd "$REPO_ROOT"

# ---- Output + 友好命名 ----------------------------------------------------
# build 出来的原始名是 sc-station-<station>_<ver>-<rel>_all.ipk (opkg, PKGARCH:=all
# → `_all` 看不出 CPU) 或 sc-station-<station>-<ver>-r<rel>.apk (apk)。**重命名成
# openwrt-<station>_<ver>-<rel>_<archlabel>.<ext>** (用户要的「系统名_站点_版本_架构」),
# 一看就知道是哪个 arch 的包; CI 拿这个当 artifact (zip) 名直接下载。
SRC=$(ls -t "$REPO_ROOT/release/sc-station-${NAME}"*".${PKG_EXT}" 2>/dev/null | head -1)

# arch → 友好 label。aarch64_generic 简写成 aarch64 (用户示例就是它); x86_64 /
# aarch64_cortex-a53 用原名 —— 两个 aarch64 靠它 + 扩展名 (.ipk=opkg / .apk=apk) 区分。
case "$ARCH" in
    aarch64_generic) ARCH_LABEL=aarch64 ;;
    *)               ARCH_LABEL="$ARCH" ;;
esac
ARTIFACT="openwrt-${NAME}_${VERSION}-${RELEASE}_${ARCH_LABEL}"
OUT="$REPO_ROOT/release/${ARTIFACT}.${PKG_EXT}"

if [ -n "$SRC" ] && [ -f "$SRC" ]; then
    mv -f "$SRC" "$OUT"
    echo "[done] $OUT ($(stat -c '%s' "$OUT") bytes)"
    if [ "$IS_APK" = "1" ]; then
        echo "[done] apk 装机: 上传到路由器后 \`apk add --allow-untrusted /tmp/$(basename "$OUT")\`"
    fi
    # CI: 把 artifact (zip) 名交给 workflow (upload-artifact 的 name)。本地无此变量跳过。
    [ -n "$GITHUB_OUTPUT" ] && echo "artifact_name=${ARTIFACT}" >> "$GITHUB_OUTPUT"
else
    echo "ERROR: 找不到 .${PKG_EXT} 输出 (build 失败?)" >&2
    ls -la "$REPO_ROOT/release/" >&2
    exit 1
fi

# **显式 exit 0** —— 否则"脚本最后一条命令的退出码 = 整个脚本退出码"。成功分支最后
# 一条是 `[ -n "$GITHUB_OUTPUT" ] && echo ...` (本地无 GITHUB_OUTPUT 时返回 1); 早先
# 还踩过 `[ "$IS_APK" = "1" ] && echo` 一模一样的坑 (opkg 时返 1 → step 失败、而包
# 其实已打好)。这条保证成功路径一定 exit 0 (失败路径上面已 exit 1)。
exit 0
