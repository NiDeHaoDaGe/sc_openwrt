-- 登录 CBI — 跟桌面 / 手机 client 同一组用户名密码.
--
-- 流程:
--   1. 用户输 email + password
--   2. 点 "登录" → m.handle 调 sc-api.sh resolve_panel + sc_api_login
--   3. 拿到 token → 存 UCI auth_token + resolved_panel + user_email
--   4. 立即 redirect 到 overview —— **登录时不拉节点** (拉 YAML 走中间件慢, 同步
--      拉会让登录页卡死)。节点改由 overview 进页面后自动 AJAX 拉 (refresh_subscribe),
--      页面显示"正在获取节点…", 拉完翻"已获取"。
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
    -- 加密支持: encrypt_requests=1 的站点 (cu.k 这种只认 x-salt 的中间件) 给每个
    -- 请求加 x-salt + 加密 POST body (走 sc-crypto 助手)。明文站点 = "0"。
    local encrypt_requests = uci:get("sc-station", "config", "encrypt_requests") or "0"
    local sec_password = uci:get("sc-station", "config", "sec_password") or ""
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

    -- 加密站点: 在 sc-api 链最前面打开加密 (enable_crypto 校验 sc-crypto 助手 +
    -- 密码后置 SC_API_ENCRYPT=1)。用 && —— 助手缺失 (包没带 sc-crypto, 比如没重
    -- build) 时链断, 登录直接报 "sc-crypto 不存在", 比静默退明文再被加密中间件
    -- 404 误导更清楚。明文站点 (encrypt_requests=0) prelude 为空, 行为不变。
    local crypto_prelude = ""
    if encrypt_requests == "1" and sec_password ~= "" then
        crypto_prelude = "sc_api_enable_crypto " .. shell_escape(sec_password) .. " && "
    end

    -- OSS 端点发现 + 自动选活端点: resolve 候选 OSS → apiEndpoints →
    -- panelEndpoints, probe 选第一个明文 API 真能用的。
    -- **关键: login 和 fetch 共享一次 resolve** —— cmd_login 输出两行
    -- "token\npanel", 下面 fetch 复用同一个 panel, **不再二次 resolve**。二次
    -- resolve 会偶发 probe 失败 → fallback 到第一个候选(加密 cu.k) → fetch 拿到
    -- 加密响应 grep 不到 proxies → "未获取" (真机间歇复现, 重新登录又好 = 二次
    -- resolve 这次恰好选对 dbzk, **不是"5分钟校验"**)。
    -- **整条链 `{ ...; } 2>&1` 捕获 stderr** —— sc-api 的错误信息全走
    -- stderr, 但 io.popen 只抓 stdout。之前只在末尾 printf 上挂 2>&1,
    -- 失败时 `&&` 链在 printf **之前**就断了 (resolve / login 任一非 0),
    -- printf 不执行 → stdout 空 → result 空 → UI 永远显示 "登录失败:"
    -- 后面一片空白, 真因 (sc-api: ... 那行) 全丢了, 没法排错。
    -- 现在把整组 stderr 并进 stdout:
    --   成功 → "token\npanel" (成功路径 sc-api 不写 stderr, curl 都 2>/dev/null)
    --   失败 → "sc-api: login failed: ..." 等错误行 (下面 result:find
    --          'sc-api:' 认出来, m.message 就带上真因)。
    local cmd_login = string.format(
        "{ . /usr/lib/sc-station/sc-api.sh && " ..
        "%s" ..  -- crypto_prelude (加密站点 = "sc_api_enable_crypto '<pw>' && ", 明文 = "")
        "SC_P=$(sc_api_resolve_panel %s %s %s) && " ..
        "sc_api_set_panel \"$SC_P\" && " ..
        "SC_T=$(sc_api_login %s %s) && " ..
        "printf '%%s\\n%%s\\n' \"$SC_T\" \"$SC_P\" ; } 2>&1",
        crypto_prelude, shell_escape(oss_urls), shell_escape(api_endpoints),
        shell_escape(panel_endpoints), shell_escape(em), shell_escape(pw))

    local handle = io.popen(cmd_login)
    local result = handle:read("*a") or ""
    local ok = handle:close()
    -- 解码 \uXXXX → UTF-8 中文 —— Xboard/PHP json_encode 默认把非 ASCII (中文) 转义
    -- 成 "反斜杠 u + 四位十六进制" 形式, 不解码登录页会显示一串转义码而不是中文错误
    -- (本该是 "用户名或密码错误" 之类)。只处理 BMP (中文/符号够用, 不含 emoji)。
    local function decode_unicode(s)
        return (s:gsub("\\u(%x%x%x%x)", function(h)
            local cp = tonumber(h, 16)
            if cp < 0x80 then
                return string.char(cp)
            elseif cp < 0x800 then
                return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
            else
                return string.char(0xE0 + math.floor(cp / 0x1000),
                                   0x80 + math.floor(cp / 0x40) % 0x40,
                                   0x80 + cp % 0x40)
            end
        end))
    end
    result = decode_unicode(result:gsub("%s+$", ""))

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

    -- 登录成功 → 立即存 auth_token + resolved_panel + email, **登录时不拉节点** ——
    -- 拉 YAML 走中间件 + Xboard subscribe, 慢时几秒~十几秒, 同步拉会让登录页"卡死
    -- 无反应"。节点改由 overview 进页面后自动 AJAX 调 refresh_subscribe 拉 (复用已存
    -- 的 resolved_panel + auth_token, 不再二次 resolve), 页面显示"正在获取节点…" 拉完
    -- 翻"已获取"。subscribe_token 不再存 (本来就没人读, init 直接读 subscribe.yaml)。
    uci:set("sc-station", "config", "auth_token", token)
    uci:set("sc-station", "config", "resolved_panel", panel)
    uci:set("sc-station", "config", "user_email", em)
    -- **登录后强制刷新节点** (5.1.5-4): 本地已有 subscribe.yaml (覆盖安装 / 重新登录
    -- 时旧节点文件还在) 时, overview 以前看 has_nodes=true 就不拉, 一直用旧节点。打这个
    -- 标记让 overview 进页面无条件调一次 refresh_subscribe (action 开头即清标记, 只刷
    -- 一次); 拉不到新节点则回退用已保存的节点 (fetch 先写临时文件, 失败不碰旧文件)。
    uci:set("sc-station", "config", "pending_refresh", "1")
    uci:commit("sc-station")

    -- redirect 到 overview (固定注册的子路由, auth_token 已 commit)。
    luci.http.redirect(luci.dispatcher.build_url(
        "admin", "services", "sc-station", "overview"))
end

return m
