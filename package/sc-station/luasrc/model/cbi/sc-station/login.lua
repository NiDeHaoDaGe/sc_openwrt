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

-- **不在登录页显示后端 URL** —— 避免把中间件/面板地址暴露给用户, 也防
-- 截图外泄。(handle() 里自己 uci:get panel_url 调 API, 不依赖这里显示。)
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

    local oss_urls = uci:get("sc-station", "config", "oss_urls") or ""
    local api_endpoints = uci:get("sc-station", "config", "api_endpoints") or ""
    local panel_endpoints = uci:get("sc-station", "config", "panel_endpoints") or ""
    -- 旧包没 api_endpoints 字段 → 回落到 panel_url (apiEndpoints[0])。
    if api_endpoints == "" then
        api_endpoints = uci:get("sc-station", "config", "panel_url") or ""
    end
    if api_endpoints == "" and oss_urls == "" then
        m.message = "端点未配置 (检查 .ipk 是否完整安装)"
        return
    end

    -- 调 sc-api.sh — 通过 io.popen 跑 shell, 输出 stderr 也合并进 stdout
    -- 方便 caller 看错误.
    local function shell_escape(s)
        return "'" .. s:gsub("'", "'\\''") .. "'"
    end

    -- OSS 端点发现 + 自动选活端点: resolve 候选 OSS → apiEndpoints →
    -- panelEndpoints, probe 选第一个明文 API 真能用的。
    -- **关键: login 和 fetch 共享一次 resolve** —— cmd_login 输出两行
    -- "token\npanel", 下面 fetch 复用同一个 panel, **不再二次 resolve**。二次
    -- resolve 会偶发 probe 失败 → fallback 到第一个候选(加密 cu.k) → fetch 拿到
    -- 加密响应 grep 不到 proxies → "未获取" (真机间歇复现, 重新登录又好 = 二次
    -- resolve 这次恰好选对 dbzk, **不是"5分钟校验"**)。
    local cmd_login = string.format(
        ". /usr/lib/sc-station/sc-api.sh && " ..
        "SC_P=$(sc_api_resolve_panel %s %s %s) && " ..
        "sc_api_set_panel \"$SC_P\" && " ..
        "SC_T=$(sc_api_login %s %s) && " ..
        "printf '%%s\\n%%s\\n' \"$SC_T\" \"$SC_P\" 2>&1",
        shell_escape(oss_urls), shell_escape(api_endpoints),
        shell_escape(panel_endpoints), shell_escape(em), shell_escape(pw))

    local handle = io.popen(cmd_login)
    local result = handle:read("*a") or ""
    local ok = handle:close()
    result = result:gsub("%s+$", "")

    -- login 成功 → "token\npanel"; 失败时 sc_api_login 的 "sc-api:..." stderr
    -- 会因 && 链断让 printf 不执行, result 只含错误行。
    if not ok or result:find("sc%-api:") or result == "" then
        m.message = "登录失败: " .. result
        return
    end

    -- 解析两行: 第一行 token, 第二行 login 验证过的 panel (fetch 复用它)
    local token = result:match("^([^\n]*)")
    local panel = result:match("([^\n]*)$")
    if not token or token == "" then
        m.message = "登录返回异常: " .. result
        return
    end

    -- 立即拉 mihomo YAML 存本地。**复用 login 验证过的 panel** (不再二次
    -- resolve, 避免偶发 fallback 到加密 cu.k 导致 "未获取")。sc_api_fetch_to_file:
    -- getSubscribe 拿稳定 subscribe token → client/subscribe?flag=meta 拉 YAML
    -- 写 /etc/sc-station/subscribe.yaml。
    local cmd_fetch = string.format(
        ". /usr/lib/sc-station/sc-api.sh && " ..
        "sc_api_set_panel %s && " ..
        "sc_api_fetch_to_file %s /etc/sc-station/subscribe.yaml 2>&1",
        shell_escape(panel), shell_escape(token))
    local h2 = io.popen(cmd_fetch)
    local sub_token = h2:read("*a") or ""
    h2:close()
    sub_token = sub_token:gsub("%s+$", "")

    -- 登录成功了 → **无论拉节点成不成功都存 auth_token + 进 overview** ——
    -- 拉节点失败不该卡在登录页, 让用户进概览页手动"刷新节点"重试。
    -- **存 resolved_panel** 供 refresh 复用 (refresh 也不再二次 resolve)。
    uci:set("sc-station", "config", "auth_token", token)
    uci:set("sc-station", "config", "resolved_panel", panel)
    uci:set("sc-station", "config", "user_email", em)
    if sub_token ~= "" and not sub_token:find("sc%-api:") then
        uci:set("sc-station", "config", "subscribe_token", sub_token)
    end
    uci:commit("sc-station")

    -- redirect 到 overview (固定注册的子路由, auth_token 已 commit)。
    luci.http.redirect(luci.dispatcher.build_url(
        "admin", "services", "sc-station", "overview"))
end

return m
