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
  #   jq               — sc-station.init 解析 station.json + mihomo
  #                       /configs HTTP API response
  #   luci-base        — LuCI 自家依赖, dispatch/cbi 用
  #   kmod-nft-tproxy  — phase 2 透明代理需要 (nftables tproxy)
  #                       phase 0 stub 不严格要这个, 留到 phase 2 加
  DEPENDS:=+ca-bundle +curl +jq +luci-base
  PKGARCH:=all
endef

define Package/$(PKG_NAME)/description
  Phase 0 stub. Subscribe to a SCloud / 馒头云 plan, run mihomo as a
  transparent proxy gateway for LAN devices. LuCI configuration UI;
  paste an OSS manifest URL, pick a node, click connect.
endef

# Build: phase 0 stub 没真编译, 实际只是 dispatch luasrc/htdocs/files
# 装到 image. mihomo binary 来自 build-station.sh 在 docker 外部 fetch
# 然后塞进 $(PKG_BUILD_DIR)/files/.
define Build/Compile
	# phase 0 stub — phase 1 加 mihomo binary 复制 + maybe 任何 native
	# 编译 (currently 无 native code, 全 Lua + JS + shell).
	true
endef

# 把 files/htdocs/luasrc 装到 image 对应路径.
define Package/$(PKG_NAME)/install
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/sc-station.init $(1)/etc/init.d/sc-station

	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/sc-station.config $(1)/etc/config/sc-station

	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/controller
	$(INSTALL_DATA) ./luasrc/controller/sc-station.lua \
		$(1)/usr/lib/lua/luci/controller/sc-station.lua

	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/model/cbi/sc-station
	$(INSTALL_DATA) ./luasrc/model/cbi/sc-station/overview.lua \
		$(1)/usr/lib/lua/luci/model/cbi/sc-station/overview.lua

	$(INSTALL_DIR) $(1)/www/luci-static/sc-station
	# phase 1 加 JS / CSS / icon 复制 (htdocs/ 下).

	# phase 1 加 mihomo binary 装到 /usr/bin/sccore (或 station-specific
	# name).
endef

# postinst: 装完 enable + start 服务. uninstall 时反过来.
define Package/$(PKG_NAME)/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	# 不在 sysupgrade 路径才操作 (sysupgrade 时 SDK 自己处理 init).
	/etc/init.d/sc-station enable
	# 不 auto-start — 用户去 LuCI 配 订阅 才启. 跟 OpenClash 一致.
	echo "sc-station installed. Configure via LuCI → Network → SCloud VPN."
}
exit 0
endef

define Package/$(PKG_NAME)/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	/etc/init.d/sc-station stop 2>/dev/null
	/etc/init.d/sc-station disable
}
exit 0
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
