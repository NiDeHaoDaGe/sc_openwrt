# OpenWRT package Makefile for sc-station (一份 ipk 一个 station).
#
# **build-station.sh 在 docker SDK 容器内调它** — 通过 station.json
# 字段动态 set PKG_NAME / PKG_VERSION / PKG_DESCRIPTION. 不要直接 make
# 这个文件, 用 tools/build-station.sh.
#
# CI 不直接调 OpenWRT SDK make — 走 docker openwrtorg/sdk:<release>-
# <arch> 镜像, mount 这个 repo 进去, cp 整个 package/sc-station 到
# SDK feeds/, make package/sc-station/compile, copy out 的 .ipk.

include $(TOPDIR)/rules.mk

# 这三个变量由 tools/build-station.sh 通过 sed 替换:
#   PKG_NAME       = sc-station-scloud / sc-station-mantouyun
#   PKG_VERSION    = 5.0.0 (跟 desktop client 同版本号)
#   PKG_RELEASE    = 1 (重 build 同 version bump 这个)
#   PKG_BRAND_ZH   = SCloud / 馒头云 (中文显示名, LuCI 菜单用)
#
# phase 0 stub: 占位常量, build-station.sh 实际跑会 sed 改.
PKG_NAME:=sc-station
PKG_VERSION:=5.0.0
PKG_RELEASE:=1

PKG_LICENSE:=Proprietary
PKG_MAINTAINER:=SCloud Family <noreply@example.com>

# mihomo 是 Go static binary, 没 ELF .dynamic section. OpenWRT 默认
# 对所有 $(INSTALL_BIN) 文件跑 rstrip.sh → patchelf 设 rpath, patchelf
# 在 static binary 上 fail. 跳过 strip — 二进制本身已经 strip 过 (mihomo
# release tarball 默认 stripped).
STRIP:=:
RSTRIP:=:

include $(INCLUDE_DIR)/package.mk

# Package 定义 — Section 跟 OpenClash / openclash 之类一致放 net/
# (用户 LuCI 装的时候在 "Network" 分类下找得着), Category 也用 Network.
define Package/$(PKG_NAME)
  SECTION:=net
  CATEGORY:=Network
  TITLE:=SCloud VPN proxy (mihomo + LuCI) — phase 0 stub
  # Depends:
  #   ca-bundle        — mihomo 需要 HTTPS root certs 拉订阅
  #   curl             — 拉订阅 + sc-station.init 用 (echo + curl)
  #   (jq 已去掉 — sc-api.sh 用 busybox grep/sed 解析 JSON, 不依赖 jq 也不依赖
  #    jsonfilter; 5.1.2-3 发现精简/自编固件连 jsonfilter 都没装, grep/sed 才一定在)
  #   luci-base        — LuCI 自家依赖, dispatch 用
  #   luci-compat      — **旧 server-side CBI (Map/SimpleForm + form()/cbi()
  #                       dispatch) 在 OpenWrt 21.02+ 已挪进 luci-compat,
  #                       luci-base 不再含旧 CBI 渲染**。我们 login.lua /
  #                       overview.lua 用的就是旧 CBI, 不显式依赖它在纯新
  #                       LuCI 环境会找不到 luci.cbi / simpleform 模板。
  #   (kmod-nft-tproxy 5.1.2-2 起从硬依赖去掉, 改 init 运行时检查 — 见下)
  #   ip-full          — 策略路由 `ip rule`/`ip route ... table` 配 fwmark 路由,
  #                       busybox 的 ip 不支持 table/pref (TPROXY 必须)
  #   (用户决策: 完全照搬 OpenClash 的 nft TPROXY, **不再用 mihomo 内置 TUN**,
  #    所以去掉 kmod-tun。dnsmasq 是 OpenWrt 默认 LAN DNS、firewall4 默认装,
  #    都不用显式依赖。)
  #
  #   **kmod-nft-socket 已去掉** (2026-06-07): tproxy.nft 实际**没用** `socket`
  #   匹配 —— 我们只代理 LAN 转发 (prerouting hook), 没有 output 链/防环路,
  #   不需要 `socket transparent` 那套。OpenClash 依赖它是因为它代理路由器
  #   本机 output 流量。grep 全 files/ 只在注释里出现过 socket, 没有实际规则。
  #   去掉它省一个 kmod 依赖 —— **kmod 在 snapshot 上最容易 "cannot find
  #   dependency"** (snapshot kmod feed 按内核版本轮换, 旧内核的 kmod 会从当前
  #   镜像删掉)。客户 rockchip/armv8 报的 install 错就是它跟 kmod-nft-tproxy
  #   都拉不到。能少一个是一个。
  # **去掉 +jq (5.1.2-2) + 去掉 +kmod-nft-tproxy (改运行时检查)**。JSON 解析
  # 5.1.2-3 又从 jsonfilter 换成 busybox grep/sed (精简固件连 jsonfilter 都没装)。
  # 客户多在 snapshot / 自编固件 (Kiddin' 等), kmod 源按内核版本轮换 — 旧内核的
  # kmod-nft-tproxy 从当前镜像删掉 → 永远 "cannot find dependency" 装不上; jq 也
  # 常因 liboniguruma 依赖装不上。这俩硬依赖把整个 .ipk 卡在装不上。改法:
  # JSON 解析用 busybox grep/sed (任何固件一定有); nft tproxy 这种代理专用固件
  # 多半已编进内核, 改成
  # sc-station.init service_started 加载规则后运行时检查 nft 表在不在, 缺了
  # fail-open + 明确报错让用户自己 opkg install kmod-nft-tproxy。这样 .ipk 在
  # 任何 OpenWrt (官方/snapshot/自编) 上都能装上, 不会被依赖卡死。
  DEPENDS:=+ca-bundle +curl +luci-base +luci-compat +ip-full
  PKGARCH:=all
