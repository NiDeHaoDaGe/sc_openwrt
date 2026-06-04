-- 概览页 (已登录视图) — phase 1.
--
-- 显示:
--   * 当前登录的邮箱 + (退出) link
--   * 服务状态 (running / stopped) + 启动/停止按钮
--   * 当前订阅 (URL + "刷新" 按钮重拉)
--   * 接管模式 / 端口配置 (高级)
--   * (phase 2) 节点列表 + 切换
--   * (phase 2) LAN bypass 列表
--
-- AJAX 刷状态走 controller action_status (JSON endpoint).

local uci = require("luci.model.uci").cursor()
local m, s, o

-- 标题用 station 的 brand (build-station.sh 写进 UCI) —— **不要硬编码**
-- "SCloud VPN", 否则 CucuCloud 等站点显示错牌子。
local brand = uci:get("sc-station", "config", "brand") or "SCloud VPN"

m = Map("sc-station", brand .. " — 概览",
    "管理 mihomo 代理服务、节点、运行状态.")

s = m:section(NamedSection, "config", "sc-station", "")
s.anonymous = true
s.addremove = false

-- 当前用户 — 显示 UCI 里存的 email + 退出 link.
local user_email = uci:get("sc-station", "config", "user_email") or ""
o = s:option(DummyValue, "_user", "登录账号")
o.cfgvalue = function(self, section)
    if user_email == "" then return "(未登录)" end
    local logout_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "logout")
    -- HTML 显示 — DummyValue.rawhtml=true 才让 LuCI 不 escape.
    return user_email .. ' [<a href="' .. logout_url ..
        '" style="color:#c00">退出登录</a>]'
end
o.rawhtml = true

-- 启用开关 — 跟 sc-station.init 联动.
o = s:option(Flag, "enabled", "启用",
    "关闭后 mihomo 退出 (无需卸载). 重新启用记得点 '保存并应用'.")
o.rmempty = false
o.default = "0"

-- 接管模式 — TUN 透明 (默认, 全 LAN 零配置自动走代理) / Sidecar (端口代理)。
o = s:option(ListValue, "mode", "接管模式",
    "TUN: 路由器透明接管全 LAN 流量, 设备无需任何设置 (推荐). " ..
    "Sidecar: LAN 设备手动把代理设成 路由器IP:7890.")
o:value("tun", "TUN (透明代理 · 推荐)")
o:value("sidecar", "Sidecar (端口代理)")
o.default = "tun"

-- 节点订阅 — **不显示 URL** (含 token, 用户要"连接即用"不暴露完整链接,
-- 防截图外泄)。只显示 已获取/未获取 + "刷新节点" 按钮 (实际刷新走 controller
-- getSubscribe 重拉)。
o = s:option(DummyValue, "_subscription", "节点订阅")
o.cfgvalue = function(self, section)
    -- 判断本地 subscribe.yaml 拉好没 (节点缓存), **不看废弃的 subscription_url**
    -- (改订阅逻辑后只存 subscribe_token + 本地 YAML 文件, 不再存 url)。
    local f = io.open("/etc/sc-station/subscribe.yaml", "r")
    local has_nodes = (f ~= nil)
    if f then f:close() end
    local refresh_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "refresh_subscribe")
    local status_txt = has_nodes and "✅ 已获取" or "⚠️ 未获取 (点刷新节点)"
    -- CSRF token 用前端 **L.env.token** (新旧 LuCI 都有的全局 JS 变量)。
    -- **不要** luci.dispatcher.context.urltoken.stok (新版 ucode LuCI 下是 nil,
    -- 索引即崩页)。POST 带 token form 字段。
    return status_txt ..
        ' <button onclick="fetch(\'' .. refresh_url ..
        '\',{method:\'POST\',headers:{\'Content-Type\':\'application/x-www-form-urlencoded\'},' ..
        'body:\'token=\'+encodeURIComponent(L.env.token)}).then(()=>location.reload())">刷新节点</button>'
end
o.rawhtml = true

-- 端口 (高级)
o = s:option(Value, "mixed_port", "Mixed Port",
    "LAN 设备手动设代理时填这个端口. 默认 7890.")
o.datatype = "port"
o.default = "7890"

o = s:option(Value, "controller_port", "Controller Port",
    "mihomo 控制 API 端口 (LuCI 内部用).")
o.datatype = "port"
o.default = "9090"

-- 当前节点 — phase 1 显示, phase 2 加切换.
o = s:option(DummyValue, "_selected_node_display", "当前节点")
o.cfgvalue = function(self, section)
    local val = uci:get("sc-station", "config", "selected_node") or ""
    if val == "" then return "(未选择, 启动后用 mihomo 默认 group)" end
    return val
end

-- 服务状态 + 操作按钮 — AJAX 拉 status.
o = s:option(DummyValue, "_service_status", "服务状态")
o.cfgvalue = function(self, section)
    local status_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "status")
    local start_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "start")
    local stop_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "stop")

    -- 内联 JS 拉 status + 渲染. status 是 GET (call) 不需要 token; start/stop
    -- 是 POST (post()) 需要 CSRF token —— 用前端 **L.env.token** (新旧 LuCI
    -- 都有), **不要** luci.dispatcher.context.urltoken.stok (新版 ucode LuCI 下
    -- 是 nil, 索引即崩页)。POST 带 token form 字段, 不用 X-CSRF-Token header。
    return string.format([[
<span id="sc_status">加载中…</span>
<button onclick="scAction('%s')">启动</button>
<button onclick="scAction('%s')">停止</button>
<script>
function scStatus() {
    fetch('%s').then(r=>r.json()).then(j=>{
        document.getElementById('sc_status').textContent =
            j.running ? '✅ 运行中' : '⏸ 已停止';
    }).catch(()=>{document.getElementById('sc_status').textContent='⚠️ 未知';});
}
function scAction(url) {
    fetch(url, {method:'POST',
        headers:{'Content-Type':'application/x-www-form-urlencoded'},
        body:'token='+encodeURIComponent(L.env.token)})
        .then(()=>setTimeout(scStatus, 1500));
}
scStatus(); setInterval(scStatus, 5000);
</script>
]], start_url, stop_url, status_url)
end
o.rawhtml = true

return m
