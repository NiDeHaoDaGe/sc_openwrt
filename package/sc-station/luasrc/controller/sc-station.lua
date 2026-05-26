-- LuCI controller — phase 0 stub.
--
-- 注册 LuCI 菜单: 网络 → SCloud VPN (或 brand 中文名). 点进去走 CBI
-- model/cbi/sc-station/overview.lua 渲染配置页.
--
-- 跟 OpenClash / luci-app-mihomo 同款风格. 模块名 `sc-station` 跟
-- package name + uci config name 全部对应, 一致路径方便代码 navigate.

module("luci.controller.sc-station", package.seeall)

function index()
    -- 主菜单入口. position 60 让它在 "Network" 类别里靠近其他 VPN /
    -- 防火墙 entry. _("...") 走 LuCI i18n; phase 0 没准备中文 .po
    -- 文件, 直接 hardcode 中文字符串 (LuCI 默认 zh_cn 没 .po 也能 fallback).
    --
    -- brand 信息从 uci 读 — postinst 写 'brand' 字段. 没 uci 时
    -- fallback "SCloud VPN" 避免 LuCI menu 空白.
    local uci = require("luci.model.uci").cursor()
    local brand = uci:get("sc-station", "config", "brand") or "SCloud VPN"

    -- 主菜单. controller "sc-station" / action "overview" → URL
    -- `/cgi-bin/luci/admin/services/sc-station/overview`.
    entry({"admin", "services", "sc-station"}, alias("admin", "services",
        "sc-station", "overview"), brand, 60)

    -- Overview 子页 — CBI 渲染.
    entry({"admin", "services", "sc-station", "overview"},
        cbi("sc-station/overview"), _("概览"), 10)

    -- phase 1+ 加:
    --   * "节点" 子页 — 节点列表 + 切换
    --   * "日志" 子页 — tail /tmp/log/sc-station/mihomo.log
    --   * "状态" JSON endpoint — AJAX 拉 running/stopped + mihomo
    --     /traffic stats
end
