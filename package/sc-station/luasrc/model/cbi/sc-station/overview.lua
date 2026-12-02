-- 概览页 (已登录视图)。版式参照 OpenClash, 跟 sc_merlin 的页面一致:
--
--   上半: 仪表盘 (view/sc-station/dashboard.htm) —— 运行状态 + 启用开关、代理模式、节点卡片、
--         访问检查。全走 controller 的 GET 接口即时生效, 不用点"保存并应用"。
--   下半: 设置 (标准 CBI) —— 接管模式、本机代理、P2P 直连、直连设备, 点"保存并应用"生效。
--
-- 「启用」只在仪表盘里 (开关直接调 start/stop action, action 自己写 UCI enabled)。以前
-- 放在 CBI 里要靠"保存并应用"触发 procd reload, 而触发器只在服务注册过 procd 时才有,
-- 新装 / 点过停止后都没有, 勾了也不启动。

local uci = require("luci.model.uci").cursor()
local m, s, o

-- 标题用 station 的 brand (build-station.sh 写进 UCI) —— **不要硬编码**
-- "SCloud VPN", 否则 CucuCloud 等站点显示错牌子。
local brand = uci:get("sc-station", "config", "brand") or "SCloud VPN"
-- 版本号 (build-station.sh 烧进 station.env → postinst 写进 UCI), 显示在标题, 方便
-- 客户报问题时知道装的是哪一版。
local version = uci:get("sc-station", "config", "version") or ""

m = Map("sc-station", brand .. (version ~= "" and ("  v" .. version) or ""),
    "透明代理: 局域网设备不用任何设置即可科学上网.")

-- ---- 仪表盘 --------------------------------------------------------------
s = m:section(SimpleSection)
s.template = "sc-station/dashboard"
s.user_email = uci:get("sc-station", "config", "user_email") or ""
-- 进页面要不要自动拉节点: 还没节点, 或刚登录 / 覆盖安装 (login.lua / postinst 打的
-- pending_refresh 标记, refresh action 开头清掉, 只强刷一次)。
local f = io.open("/etc/sc-station/subscribe.yaml", "r")
local has_nodes = (f ~= nil)
if f then f:close() end
s.auto_refresh = (not has_nodes) or
    (uci:get("sc-station", "config", "pending_refresh") == "1")

-- ---- 设置 ----------------------------------------------------------------
s = m:section(NamedSection, "config", "sc-station", "设置")
s.anonymous = true
s.addremove = false

-- 接管模式 — 跟 OpenClash 一样可选。auto 按内核能力自动挑; 老固件 (无 nft) 走兼容模式最稳。
o = s:option(ListValue, "proxy_mode", "接管模式",
    "auto=自动 (有 nft 用 TPROXY, 否则兼容模式). 兼容模式=iptables REDIRECT, 只代理 TCP " ..
    "但最稳 (不动默认路由, 失败不整机断网). TPROXY 需内核 nft_tproxy (TCP+UDP). " ..
    "TUN 风险高 (auto-route 改默认路由, 节点不通会整机断网).")
o:value("auto", "自动 (推荐)")
o:value("redirect", "兼容模式 (REDIRECT, iptables, 只 TCP, 最稳)")
o:value("tproxy", "TPROXY (需内核 nft_tproxy)")
o:value("tun", "TUN (auto-route, 风险高)")
o.default = "auto"
o.rmempty = false

-- 路由器本机也走代理 (默认只代理 LAN 设备)。
o = s:option(Flag, "route_self", "本机也走代理",
    "默认只代理 LAN 设备; 开启后路由器自己 (opkg / 时间同步等) 也走代理.")
o.rmempty = false
o.default = "0"

-- P2P 直连 — BT / 迅雷的 peer 都是随机端口直连 IP, 走代理会被限 BT 的节点拒。UPnP 端口
-- 的 UDP 已经自动直连, 这个开关是更激进的兜底, 默认关。
o = s:option(Flag, "p2p_direct", "P2P 直连 (BT / 迅雷)",
    "开启后去真实 IP 且非常用端口 (非 80/443 等) 的流量不走代理, 迅雷 / BT 下载走直连. " ..
    "UPnP 端口已自动直连, 迅雷没开 UPnP 或仍下不动时再开; 少数用非常用端口的国外应用也会变直连. " ..
    "TUN 模式无效.")
o.rmempty = false
o.default = "0"

-- LAN bypass 白名单 (IP / MAC) — 指定设备直连不走代理。
o = s:option(DynamicList, "bypass_ips", "直连设备 IP",
    "填了的 LAN 设备 IP 不走代理、直连 (NAS / IoT / 电视盒子).")
o.datatype = "ipaddr"

o = s:option(DynamicList, "bypass_macs", "直连设备 MAC",
    "填了的 LAN 设备 MAC 不走代理、直连.")
o.datatype = "macaddr"

return m
