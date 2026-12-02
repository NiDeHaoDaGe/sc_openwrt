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

    -- 顶层菜单 → **动态 dispatch** (action_main 每次请求读 auth_token 再 redirect)。
    -- ⚠️ **绝不能**在 index() 里 `if logged_in then entry(overview) else entry(login)`
    -- —— index() 的结果被 LuCI 缓存进 /tmp/luci-indexcache, 登录后 auth_token
    -- 写进 UCI 了但缓存不刷新, "main" 仍指向 login → **登录成功也跳回登录页**
    -- (这就是"登录后不报错又跳回登录界面"的根因)。
    -- 改成: 固定注册 login + overview 两个子路由 (不依赖 auth_token, 缓存无害),
    -- 顶层 call 每次请求动态 redirect 到对的那个。
    entry({"admin", "services", "sc-station"},
        call("action_main"), brand, 60)

    -- ⚠️ login.lua 是 SimpleForm → **必须用 form()** (不能 cbi(), 否则提交报
    -- "表单令牌不匹配": simpleform.htm 跟 cbi.htm 的 CSRF token 机制不同)。
    -- overview.lua 是 Map → cbi()。两个都**固定注册**, 不依赖 auth_token。
    entry({"admin", "services", "sc-station", "login"},
        form("sc-station/login"), nil)
    entry({"admin", "services", "sc-station", "overview"},
        cbi("sc-station/overview"), nil)

    -- Logout action — 清 token + 回登录页。**用 call (接受 GET)** —— overview 的
    -- "退出登录"是 <a href> 链接 (GET), 用 post() 会 405 Method Not Allowed
    -- (用户实测点退出跳 405)。登出 CSRF 风险低 (最多被诱导登出, 重新登录即可)。
    entry({"admin", "services", "sc-station", "logout"},
        call("do_logout"), nil).leaf = true

    -- 状态 JSON endpoint — overview 页 AJAX 拉 mihomo 当前状态 (run/stop +
    -- 已选节点). 单独 endpoint 是因为 CBI 渲染时不方便实时拉 mihomo.
    entry({"admin", "services", "sc-station", "status"},
        call("action_status"), nil).leaf = true

    -- ⚠️ **post()/call() 第一个参数必须是方法的「字符串名」, 不能传函数本身**!
    -- 新版 ucode LuCI (23.05+) 把我们的 Lua action 通过 ucodebridge.lua 桥接,
    -- 桥用 `lcall.call(modname, method, ...)` 按**名字**调; 传函数值 → method 是
    -- nil → "attempt to concatenate local 'method' (a nil value)" → 500, 动作根本
    -- 没执行 (真机实测: start/stop/refresh/select/delay 全 500, 而字符串名的
    -- status/proxies 正常)。下面全部用字符串名, 跟上面 call("action_status") 对齐。
    -- 刷新订阅 / 启 / 停 —— **也全用 call() (GET)**。原因同 select_node/group_delay:
    -- 这个 ucode LuCI 下 post() 的 CSRF 校验会读 POST body (formvalue token) → 卡死无
    -- 响应 (客户首屏"正在获取节点…"一直转就是 refresh 的 POST 卡这, 根本没跑到 sc-api)。
    -- 这三个 action 本身不读参数 (读 UCI), GET 直接能用。
    entry({"admin", "services", "sc-station", "refresh_subscribe"},
        call("action_refresh_subscribe"), nil).leaf = true
    entry({"admin", "services", "sc-station", "start"},
        call("action_start"), nil).leaf = true
    entry({"admin", "services", "sc-station", "stop"},
        call("action_stop"), nil).leaf = true

    -- 节点列表 / 切换 / 测延迟 —— **全用 call() (GET), 不用 post()**。
    -- ⚠️ 这个 ucode 版 LuCI Master 下, post() action 一旦读 luci.http.formvalue
    -- (解析 POST body) 就**整个挂住没响应** (真机实测: 切换/测延迟卡"切换中…",
    -- 而 mihomo PUT /proxies 直测 204 秒回 → 坐实是 LuCI 解析 POST body 卡死)。
    -- 不读 body 的 POST (refresh/start/stop 读 UCI) 不受影响。改 GET 走 URL query,
    -- formvalue 读 query 不碰 body → 不挂; 跟 status/proxies/logout 同款 call()。
    entry({"admin", "services", "sc-station", "proxies"},
        call("action_proxies"), nil).leaf = true
    entry({"admin", "services", "sc-station", "select_node"},
        call("action_select_node"), nil).leaf = true
    entry({"admin", "services", "sc-station", "group_delay"},
        call("action_group_delay"), nil).leaf = true
    -- 代理模式热切换 (规则 / 全局) → PATCH mihomo /configs {mode}。GET/call (同其他
    -- action, 避 ucode LuCI 的 POST body 卡死; 参数走 URL query)。
    entry({"admin", "services", "sc-station", "set_mode"},
        call("action_set_mode"), nil).leaf = true
    -- 中间件显示配置 (延迟打折) + 网站访问检查 (经代理测几个站点可达性+延迟)。GET/call。
    entry({"admin", "services", "sc-station", "display"},
        call("action_display"), nil).leaf = true
    entry({"admin", "services", "sc-station", "conncheck"},
        call("action_conncheck"), nil).leaf = true
