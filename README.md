# sc_openwrt

SCloud family VPN plugin for **OpenWrt routers** — mihomo 透明代理 + LuCI 配置界面。
sibling repo of `client` (Windows) / `client-macos` / `sc_linux` / `client-android` /
`sc_win7`。

跟 desktop / mobile client 一致的 brand-neutral 架构: 同一 `stations/<slug>/
station.json` schema、同一账号体系与订阅协议。用户在路由器上**用账号密码登录一次**,
全 LAN 内所有设备零配置走代理(透明代理,设备不用设 IP:端口)。

## Status

**Phase 1–3 完成,Phase 4 实测中** (当前 `VERSION 5.1.6`, `RELEASE 1`)。

已实现并在 CucuCloud VM 上跑通:

* **账号登录拉订阅** — LuCI 页面输桌面端同一组邮箱/密码,自动 OSS 端点发现 →
  resolve 明文中间件 → 登录 → 拉节点 YAML(`client/subscribe?flag=meta` + UA
  `clash.meta`)。登录秒进概览,节点在概览页后台 AJAX 拉,显示「正在获取 → 已获取」。
  **登录 / 覆盖安装后强制刷新一次节点**;拉不到新节点则**回退使用已保存的节点**(订阅先写
  临时文件、校验通过才替换,刷新失败不会弄丢旧节点)。
* **透明代理** — 自建 `table inet sc_station` 的 **nft TPROXY**(tproxy-port 7893,
  fwmark/table/pref `0x162`,fake-ip `198.18.0.0/16`)+ nft DNS 劫持(只重定向 LAN
  设备的 53 → mihomo `:1053`,本机 DNS 走真实上游不被污染)。照搬 OpenClash 思路、
  不用 mihomo 内置 TUN。
* **节点 / 服务管理** — 节点选择(排除内置 GLOBAL 组、过滤订阅信息假节点)、测延迟
  (走 mihomo `/group/<g>/delay`,结果 localStorage 持久化)、启停、刷新订阅、冷启动
  恢复上次选的节点。
* **分流控制** — LAN 直连白名单(IP / MAC)、「P2P 直连」开关(BT/迅雷,UPnP 端口的 UDP
  默认就直连,同 OpenClash)、「本机也走代理」开关(route_self,加
  output 链 + routing-mark 防环路)。
* **代理模式切换(规则 / 全局)** — 概览页「代理模式」两个按钮一键切换 mihomo mode:
  **规则模式**(国内直连、仅国外网站走代理,默认,更快更省流量)与 **全局模式**(所有
  流量含国内都走代理)。热切换即时生效(`PATCH mihomo /configs`,不重启 mihomo,跟
  Clash 仪表盘一样)+ 写 UCI `proxy_strategy` 持久化(冷启动 init 注入 config.yaml
  `mode:`)。全局模式下把内置 `GLOBAL` 选择器指到主节点组,使「全局」走用户选中的节点。
* **加密中间件支持** — 对只认加密请求的反扫描中间件(`ENCRYPTED_REQUEST_ONLY`,
  对明文请求返 404 伪装),站点 `station.json` 标 `encryptRequests:true` 即开启:
  每个请求带 `x-salt`,POST body 走 AES-128-GCM(与桌面/手机 client + middleware
  同一套 `key=PBKDF2(pw,pw,10000,16)`)。加解密由按 arch 交叉编译的 Go 小工具
  `sc-crypto` 完成(busybox 不带 GCM CLI)。明文站点不编译、行为不变。
* **配置存储** UCI `/etc/config/sc-station`,升级保留。