endef

define Package/$(PKG_NAME)/description
  Phase 0 stub. Subscribe to a SCloud / 馒头云 plan, run mihomo as a
  transparent proxy gateway for LAN devices. LuCI configuration UI;
  paste an OSS manifest URL, pick a node, click connect.
endef

# Build: 没 native compile, 全 Lua + shell + 预 fetch 好的 mihomo binary.
# build-station.sh 在 Docker SDK 容器**之外**先把 mihomo binary 下到
# ./files/sccore (跟 build-station.sh 同款约定), 这里 Makefile 直接
# install copy. mihomo 跟 arch 强相关, build-station.sh 知道 arch
# 选对应 binary, Makefile 不动脑筋.
define Build/Compile
	# 验证 mihomo binary 已经被 build-station.sh 放好.
	test -x ./files/sccore || \
		(echo "ERROR: ./files/sccore not found. Run tools/build-station.sh, " \
		      "don't make this Makefile directly." >&2; exit 1)
endef

# 把 files/luasrc/htdocs 装到 image 对应路径.
define Package/$(PKG_NAME)/install
	# procd init script
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/sc-station.init $(1)/etc/init.d/sc-station

	# UCI default config
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/sc-station.config $(1)/etc/config/sc-station

	# Shell API client lib (LuCI Lua 通过 io.popen 调它)
	$(INSTALL_DIR) $(1)/usr/lib/sc-station
	$(INSTALL_BIN) ./files/sc-api.sh $(1)/usr/lib/sc-station/sc-api.sh

	# 站点身份 (brand / 端点 / 加密开关) — build-station.sh 生成。**装到
	# /usr/lib 而非 /etc/config = 不是 conffile, 每次升级必覆盖**。postinst 据此
	# uci set 刷新 /etc/config/sc-station: 后者是 conffile, 用户登录改过后升级会
	# 保留旧值, 新 build 的端点 / encrypt_requests 否则不生效 → 加密站点 (kmlab)
	# 升级后仍按明文登录被中间件反扫描 404 (用户实测 5.1.2-7 还是 404)。
	$(INSTALL_DATA) ./files/station.env $(1)/usr/lib/sc-station/station.env

	# TPROXY nftables 规则 + geodata → mihomo working dir /etc/sc-station/
	# (sc-station.init 的 SC_NFT / mihomo `-d` 目录)。geodata-mode: true 用 .dat,
	# build-station.sh fetch 进 ./files/geodata/ (不让 mihomo 启动时下载 = 修
	# "MMDB invalid, remove and download" 国内卡死)。
	$(INSTALL_DIR) $(1)/etc/sc-station
	$(INSTALL_DATA) ./files/tproxy.nft $(1)/etc/sc-station/tproxy.nft
	$(INSTALL_DATA) ./files/geodata/geoip.dat $(1)/etc/sc-station/geoip.dat
	$(INSTALL_DATA) ./files/geodata/geosite.dat $(1)/etc/sc-station/geosite.dat

	# LuCI Lua: controller + CBI models
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/controller
	$(INSTALL_DATA) ./luasrc/controller/sc-station.lua \
		$(1)/usr/lib/lua/luci/controller/sc-station.lua

	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/model/cbi/sc-station
	$(INSTALL_DATA) ./luasrc/model/cbi/sc-station/login.lua \
		$(1)/usr/lib/lua/luci/model/cbi/sc-station/login.lua
	$(INSTALL_DATA) ./luasrc/model/cbi/sc-station/overview.lua \
		$(1)/usr/lib/lua/luci/model/cbi/sc-station/overview.lua

	# 概览页仪表盘模板 (overview.lua 的 SimpleSection 用)
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/view/sc-station
	$(INSTALL_DATA) ./luasrc/view/sc-station/dashboard.htm \
		$(1)/usr/lib/lua/luci/view/sc-station/dashboard.htm

	# mihomo binary — build-station.sh 已经 fetch 进 ./files/sccore,
	# Makefile 直接 install. 路径 /usr/bin/sccore 跟 sc-station.init
	# 的 SC_BIN 一致. phase 3 改 brand-specific 命名 (sccore /
	# mantouyun-core).
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) ./files/sccore $(1)/usr/bin/sccore

	# 加密助手 sc-crypto (AES-128-GCM, 给 cu.k 这种只认加密请求的中间件用)。
	# build-station.sh **只为 encryptRequests=true 的站点**交叉编译它放进
	# files/sc-crypto; 明文站点没这文件 → shell 条件跳过 (文件不在不报错)。
	if [ -x ./files/sc-crypto ]; then \
		$(INSTALL_BIN) ./files/sc-crypto $(1)/usr/bin/sc-crypto; \
	fi

	# phase 1 还没加 LuCI 静态资源 (icon / CSS / JS), CBI HTML 内联
	# 够用. phase 2 LAN 设备列表 / 节点列表 UI 复杂了再拆 htdocs/.