end

-- 顶层动态 dispatch — 每次请求读 auth_token 再 redirect, 绕开 indexcache
-- (login/overview entry 固定注册不依赖 token, 这里动态选一个)。登录后立刻
-- 能进 overview 不用清缓存; 登出后立刻回 login。
function action_main()
    local uci = require("luci.model.uci").cursor()
    local token = uci:get("sc-station", "config", "auth_token") or ""
    local sub = (token ~= "") and "overview" or "login"
    luci.http.redirect(luci.dispatcher.build_url(
        "admin", "services", "sc-station", sub))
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
    local cport = uci:get("sc-station", "config", "controller_port") or "9090"
    -- 一次 curl mihomo /configs 同时拿到两样: ① mihomo 在跑没 (有响应即在跑 ——
    -- controller 端口被 listen 证明 mihomo 真在跑, 比 pgrep 准: pgrep 在 respawn
    -- 间隙偶发抓不到); ② 当前代理模式 mode (rule/global/direct), 给概览页「代理模式」
    -- 按钮高亮用。读的是 mihomo **实时** mode (热切换即时反映), 不是 UCI 缓存。
    local h = io.popen("curl -s --max-time 1 http://127.0.0.1:" .. cport .. "/configs 2>/dev/null")
    local cfg = h and h:read("*a") or ""
    if h then h:close() end
    local live_mode = cfg:match('"mode"%s*:%s*"(%a+)"')
    -- pgrep 作兜底 (-f 匹配完整命令行, 不用 -x: busybox pgrep -x 拿 /usr/bin/sccore
    -- 全路径精确比匹配不上进程名 "sccore" 会误判已停止)。
    local running = (cfg ~= "") or
                    (sys.call("pgrep -f /usr/bin/sccore >/dev/null 2>&1") == 0)
    -- has_nodes: subscribe.yaml 拉好没 (overview 轮询它把"正在获取节点…"翻"已获取")。
    local hf = io.open("/etc/sc-station/subscribe.yaml", "r")
    local has_nodes = (hf ~= nil)
    if hf then hf:close() end
    -- strategy: 优先 mihomo 实时 mode (小写统一), 没跑/拿不到则回落 UCI proxy_strategy
    -- (= 下次启动会用的模式), 都没有默认 rule。
    local strategy = (live_mode and live_mode:lower())
        or uci:get("sc-station", "config", "proxy_strategy") or "rule"
    -- 实际在用的数据平面 (proxy_mode=auto 时要看探测结果), init 装规则时写这个文件
    local dp = ""
    local df = io.open("/tmp/sc-station.dp", "r")
    if df then dp = (df:read("*l") or ""); df:close() end
    luci.http.prepare_content("application/json")
    luci.http.write_json({
        running = running,
        has_nodes = has_nodes,
        selected_node = uci:get("sc-station", "config", "selected_node") or "",
        mode = uci:get("sc-station", "config", "mode") or "sidecar",
        strategy = strategy,
        -- 概览页仪表盘用
        enabled = (uci:get("sc-station", "config", "enabled") == "1"),
        proxy_mode = uci:get("sc-station", "config", "proxy_mode") or "auto",
        dp = running and dp or "",
    })
end

