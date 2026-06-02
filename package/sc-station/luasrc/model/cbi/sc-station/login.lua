-- 登录 CBI — 跟桌面 / 手机 client 同一组用户名密码.
--
-- 流程:
--   1. 用户输 email + password
--   2. 点 "登录" → on_commit 调 sc-api.sh sc_api_login
--   3. 拿到 token → 立刻调 sc_api_get_subscribe 拿 subscribe_url
--   4. 写 UCI auth_token + subscription_url + brand 之类
--   5. 重启 sc-station service 让 mihomo 用新订阅
--   6. redirect 到 overview
--
-- 未登录时 controller dispatch 走这一页 (不是 overview).

local uci = require("luci.model.uci").cursor()
local fs = require("nixio.fs")
local nixio = require("nixio")

local m, s, o

-- 标题用 station 的 brand (build-station.sh 写进 UCI), 不要硬编码 ——
-- 否则所有站点都显示 "SCloud VPN", 馒头云等站点品牌名就错了。
local brand = uci:get("sc-station", "config", "brand") or "SCloud"

m = SimpleForm("sc_station_login",
    "登录 " .. brand,
    "用桌面 / 手机 客户端同一组账号密码登录, 系统会自动获取订阅链接.")

m.reset = false

-- 显示 panel base URL (UCI 里 build-station.sh 写入, 用户不动). 让用户
-- 知道在登录到哪个面板.
local panel_url = uci:get("sc-station", "config", "panel_url") or "(未配置)"
s = m:section(SimpleSection, "", "登录到: " .. panel_url)

s = m:section(SimpleSection, "", "")

email = s:option(Value, "email", "邮箱")
email.rmempty = false
email.datatype = "string"

password = s:option(Value, "password", "密码")
password.rmempty = false
password.password = true   -- 渲染成 <input type="password">

-- Submit handler.
function m.handle(self, state, data)
    if state ~= FORM_VALID then return end

    local em = data.email or ""
    local pw = data.password or ""
    if em == "" or pw == "" then
        m.message = "邮箱和密码不能为空"
        return
    end

    local panel = uci:get("sc-station", "config", "panel_url") or ""
    if panel == "" then
        m.message = "panel_url 未配置 (检查 .ipk 是否完整安装)"
        return
    end

    -- 调 sc-api.sh — 通过 io.popen 跑 shell, 输出 stderr 也合并进 stdout
    -- 方便 caller 看错误.
    local function shell_escape(s)
        return "'" .. s:gsub("'", "'\\''") .. "'"
    end

    local cmd_login = string.format(
        ". /usr/lib/sc-station/sc-api.sh && sc_api_set_panel %s && " ..
        "sc_api_login %s %s 2>&1",
        shell_escape(panel), shell_escape(em), shell_escape(pw))

    local handle = io.popen(cmd_login)
    local result = handle:read("*a") or ""
    local ok = handle:close()
    result = result:gsub("%s+$", "")

    -- sc_api_login 成功时 stdout 是 token (无前缀); 失败时 stderr 一行
    -- "sc-api: ..." . 简单 heuristic: 含 "sc-api:" 就是失败.
    if not ok or result:find("sc%-api:") or result == "" then
        m.message = "登录失败: " .. result
        return
    end

    local token = result

    -- 立即拉 subscribe URL.
    local cmd_sub = string.format(
        ". /usr/lib/sc-station/sc-api.sh && sc_api_set_panel %s && " ..
        "sc_api_get_subscribe %s 2>&1",
        shell_escape(panel), shell_escape(token))
    local h2 = io.popen(cmd_sub)
    local sub_url = h2:read("*a") or ""
    h2:close()
    sub_url = sub_url:gsub("%s+$", "")

    if sub_url == "" or sub_url:find("sc%-api:") then
        m.message = "登录成功但获取订阅链接失败: " .. sub_url
        return
    end

    uci:set("sc-station", "config", "auth_token", token)
    uci:set("sc-station", "config", "subscription_url", sub_url)
    uci:set("sc-station", "config", "user_email", em)
    uci:commit("sc-station")

    -- redirect 到 overview (重 dispatch 因为现在 logged_in = true).
    luci.http.redirect(luci.dispatcher.build_url(
        "admin", "services", "sc-station"))
end

return m
