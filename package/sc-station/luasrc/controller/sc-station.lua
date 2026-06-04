-- LuCI controller — phase 1 实质.
--
-- Dispatch:
--   未登录 (UCI 没 auth_token) → /admin/services/sc-station → login.lua
--   已登录 → overview.lua (套餐信息 + 节点 + 启停 + 刷新订阅)
--
-- 退出登录: /admin/services/sc-station/logout → 清 UCI token + 回登录页.

module("luci.controller.sc-station", package.seeall)

function index()
    local uci = require("luci.model.uci").cursor()
    local brand = uci:get("sc-station", "config", "brand") or "SCloud VPN"
    local token = uci:get("sc-station", "config", "auth_token") or ""
    local logged_in = (token ~= "")

    -- 主菜单 entry — 永远显示, alias 走 dispatch (登录/未登录页区分在 dispatch
    -- 行为里, 不在 menu 里).
    entry({"admin", "services", "sc-station"},
        alias("admin", "services", "sc-station", "main"),
        brand, 60)

    -- 主入口: 已登录 → overview, 未登录 → login.
    if logged_in then
        entry({"admin", "services", "sc-station", "main"},
            cbi("sc-station/overview"), _("概览"), 10)
    else
        -- ⚠️ login.lua 是 SimpleForm, **必须用 form() 不能用 cbi()** ——
        -- cbi() 是给 Map (UCI 配置表单) 的, 它用 cbi.htm 模板; SimpleForm
        -- 要用 simpleform.htm 模板 (form() 才挂对)。两者 CSRF token 字段
        -- 注入/校验机制不同, 错配会让登录提交报 "表单令牌不匹配 / Form
        -- token mismatch" (POST token ≠ session authtoken), 请求根本进不到
        -- m.handle。overview 是 Map 所以下面继续用 cbi() 是对的。
        entry({"admin", "services", "sc-station", "main"},
            form("sc-station/login"), _("登录"), 10)
    end

    -- Logout action — 清 token + 回登录页. POST only 防 CSRF 误触.
    entry({"admin", "services", "sc-station", "logout"},
        post(do_logout), nil).leaf = true

    -- 状态 JSON endpoint — overview 页 AJAX 拉 mihomo 当前状态 (run/stop +
    -- 已选节点). 单独 endpoint 是因为 CBI 渲染时不方便实时拉 mihomo.
    entry({"admin", "services", "sc-station", "status"},
        call("action_status"), nil).leaf = true

    -- 刷新订阅 action — POST, 调 sc-api.sh getSubscribe + 写 UCI.
    entry({"admin", "services", "sc-station", "refresh_subscribe"},
        post(action_refresh_subscribe), nil).leaf = true

    -- 启 / 停 mihomo — POST, 走 /etc/init.d/sc-station.
    entry({"admin", "services", "sc-station", "start"},
        post(action_start), nil).leaf = true
    entry({"admin", "services", "sc-station", "stop"},
        post(action_stop), nil).leaf = true
end

function do_logout()
    local uci = require("luci.model.uci").cursor()
    uci:set("sc-station", "config", "auth_token", "")
    uci:set("sc-station", "config", "subscription_url", "")
    uci:commit("sc-station")
    -- 停 mihomo 再回登录页 — 没订阅没法跑.
    os.execute("/etc/init.d/sc-station stop 2>/dev/null")
    luci.http.redirect(luci.dispatcher.build_url("admin", "services", "sc-station"))
end

function action_status()
    local sys = require("luci.sys")
    local uci = require("luci.model.uci").cursor()
    local running = (sys.call("pgrep -x sccore >/dev/null") == 0) or
                    (sys.call("pgrep -x mantouyun-core >/dev/null") == 0) or
                    (sys.call("pgrep -x scloud-core >/dev/null") == 0)
    luci.http.prepare_content("application/json")
    luci.http.write_json({
        running = running,
        selected_node = uci:get("sc-station", "config", "selected_node") or "",
        mode = uci:get("sc-station", "config", "mode") or "sidecar",
    })
end

function action_refresh_subscribe()
    local uci = require("luci.model.uci").cursor()
    local token = uci:get("sc-station", "config", "auth_token") or ""
    local oss_urls = uci:get("sc-station", "config", "oss_urls") or ""
    local api_endpoints = uci:get("sc-station", "config", "api_endpoints") or ""
    local panel_endpoints = uci:get("sc-station", "config", "panel_endpoints") or ""
    if api_endpoints == "" then
        api_endpoints = uci:get("sc-station", "config", "panel_url") or ""
    end
    if token == "" or (api_endpoints == "" and oss_urls == "") then
        luci.http.status(401, "Not logged in")
        return
    end
    -- 调 sc-api.sh getSubscribe, 写 UCI。先 OSS 发现 + probe 选活端点 (跟 login
    -- 一致, OSS → api → panel), $(resolve) 输出喂给 set_panel。
    local cmd = string.format(
        ". /usr/lib/sc-station/sc-api.sh && " ..
        "sc_api_set_panel \"$(sc_api_resolve_panel '%s' '%s' '%s')\" && " ..
        "sc_api_get_subscribe '%s' 2>/dev/null",
        oss_urls:gsub("'", "'\\''"), api_endpoints:gsub("'", "'\\''"),
        panel_endpoints:gsub("'", "'\\''"), token:gsub("'", "'\\''"))
    local handle = io.popen(cmd)
    local sub_url = handle:read("*a")
    handle:close()
    sub_url = (sub_url or ""):gsub("%s+$", "")
    if sub_url == "" then
        luci.http.status(502, "Failed to refresh subscription")
        return
    end
    uci:set("sc-station", "config", "subscription_url", sub_url)
    uci:commit("sc-station")
    -- 重启 mihomo 让新订阅生效.
    os.execute("/etc/init.d/sc-station restart 2>/dev/null &")
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = true, subscription_url = sub_url })
end

function action_start()
    os.execute("/etc/init.d/sc-station start 2>/dev/null &")
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = true })
end

function action_stop()
    os.execute("/etc/init.d/sc-station stop 2>/dev/null")
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = true })
end
