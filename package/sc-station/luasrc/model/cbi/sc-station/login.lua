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

    -- 先走 **OSS 端点发现 + 自动选活端点** (跟 Flutter 一致):
    -- sc_api_resolve_panel 候选 OSS → apiEndpoints → panelEndpoints, probe 选第一个
    -- 明文 API 真能用的 (看 body 有没有 .data, **不看状态码** —— 这 Xboard 变种
    -- 404 也算成功)。加密中间件 (要 x-salt) body 解不了会被跳过, 回落明文 panel。
    -- $(resolve) 输出喂给 set_panel 再 login。运营方换地址只更新 OSS, 不用重发 .ipk。
    local cmd_login = string.format(
        ". /usr/lib/sc-station/sc-api.sh && " ..
        "sc_api_set_panel \"$(sc_api_resolve_panel %s %s %s)\" && " ..
        "sc_api_login %s %s 2>&1",
        shell_escape(oss_urls), shell_escape(api_endpoints),
        shell_escape(panel_endpoints), shell_escape(em), shell_escape(pw))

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

    -- 立即拉 mihomo YAML 存本地 (跟 Win10 一致, **不存 5 分钟过期的
    -- subscribe_url**)。sc_api_fetch_to_file: getSubscribe 拿稳定 subscribe
    -- token → client/subscribe?flag=meta (UA clash.meta) 拉 YAML 写
    -- /etc/sc-station/subscribe.yaml, 输出 subscribe token 存 UCI 供刷新复用。
    -- 重新 resolve (io.popen 是新进程, 上面的 set_panel 不持久)。
    local cmd_fetch = string.format(
        ". /usr/lib/sc-station/sc-api.sh && " ..
        "sc_api_set_panel \"$(sc_api_resolve_panel %s %s %s)\" && " ..
        "sc_api_fetch_to_file %s /etc/sc-station/subscribe.yaml 2>&1",
        shell_escape(oss_urls), shell_escape(api_endpoints),
        shell_escape(panel_endpoints), shell_escape(token))
    local h2 = io.popen(cmd_fetch)
    local sub_token = h2:read("*a") or ""
    h2:close()
    sub_token = sub_token:gsub("%s+$", "")

    -- 登录成功了 → **无论拉节点成不成功都存 auth_token + 进 overview** ——
    -- 拉节点失败 (端点偶发 / token) 不该卡在登录页报错, 让用户进概览页手动点
    -- "刷新节点"重试 (用户建议)。
    uci:set("sc-station", "config", "auth_token", token)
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