```
sc_openwrt/
├── stations/<slug>/                 # 跟各 client 同款 schema
│   ├── station.json                 # brand / ossUrls / apiEndpoints / panelEndpoints / secPassword / encryptRequests
│   └── icon.png                     # LuCI 菜单图标
├── package/sc-station/
│   ├── Makefile                     # OpenWrt package Makefile (build 期 set PKG_*)
│   ├── files/
│   │   ├── sc-station.config        # UCI 默认配置
│   │   ├── sc-station.init          # procd init: 启停 mihomo + 装/撤 nft TPROXY
│   │   ├── sc-api.sh                # shell 库: OSS 发现 / login / 拉订阅 YAML
│   │   └── tproxy.nft               # 自建 nft TPROXY + DNS 劫持规则
│   └── luasrc/
│       ├── controller/sc-station.lua          # 菜单 + dispatch + AJAX action
│       └── model/cbi/sc-station/{login,overview}.lua
├── tools/
│   ├── build-station.sh             # 原生 OpenWrt SDK build,出 .ipk
│   └── sc-crypto/                   # AES-128-GCM 助手 (加密站点交叉编译, Go 纯 stdlib)
└── .github/workflows/build.yml      # 多 arch × 多 station matrix, workflow_dispatch
```

## 怎么用

```
# 1. 装 .ipk (LuCI 软件包页或 opkg)
浏览器 → 路由器 LuCI → 系统 → 软件包 → 上传 sc-station-<brand>_<ver>_<arch>.ipk → 安装

# 2. 登录 + 连接 (全程 web 界面, 不用 SSH)
LuCI 菜单 → 服务 → <品牌名> → 输桌面/手机端同一组账号密码 → 登录
  → 概览页自动拉节点 → 勾选「启用」(即时启动, 无需保存并应用; 或点「启动」)
  → LAN 内所有设备零配置科学上网 (透明代理)
```

**透明代理说明**:路由器没有「系统代理」概念,只能透明代理 —— 路由器接管的是 LAN 上
**别的设备**的流量,设备不用任何设置就走代理。要让某台设备(NAS / IoT / 电视盒子)直连,
把它的 IP / MAC 填进「直连设备」白名单。

> ⚠️ fake-ip 透明代理下 `ping 域名` **必然不通**(域名被解析成 `198.18.x.x` 假 IP,
> ICMP 不走 tproxy),但浏览器 / curl 等 TCP 流量正常。测连通请用 curl / 浏览器,或
> `ping 一个真实 IP`(如 `223.5.5.5`),**别用 `ping 域名` 判断是否断网**。

**端口转发 / UPnP**:5.1.4-1 起 tproxy 规则放行 DNAT 流量(`ct status dnat`,OpenClash
同款豁免),路由器上的手动端口转发和 miniupnpd(UPnP)映射与代理共存,无需把设备加白名单。
5.1.3-x 及更早的 tproxy 模式会打断所有端口转发(回包被抓进 mihomo),遇到请升级。

## 路线图

详见 [docs/roadmap.md](docs/roadmap.md)。

* **Phase 0** ✅ 仓库骨架 + design doc + CI stub
* **Phase 1** ✅ LuCI 主功能(账号登录拉订阅 / 节点 / 启停 mihomo + procd init)
* **Phase 2** ✅ 透明代理(自建 nft TPROXY + fake-ip DNS 劫持)+ LAN 白名单 + route_self
* **Phase 3** ✅ 原生 OpenWrt SDK 多 arch CI matrix(workflow_dispatch)+ .ipk 产物
* **Phase 4** ⏳ 实测 + bug fix(进行中,CucuCloud VM 已跑通主链路)+ 用户文档

## 梨鲜路由器 (Asuswrt-Merlin)

独立 repo **`sc_merlin`** —— Asus/Merlin 闭源固件,工具链与 OpenWrt 完全不同
(nvram 而非 UCI、`/jffs/scripts/` user-script 钩子、iptables 而非 nftables、
Entware `/opt/` 分发、ASUS web UI addon 框架而非 LuCI)。复用本 repo 的 `sc-api.sh`
登录/订阅逻辑与 station schema,数据平面与 UI 层重做。详见 `sc_merlin/docs/design.md`。

## License

Same as sibling clients — proprietary(这是 GUI / 配置层;mihomo 核心 GPL-3.0
我们只调用不修改,沿用 mihomo 的协议)。