function action_refresh_subscribe()
    local uci = require("luci.model.uci").cursor()
    -- 消费"登录/升级后强制刷新"标记 (login.lua / postinst 打的) —— 开头就清, 不论成败
    -- 只强刷一次, 避免拉取一直失败时每次进概览都停服务重拉。
    if uci:get("sc-station", "config", "pending_refresh") then
        uci:delete("sc-station", "config", "pending_refresh")
        uci:commit("sc-station")
    end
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
    -- 重拉 mihomo YAML 存本地。**优先复用 login 存的 resolved_panel** (不二次
    -- resolve, 避免偶发 fallback 到加密 cu.k → 刷新失败 = "刷新节点无用"); 没存
    -- 过才回退 OSS 发现 + probe。fetch_to_file: getSubscribe 拿稳定 token →
    -- client/subscribe?flag=meta + UA clash.meta + 写 subscribe.yaml。
    -- 加密站点 (encrypt_requests=1): 刷新订阅的 fetch (getSubscribe + 拉 YAML)
    -- 也要带 x-salt + 加密, 在 sc-api 链最前打开加密。明文站点 prelude 为空。
    local encrypt_requests = uci:get("sc-station", "config", "encrypt_requests") or "0"
    local sec_password = uci:get("sc-station", "config", "sec_password") or ""
    local crypto_prelude = ""
    if encrypt_requests == "1" and sec_password ~= "" then
        crypto_prelude = "sc_api_enable_crypto '" .. sec_password:gsub("'", "'\\''") .. "' && "
    end
    local rpanel = uci:get("sc-station", "config", "resolved_panel") or ""
    local cmd
    if rpanel ~= "" then
        cmd = string.format(
            "{ . /usr/lib/sc-station/sc-api.sh && " ..
            "%s" ..
            "sc_api_set_panel '%s' && " ..
            "sc_api_fetch_to_file '%s' /etc/sc-station/subscribe.yaml ; } 2>&1",
            crypto_prelude, rpanel:gsub("'", "'\\''"), token:gsub("'", "'\\''"))
    else
        cmd = string.format(
            "{ . /usr/lib/sc-station/sc-api.sh && " ..
            "%s" ..
            "sc_api_set_panel \"$(sc_api_resolve_panel '%s' '%s' '%s')\" && " ..
            "sc_api_fetch_to_file '%s' /etc/sc-station/subscribe.yaml ; } 2>&1",
            crypto_prelude, oss_urls:gsub("'", "'\\''"), api_endpoints:gsub("'", "'\\''"),
            panel_endpoints:gsub("'", "'\\''"), token:gsub("'", "'\\''"))
    end
    -- **先停 mihomo (恢复 dnsmasq DNS)** —— mihomo 跑着时中间件域名被 fake-ip
    -- 劫持, 本机 curl 拉不到节点 (登录时 mihomo 没起所以正常; 刷新得先停)。
    -- stop 同步等 stop_service 完成 (含 restore_dnsmasq), 返回时 DNS 已恢复。
    os.execute("/etc/init.d/sc-station stop 2>/dev/null")
    local handle = io.popen(cmd)
    local sub_token = handle:read("*a")
    handle:close()
    sub_token = (sub_token or ""):gsub("%s+$", "")
    -- 不论拉到没拉到都重新启动回去 (别让刷新动作把服务停了)。拉取失败时
    -- subscribe.yaml 仍是上次保存的那份 (sc_api_fetch_yaml 先写临时文件、校验通过才
    -- 替换), 这里 start 就是**用已保存的节点恢复运行** = 回退。
    os.execute("/etc/init.d/sc-station start 2>/dev/null &")
    -- 失败判定: 整链 { ...; } 2>&1 后, 成功只输出订阅 token; 失败输出 sc-api /
    -- sc-crypto 的错误行 (跟 login.lua 一致)。把真因 JSON 返给 UI —— 之前
    -- `2>/dev/null` 吞掉 stderr + 只回 502 空消息, 客户只看到卡"获取节点中",
    -- 根本不知道是"订阅无节点"/"拿不到 token"/"内核没带 sc-crypto"。
    if sub_token == "" or sub_token:find("sc%-api:") or sub_token:find("sc%-crypto") then
        -- fetch_to_file 重试 6 次, 同一句错误会重复 6 遍 → 只取最后一行给 UI。
        local err = sub_token:match("([^\n]+)$") or ""
        if err == "" then err = "订阅拉取无输出 (空响应)" end
        -- 已保存的节点还在 → 告诉 UI 是"回退用旧节点", 不是"没节点"。
        local sf = io.open("/etc/sc-station/subscribe.yaml", "r")
        local fallback = (sf ~= nil)
        if sf then sf:close() end
        luci.http.prepare_content("application/json")
        luci.http.write_json({ ok = false, fallback = fallback, error = err })
        return
    end
    uci:set("sc-station", "config", "subscribe_token", sub_token)
    uci:commit("sc-station")
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = true })
end