endef

# postinst: 装完 enable + start 服务. uninstall 时反过来.
define Package/$(PKG_NAME)/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	# 不在 sysupgrade 路径才操作 (sysupgrade 时 SDK 自己处理 init).
	#
	# **每次 (重)装刷新站点身份到 UCI** —— /etc/config/sc-station 是 conffile,
	# 用户登录 (写 auth_token) / 改设置后, opkg|apk 升级会**保留旧值**, 新 build
	# 烧的端点 / encrypt_requests 否则不生效。最坑的是加密站点 (kmlab km.k):
	# 旧包没 encrypt_requests, 升级保留旧 conffile → 登录仍走明文 → 反扫描中间件
	# 返 404 (用户实测 "5.1.2-7 还是 404")。station.env 不是 conffile (每次必覆盖),
	# 这里 source 它逐字段 uci set 刷新 identity, **保留用户态** (auth_token /
	# enabled / selected_node / user_email 不动)。明文站点也受益 (端点变更生效)。
	if [ -f /usr/lib/sc-station/station.env ]; then
		. /usr/lib/sc-station/station.env
		if [ -n "$$SC_STATION" ]; then
			uci -q set sc-station.config.brand="$$SC_BRAND"
			uci -q set sc-station.config.station="$$SC_STATION"
			uci -q set sc-station.config.panel_url="$$SC_PANEL_URL"
			uci -q set sc-station.config.oss_urls="$$SC_OSS_URLS"
			uci -q set sc-station.config.api_endpoints="$$SC_API_ENDPOINTS"
			uci -q set sc-station.config.panel_endpoints="$$SC_PANEL_ENDPOINTS"
			uci -q set sc-station.config.sec_password="$$SC_SEC_PASSWORD"
			uci -q set sc-station.config.encrypt_requests="$$SC_ENCRYPT_REQUESTS"
			uci -q set sc-station.config.version="$$SC_VERSION"
			uci -q commit sc-station
		fi
	fi
	# 覆盖安装后**下次进概览强制刷新一次节点** (5.1.5-4): 旧 subscribe.yaml 还在,
	# overview 以前看到有节点就不拉 = 一直用旧节点。拉不到新的则回退用已保存的节点。
	# (需要重新登录的情况 login.lua 也会打同一标记; 未登录时概览不显示, 标记无害。)
	uci -q set sc-station.config.pending_refresh='1'
	uci -q commit sc-station
	# **清 LuCI dispatch 缓存** —— 控制器路由改了 (post→call + 新增 display/conncheck),
	# 但 /tmp/luci-indexcache 缓存旧路由 → 升级后 GET 改过的 action 返 405、新 action
	# 404 (这个 ucode LuCI Master 按 mtime 失效不可靠; 客户实测升级后停止/切换/测速全
	# 405、网站检查 404, 而 SSH 直接 start mihomo 正常)。清掉强制下次请求重建索引。
	rm -f /tmp/luci-indexcache* 2>/dev/null
	rm -rf /tmp/luci-modulecache 2>/dev/null
	rm -rf /tmp/luci-templatecache 2>/dev/null
	/etc/init.d/sc-station enable
	# **跑一次 start 把服务 + reload 触发器注册进 procd**。只 enable 不 start 的话,
	# procd 直到下次重启才知道有这个服务 → 用户登录后勾"启用"点"保存并应用", config
	# 变更事件没人接 → 服务不启动, 得手点启动 (客户实测)。start 不等于强行开代理:
	# start_service 看 UCI enabled —— 新装 enabled=0 只注册不起 mihomo (仍是用户去
	# LuCI 登录启用才真正启动, 跟 OpenClash 一致); 升级且原来就启用 (enabled=1) 则
	# 恢复运行 (prerm 升级时停了它), 跟「启用」勾选状态一致。输出丢弃, 不进装包对话框。
	/etc/init.d/sc-station start >/dev/null 2>&1
	echo "sc-station installed. Configure via LuCI → Network → SCloud VPN."
}
exit 0
endef

define Package/$(PKG_NAME)/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	# 停服务清规则 (含 nft IPv6 DNS 劫持表) + 关自启。IPv6 已改温和处理 (不动
	# dhcp/network), 卸载无需恢复 RA/DHCPv6。
	/etc/init.d/sc-station stop 2>/dev/null
	/etc/init.d/sc-station disable
}
exit 0
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