function action_start()
    -- 点"启动" = 确保 enabled=1 + enable + restart。start_service 会检查 UCI
    -- enabled=1 —— 用户在概览勾了"启用"但没点"保存并应用"时 UCI enabled 还是
    -- 0, init 脚本看 enabled=0 直接 return → 表现为"点启动没反应"。这里先写上,
    -- 让"启动"按钮永远能真启动 (不依赖用户记得保存)。
    local uci = require("luci.model.uci").cursor()
    uci:set("sc-station", "config", "enabled", "1")
    uci:commit("sc-station")
    os.execute("/etc/init.d/sc-station enable 2>/dev/null")
    os.execute("/etc/init.d/sc-station restart 2>/dev/null &")
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = true })
end

function action_stop()
    -- 点"停止" = enabled=0 + restart (**不用 stop**)。enabled=0 下 restart = stop 清规则
    -- 杀 mihomo + start (start_service 看 enabled=0 只清理就 return, 不起 mihomo)。
    -- 为什么不直接 stop: rc.common 的 stop 会 `ubus call service delete` 把服务连同
    -- procd reload 触发器一起从 procd 删掉 → 之后用户勾"启用"点"保存并应用", config
    -- 变更事件没人接 → 服务不启动, 只能手点启动 (客户实测)。restart 的 start 半程会把
    -- 服务 + 触发器重新注册回 procd (无 instance), 保存并应用照常生效。
    local uci = require("luci.model.uci").cursor()
    uci:set("sc-station", "config", "enabled", "0")
    uci:commit("sc-station")
    os.execute("/etc/init.d/sc-station restart 2>/dev/null")
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = true })
end

-- 代理 mihomo /proxies (GET) 给 overview 的节点选择器 JS —— mihomo controller
-- 只 listen 127.0.0.1, 浏览器 (用户电脑) 直连不到路由器本机, 经 LuCI 中转。
function action_proxies()
    local uci = require("luci.model.uci").cursor()
    local cport = uci:get("sc-station", "config", "controller_port") or "9090"
    local handle = io.popen("curl -s --max-time 3 'http://127.0.0.1:" .. cport .. "/proxies' 2>/dev/null")
    local body = handle:read("*a") or ""
    handle:close()
    luci.http.prepare_content("application/json")
    luci.http.write((body ~= "" and body) or "{}")
end

-- 切换节点 (POST group/node) → PUT mihomo /proxies/<group> {name:<node>} +
-- 存 UCI selected_node (冷启动 init 可据此切回)。
function action_select_node()
    local uci = require("luci.model.uci").cursor()
    local cport = uci:get("sc-station", "config", "controller_port") or "9090"
    local group = luci.http.formvalue("group") or ""
    local node = luci.http.formvalue("node") or ""
    if group == "" or node == "" then
        luci.http.status(400, "missing group/node")
        return
    end
    -- group 在 URL path → URL 编码 (节点组名含中文/空格); node 在 body JSON → 转义。
    local function urlesc(s)
        return (s:gsub("[^%w%-%._~]", function(c)
            return string.format("%%%02X", string.byte(c))
        end))
    end
    local function jesc(s)
        return (s:gsub("\\", "\\\\"):gsub('"', '\\"'))
    end
    -- 拿 mihomo 真实 HTTP 码 (成功 204, 节点不在组里/组是 url-test 不可手选 → 4xx)。
    -- 之前 os.execute 丢结果, PUT 失败也当成功存 UCI → "切了没反应"查不出。
    -- body 写临时文件 + curl -d @file —— 不把 node 名塞进 shell 单引号 (节点名可能
    -- 含单引号/特殊字符, 直接拼会让 io.popen 的 shell 卡在未闭合引号上)。
    local bodyf = "/tmp/sc_select_body.json"
    local bf = io.open(bodyf, "w")
    if bf then bf:write('{"name":"' .. jesc(node) .. '"}'); bf:close() end
    local cmd = string.format(
        "curl -s -o /dev/null -w '%%{http_code}' -X PUT --max-time 3 " ..
        "'http://127.0.0.1:%s/proxies/%s' -d @%s 2>/dev/null",
        cport, urlesc(group), bodyf)
    local handle = io.popen(cmd)
    local code = (handle:read("*a") or ""):gsub("%s+$", "")
    handle:close()
    local ok = (code == "204" or code == "200")
    if ok then
        -- 只在真切成功时存 selected_node, 冷启动 restore 才不会 PUT 一个切不动的节点。
        uci:set("sc-station", "config", "selected_node", node)
        uci:commit("sc-station")
        -- 全局模式下 (proxy_strategy=global): 内置 GLOBAL 选择器也指到这个节点组, 让
        -- 全局流量 (走 GLOBAL.now) 跟随刚切的组 → 节点。指到组而非节点, 组内再换节点
        -- 自动跟随。rule 模式不碰 GLOBAL。group 自身是 GLOBAL 时跳过 (避免自指)。
        if group ~= "GLOBAL"
           and (uci:get("sc-station", "config", "proxy_strategy") or "rule") == "global" then
            local gbodyf = "/tmp/sc_global_body.json"
            local gf = io.open(gbodyf, "w")
            if gf then gf:write('{"name":"' .. jesc(group) .. '"}'); gf:close() end
            os.execute(string.format(
                "curl -s -o /dev/null -X PUT --max-time 3 " ..
                "'http://127.0.0.1:%s/proxies/GLOBAL' -d @%s 2>/dev/null",
                cport, gbodyf))
        end
    end
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = ok, code = code })
end

-- 测整组节点延迟 → 代理 mihomo /group/<group>/delay (gstatic 204 测速), 返回
-- {"节点名": 延迟ms, ...} 给 overview 选择器显示。
function action_group_delay()
    local uci = require("luci.model.uci").cursor()
    local cport = uci:get("sc-station", "config", "controller_port") or "9090"
    local group = luci.http.formvalue("group") or ""
    if group == "" then
        luci.http.status(400, "missing group")
        return
    end
    local function urlesc(s)
        return (s:gsub("[^%w%-%._~]", function(c)
            return string.format("%%%02X", string.byte(c))
        end))
    end
    -- url 参数本身要 URL 编码 (http://→http%3A...); format 里 %% 转义。
    local cmd = string.format(
        "curl -s --max-time 15 " ..
        "'http://127.0.0.1:%s/group/%s/delay?url=http%%3A%%2F%%2Fwww.gstatic.com%%2Fgenerate_204&timeout=3000' " ..
        "2>/dev/null",
        cport, urlesc(group))
    local handle = io.popen(cmd)
    local body = handle:read("*a") or ""
    handle:close()
    luci.http.prepare_content("application/json")
    luci.http.write((body ~= "" and body) or "{}")
end

-- 切换代理模式 (规则 rule / 全局 global) —— PATCH mihomo /configs {"mode":...} 热
-- 生效 (不重启 mihomo, 跟 Clash 仪表盘切模式一样即时) + 写 UCI proxy_strategy 持久化
-- (下次冷启动 init prepare_config 读它注入 config.yaml)。全局模式额外把内置 GLOBAL
-- 选择器指到主节点组 (JS 传来的 group), 使"全局"(所有流量走 GLOBAL.now) 走用户选中
-- 的组 → 节点。GET/call (同其他 action, 参数走 URL query 避 ucode LuCI POST body 卡死)。
function action_set_mode()
    local uci = require("luci.model.uci").cursor()
    local cport = uci:get("sc-station", "config", "controller_port") or "9090"
    local mode = luci.http.formvalue("mode") or ""
    local group = luci.http.formvalue("group") or ""
    -- 只认 rule/global (UI 两个按钮); direct 也放行 (高级用户 URL 直调临时全直连)。
    if mode ~= "rule" and mode ~= "global" and mode ~= "direct" then
        luci.http.status(400, "bad mode")
        return
    end
    -- PATCH /configs {"mode":"<mode>"} — mihomo TunnelMode 接受 rule/global/direct
    -- (小写)。body 走临时文件 + curl -d @file (不往 shell 拼 JSON)。拿真实 http_code
    -- 判成败 (成功 204)。
    local bodyf = "/tmp/sc_mode_body.json"
    local bf = io.open(bodyf, "w")
    if bf then bf:write('{"mode":"' .. mode .. '"}'); bf:close() end
    local h = io.popen(string.format(
        "curl -s -o /dev/null -w '%%{http_code}' -X PATCH --max-time 3 " ..
        "'http://127.0.0.1:%s/configs' -d @%s 2>/dev/null", cport, bodyf))
    local code = (h and h:read("*a") or ""):gsub("%s+$", "")
    if h then h:close() end
    local ok = (code == "204" or code == "200")
    if ok then
        -- 全局模式: GLOBAL 选择器指到主节点组 (group 由 overview JS 传来 = 当前主组名),
        -- 使全局流量走用户选中的组 → 节点。指到组, 组内换节点自动跟随。切回 rule 不动
        -- GLOBAL (rule 模式它不参与分流)。
        if mode == "global" and group ~= "" and group ~= "GLOBAL" then
            local function jesc(s) return (s:gsub("\\", "\\\\"):gsub('"', '\\"')) end
            local gbodyf = "/tmp/sc_global_body.json"
            local gf = io.open(gbodyf, "w")
            if gf then gf:write('{"name":"' .. jesc(group) .. '"}'); gf:close() end
            os.execute(string.format(
                "curl -s -o /dev/null -X PUT --max-time 3 " ..
                "'http://127.0.0.1:%s/proxies/GLOBAL' -d @%s 2>/dev/null",
                cport, gbodyf))
        end
        -- 持久化 (冷启动 prepare_config 读它 bake 进 config.yaml mode:)。
        uci:set("sc-station", "config", "proxy_strategy", mode)
        uci:commit("sc-station")
    end
    luci.http.prepare_content("application/json")
    luci.http.write_json({ ok = ok, code = code })
end

-- 拉中间件「显示配置」(延迟打折 latency_discount + 下限 latency_floor_ms) —— overview
-- JS 用它把测速/网站检查的延迟按 max(round(real*discount), floor) 显示 (跟桌面/手机端
-- display_config.dart 一致, 打折由运营方在中间件 .env 配)。复用登录存的 resolved_panel
-- + auth_token; 加密站点带 x-salt。拿不到给默认 (1.0 / 0 = 不打折)。
function action_display()
    local uci = require("luci.model.uci").cursor()
    local token = uci:get("sc-station", "config", "auth_token") or ""
    local panel = uci:get("sc-station", "config", "resolved_panel") or ""
    local disc, floor = 1.0, 0
    if token ~= "" and panel ~= "" then
        local encrypt = uci:get("sc-station", "config", "encrypt_requests") or "0"
        local sec = uci:get("sc-station", "config", "sec_password") or ""
        local pre = ""
        if encrypt == "1" and sec ~= "" then
            pre = "sc_api_enable_crypto '" .. sec:gsub("'", "'\\''") .. "' && "
        end
        local cmd = string.format(
            "{ . /usr/lib/sc-station/sc-api.sh && %s" ..
            "sc_api_set_panel '%s' && sc_api_display_config '%s' ; } 2>/dev/null",
            pre, panel:gsub("'", "'\\''"), token:gsub("'", "'\\''"))
        local h = io.popen(cmd)
        local out = h:read("*a") or ""
        h:close()
        local d = out:match('"latency_discount"%s*:%s*([%d%.]+)')
        local f = out:match('"latency_floor_ms"%s*:%s*(%d+)')
        disc = tonumber(d) or 1.0
        floor = tonumber(f) or 0
    end
    luci.http.prepare_content("application/json")
    luci.http.write_json({ latency_discount = disc, latency_floor_ms = floor })
end

-- 网站访问检查 —— 经 mixed-port 代理测几个站点可达性 + 延迟 (raw ms, overview JS 再按
-- 打折显示)。并行 curl 各写临时文件再汇总, 避免串行干等 (4 站 × 6s)。
function action_conncheck()
    local uci = require("luci.model.uci").cursor()
    local mport = uci:get("sc-station", "config", "mixed_port") or "7890"
    local cmd = "m=" .. mport .. [[

rm -f /tmp/sc_cc_* 2>/dev/null
for kv in "github|https://github.com/" "google|http://www.gstatic.com/generate_204" "baidu|https://www.baidu.com/" "bilibili|https://www.bilibili.com/"; do
    k=${kv%%|*}; u=${kv#*|}
    ( r=$(curl -x "127.0.0.1:$m" -s -o /dev/null --max-time 6 -w '%{http_code}:%{time_total}' "$u" 2>/dev/null); echo "$k $r" >"/tmp/sc_cc_$k" ) &
done
wait
cat /tmp/sc_cc_* 2>/dev/null
rm -f /tmp/sc_cc_* 2>/dev/null
]]
    local h = io.popen(cmd)
    local out = h:read("*a") or ""
    h:close()
    local res = {}
    for name, code, secs in out:gmatch("(%S+)%s+(%d+):([%d%.]+)") do
        local c = tonumber(code) or 0
        local ms = math.floor((tonumber(secs) or 0) * 1000 + 0.5)
        res[name] = { ok = (c >= 200 and c < 400), ms = ms }
    end
    luci.http.prepare_content("application/json")
    luci.http.write_json(res)
end
