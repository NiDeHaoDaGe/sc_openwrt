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
-- 版本号 (build-station.sh 烧进 station.env → postinst 写进 UCI), 显示在标题, 方便
-- 客户报问题时知道装的是哪一版。
local version = uci:get("sc-station", "config", "version") or ""

m = Map("sc-station", brand .. " — 概览" .. (version ~= "" and ("  v" .. version) or ""),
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

-- 启用开关 — 跟 sc-station.init 联动. **勾选即时生效**: 下面「服务状态」脚本给这个
-- checkbox 挂了 change 事件, 勾上直接调 start action、取消调 stop action (action 自己
-- 写 UCI enabled), 不再依赖"保存并应用"→ procd reload 触发器 (触发器只在服务向 procd
-- 注册过才有, 新装没 start 过 / 点过停止后都没有 → 以前勾了保存也不启动, 得手点启动)。
o = s:option(Flag, "enabled", "启用",
    "勾选即启动服务、取消即停止 (立即生效, 无需再点 '保存并应用').")
o.rmempty = false
o.default = "0"

-- 接管模式 — 跟 OpenClash 一样可选。auto 按内核能力自动挑; 老固件 (无 nft) 走兼容模式最稳。
o = s:option(ListValue, "proxy_mode", "接管模式",
    "auto=自动 (有 nft 用 TPROXY, 否则兼容模式). 兼容模式=iptables REDIRECT, 只代理 TCP " ..
    "但最稳 (不动默认路由, 失败不整机断网). TPROXY 需内核 nft_tproxy (TCP+UDP). " ..
    "TUN 风险高 (auto-route 改默认路由, 节点不通会整机断网). 改完点保存并应用、断开重连.")
o:value("auto", "自动 (推荐)")
o:value("redirect", "兼容模式 (REDIRECT, iptables, 只 TCP, 最稳)")
o:value("tproxy", "TPROXY (需内核 nft_tproxy)")
o:value("tun", "TUN (auto-route, 风险高)")
o.default = "auto"
o.rmempty = false

-- 路由器本机也走代理 (默认只代理 LAN 设备)。
o = s:option(Flag, "route_self", "本机也走代理",
    "默认只代理 LAN 设备; 开启后路由器自己 (opkg / 时间同步等) 也走代理. 改完点保存并应用.")
o.rmempty = false
o.default = "0"

-- P2P 直连 — BT / 迅雷的 peer 都是随机端口直连 IP, 走代理会被限 BT 的节点拒。UPnP 端口
-- 的 UDP 已经自动直连 (同 OpenClash), 这个开关是更激进的兜底, 默认关。
o = s:option(Flag, "p2p_direct", "P2P 直连 (BT / 迅雷)",
    "开启后去真实 IP 且非常用端口 (非 80/443 等) 的流量不走代理, 迅雷 / BT 下载走直连. " ..
    "UPnP 端口已自动直连, 迅雷没开 UPnP 或仍下不动时再开; 少数用非常用端口的国外应用也会变直连. " ..
    "TUN 模式无效. 改完点保存并应用.")
o.rmempty = false
o.default = "0"

-- LAN bypass 白名单 (IP / MAC) — 指定设备直连不走代理。
o = s:option(DynamicList, "bypass_ips", "直连设备 IP",
    "填了的 LAN 设备 IP 不走代理、直连 (NAS / IoT / 电视盒子). 改完点保存并应用.")
o.datatype = "ipaddr"

o = s:option(DynamicList, "bypass_macs", "直连设备 MAC",
    "填了的 LAN 设备 MAC 不走代理、直连. 改完点保存并应用.")
o.datatype = "macaddr"

-- (接管模式见上面「接管模式」下拉 — auto/兼容(REDIRECT)/TPROXY/TUN 三选一,
--  auto 默认按内核能力自动挑, 跟 OpenClash 一样可手选。)

-- 节点订阅 — **不显示 URL** (含 token, 用户要"连接即用"不暴露完整链接,
-- 防截图外泄)。只显示 已获取/未获取 + "刷新节点" 按钮 (实际刷新走 controller
-- getSubscribe 重拉)。
o = s:option(DummyValue, "_subscription", "节点订阅")
o.cfgvalue = function(self, section)
    -- 判断本地 subscribe.yaml 拉好没 (节点缓存)。**登录不再同步拉节点** (会卡死),
    -- 改成进概览后: 若还没节点 → 自动 AJAX 调 refresh_subscribe 拉一次, 期间显示
    -- "正在获取节点…", 拉完翻"已获取"; 已有节点则直接显示"已获取"。"刷新节点"按钮
    -- 手动重拉。不再 location.reload (配合下面延迟 localStorage 持久化)。
    local f = io.open("/etc/sc-station/subscribe.yaml", "r")
    local has_nodes = (f ~= nil)
    if f then f:close() end
    -- 登录 / 覆盖安装后打的强制刷新标记 (login.lua / postinst) —— 有它就算本地已有节点
    -- 也自动拉一次最新的 (refresh action 开头清标记, 只刷一次)。
    local force = (uci:get("sc-station", "config", "pending_refresh") == "1")
    local auto_refresh = (not has_nodes) or force
    local refresh_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "refresh_subscribe")
    local status_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "status")
    -- CSRF token 用前端 L.env.token (新旧 LuCI 都有), 不用 context.urltoken.stok。
    return string.format([[
<span id="sc_sub">%s</span>
<button type="button" onclick="scRefreshSub()">刷新节点</button>
<script>
// SC_SUB_FETCHING: 刷新进行中; SC_SUB_STICKY: 正显示"回退用已保存节点"提示。
// 两者期间 5s 轮询都不覆盖文字 —— 现在拉取期间旧 subscribe.yaml 一直在 (fetch 先写
// 临时文件), has_nodes 恒 true, 不拦的话"正在获取…"/回退提示几秒就被刷成"已获取"。
var SC_SUB_FETCHING = false, SC_SUB_STICKY = false;
function scSubText(t) { document.getElementById('sc_sub').textContent = t; }
function scSubStatus() {
    if (SC_SUB_FETCHING || SC_SUB_STICKY) return;
    fetch('%s').then(r=>r.json()).then(function(j){
        if (SC_SUB_FETCHING || SC_SUB_STICKY) return;
        scSubText(j.has_nodes ? '✅ 已获取' : '⚠️ 未获取 (点刷新节点)');
    }).catch(function(){});
}
function scRefreshSub() {
    SC_SUB_FETCHING = true; SC_SUB_STICKY = false;
    scSubText('⏳ 正在获取最新节点…');
    // GET 不用 POST —— 这个 ucode LuCI 下 post() 读 body (含 CSRF token 校验) 会卡死,
    // 首屏"正在获取节点…"一直转就是它; GET 无 body, action 读 UCI 不读参数。
    fetch('%s')
        .then(function(r){ return r.json().catch(function(){ return {}; }); })
        .then(function(j){
            SC_SUB_FETCHING = false;
            if (j && j.ok) {
                scSubText('✅ 已获取最新节点');
            } else if (j && j.fallback) {
                // 拉新节点失败, 但已保存的节点还在 → 服务已用旧节点恢复, 提示保留不被轮询覆盖
                SC_SUB_STICKY = true;
                scSubText('⚠️ 获取最新节点失败, 已回退使用已保存的节点 (' + (j.error || '未知原因') + ')');
            } else {
                scSubText('⚠️ ' + ((j && j.error) ? j.error : '获取失败 (点刷新节点重试)'));
                return;
            }
            // 成功 / 回退 都会重启内核 → 带重试轮询节点列表, 起来自动显示
            if (typeof scLoadNodes === 'function') scLoadNodes(15);
        })
        .catch(function(){ SC_SUB_FETCHING = false; scSubText('⚠️ 获取失败 (点刷新节点重试)'); });
}
// 首次进概览: 还没节点, 或刚登录 / 覆盖安装 (强制刷新标记) → 自动拉一次最新节点。
if (%s) { scRefreshSub(); } else { scSubStatus(); }
setInterval(scSubStatus, 5000);
</script>
]], auto_refresh and "⏳ 正在获取最新节点…" or "✅ 已获取",
   status_url, refresh_url, auto_refresh and "true" or "false")
end
o.rawhtml = true

-- (端口已固定内部用 — mixed-port 7890 / tproxy-port 7893 / controller 9090,
--  用户不需要改, 不再显示。)

-- 节点选择 — JS 从 mihomo /proxies (经 controller action 代理, 因为 9090 只
-- listen 127.0.0.1, 浏览器在用户电脑上直连不到路由器本机) 拉节点列表, 下拉
-- 选 + "切换"按钮 (PUT /proxies/<group> 切 selector)。
o = s:option(DummyValue, "_node_picker", "选择节点")
o.cfgvalue = function(self, section)
    local proxies_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "proxies")
    local select_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "select_node")
    local delay_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "group_delay")
    local display_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "display")
    return string.format([[
<select id="sc_node" style="min-width:300px"><option>加载中…</option></select>
<button type="button" onclick="scSelectNode()">切换</button>
<button type="button" onclick="scTestDelay()">测延迟</button>
<span id="sc_node_msg" style="margin-left:8px;color:#888"></span>
<script>
var SC_GROUP = '', SC_NODES = [], SC_DELAY = {};
// 延迟打折 (中间件 LATENCY_DISCOUNT/FLOOR) —— 显示 max(round(real*discount), floor),
// 跟桌面/手机端 display_config.dart 一致。进页面拉一次, 测速/网站检查延迟都按它显示。
var SC_DISC = 1.0, SC_FLOOR = 0;
function scApplyDisc(ms) {
    if (ms <= 0) return 0;
    var s = Math.round(ms * SC_DISC);
    return s < SC_FLOOR ? SC_FLOOR : s;
}
fetch('%s').then(function(r){ return r.json(); }).then(function(d){
    if (d) { SC_DISC = (+d.latency_discount) || 1.0; SC_FLOOR = (+d.latency_floor_ms) || 0; }
}).catch(function(){});
function scRenderOpts(now) {
    var sel = document.getElementById('sc_node');
    sel.innerHTML = '';
    SC_NODES.forEach(function(n){
        var op = document.createElement('option');
        op.value = n;
        var d = SC_DELAY[n];
        if (d !== undefined && d > 0) d = scApplyDisc(d);  // 延迟打折显示
        op.textContent = n + (d !== undefined ? (d > 0 ? '  ('+d+'ms)' : '  (超时)') : '');
        if (n === now) op.selected = true;
        sel.appendChild(op);
    });
}
function scLoadNodes(retriesLeft) {
    // retriesLeft: 刷新节点后 mihomo 后台重启 (start&) 要几秒~十几秒才 ready,
    // /proxies 这期间是空的。带重试次数轮询, 别一拉到空就放弃显示"无可选节点"。
    if (retriesLeft === undefined) retriesLeft = 0;
    fetch('%s').then(r=>r.json()).then(function(j){
        var proxies = (j && j.proxies) || {};
        // 选主节点组: 取**成员最多的非 GLOBAL Selector** = 真正含全部节点的组
        // (CucuCloud 实测组名就叫 "CucuCloud", 47 个成员)。排除 mihomo 内置 GLOBAL
        // 是防御性的 —— 万一某品牌主组名按字母序排在 GLOBAL 之后, "取第一个 Selector"
        // 会误命中 GLOBAL(49 个 DIRECT/REJECT/子组), 切它 PUT /proxies/GLOBAL 不改真
        // 分流组。没有别的 Selector 才回退 GLOBAL。
        var group = null, gname = '', glob = null, gglob = '';
        for (var k in proxies) {
            var p = proxies[k];
            if (!p || p.type !== 'Selector') continue;
            if (k === 'GLOBAL') { glob = p; gglob = k; continue; }
            if (!group || (p.all||[]).length > (group.all||[]).length) { group = p; gname = k; }
        }
        if (!group && glob) { group = glob; gname = gglob; }
        if (!group) {
            // mihomo 还在重启 → /proxies 暂空。还有重试就 2s 后再拉, 不过早报"无可选"。
            if (retriesLeft > 0) {
                document.getElementById('sc_node').innerHTML = '<option>⏳ 正在加载节点 (等内核启动)…</option>';
                setTimeout(function(){ scLoadNodes(retriesLeft - 1); }, 2000);
                return;
            }
            document.getElementById('sc_node').innerHTML = '<option>无可选节点 (先启动服务)</option>'; return;
        }
        SC_GROUP = gname;
        // 恢复上次测的延迟 (localStorage 按组存), 刷新页面后仍显示, 不用重测。
        try { SC_DELAY = JSON.parse(localStorage.getItem('sc_delay_'+SC_GROUP) || '{}') || {}; } catch(e) { SC_DELAY = {}; }
        // 过滤 Xboard 注入的"订阅信息/广告"假 entry (剩余流量/套餐到期/距离下次重置/
        // 官网频道等) —— 它们是占位节点不是真出口, 选了连不通 (实测 all[3..5] 就是
        // "剩余流量：X GB"/"套餐到期：..."). 全被过滤掉则退回不过滤 (防误伤别的品牌)。
        var all = group.all || [];
        var INFO_RE = /(剩余流量|套餐|到期|重置|距离下次|过期|有效期|续费|购买|官网|官方|访问网址|备用频道|发布页|频道|群组|telegram|t\.me|expire|traffic)/i;
        var filtered = all.filter(function(n){ return !INFO_RE.test(n); });
        SC_NODES = filtered.length ? filtered : all;
        scRenderOpts(group.now);
    }).catch(function(){
        // 内核没起 / 中转失败 → 还有重试就再等等 (刷新后重启窗口), 否则提示启动。
        if (retriesLeft > 0) {
            document.getElementById('sc_node').innerHTML = '<option>⏳ 正在加载节点 (等内核启动)…</option>';
            setTimeout(function(){ scLoadNodes(retriesLeft - 1); }, 2000);
            return;
        }
        document.getElementById('sc_node').innerHTML = '<option>需先启动服务</option>';
    });
}
function scSelectNode() {
    var node = document.getElementById('sc_node').value;
    if (!SC_GROUP || !node) return;
    var msg = document.getElementById('sc_node_msg');
    msg.textContent = '切换中…';
    // **GET 不用 POST** —— 这个 ucode LuCI 下 post() 读 body 会卡死 (见 controller
    // 注释)。参数走 URL query, 后端 formvalue 读 query 不碰 body, 不需 CSRF token。
    fetch('%s' + '?group=' + encodeURIComponent(SC_GROUP) + '&node=' + encodeURIComponent(node))
        .then(r=>r.json()).then(function(j){
            if (j.ok) { msg.textContent = '✅ 已切到 '+node; scLoadNodes(); }  // 重新拉确认 now 真变了 (不再静默回弹)
            else { msg.textContent = '切换失败 ('+(j.code||'?')+')'; }
        })
        .catch(function(){ msg.textContent = '切换失败'; });
}
function scTestDelay() {
    if (!SC_GROUP) return;
    var msg = document.getElementById('sc_node_msg');
    msg.textContent = '测速中… (约 15 秒)';
    // GET 不用 POST (同切换, 避 ucode LuCI 的 POST body 卡死)。
    fetch('%s' + '?group=' + encodeURIComponent(SC_GROUP))
        .then(r=>r.json()).then(function(j){
            SC_DELAY = j || {};
            // 持久化本次延迟 (按组), 刷新页面后 scLoadNodes 会读回来继续显示。
            try { localStorage.setItem('sc_delay_'+SC_GROUP, JSON.stringify(SC_DELAY)); } catch(e) {}
            scRenderOpts(document.getElementById('sc_node').value);
            msg.textContent = '✅ 测速完成';
        }).catch(function(){ msg.textContent = '测速失败'; });
}
// 进页面就带重试轮询 (不是一拉到空就放弃) —— 登录 / "保存并应用" / 启动后页面
// 重载时 mihomo 才刚被 (重)启动, /proxies 要几秒~十几秒才 ready。retriesLeft=0
// 的旧写法一拉到空就显示"无可选节点", 用户得反复刷新页面碰运气才看到节点
// (实测反馈)。给 15 次 × 2s = 30s 轮询窗口, ready 立即显示, 不用手动刷。
scLoadNodes(15);
</script>
]], display_url, proxies_url, select_url, delay_url)
end
o.rawhtml = true

-- 代理模式 (规则 / 全局) — mihomo mode。两个按钮即时切换 (PATCH /configs 热生效,
-- 不重启 mihomo), 当前模式按钮高亮。规则模式: 国内直连、仅国外网站走代理 (默认,
-- 更快更省流量); 全局模式: 所有流量 (含国内) 都走代理 (配合把 GLOBAL 指到主节点组,
-- 走用户选中的节点)。strategy 从 action_status 实时读 mihomo mode。
o = s:option(DummyValue, "_proxy_strategy", "代理模式")
o.cfgvalue = function(self, section)
    local status_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "status")
    local setmode_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "set_mode")
    return string.format([[
<button type="button" id="sc_mode_rule" onclick="scSetMode('rule')">规则模式</button>
<button type="button" id="sc_mode_global" onclick="scSetMode('global')">全局模式</button>
<span id="sc_mode_msg" style="margin-left:8px;color:#888"></span>
<div style="margin-top:4px;color:#888;font-size:12px">
规则模式: 国内直连、仅国外网站走代理 (默认, 更快更省). 全局模式: 所有流量 (含国内) 都走代理.
</div>
<script>
var SC_SETMODE_URL = '%s';
function scRenderMode(m) {
    var r = document.getElementById('sc_mode_rule');
    var g = document.getElementById('sc_mode_global');
    if (!r || !g) return;
    // 高亮当前模式按钮 (蓝底白字加粗), 另一个恢复常态。
    function on(b){ b.style.background='#5bc0de'; b.style.color='#fff'; b.style.fontWeight='bold'; }
    function off(b){ b.style.background=''; b.style.color=''; b.style.fontWeight=''; }
    if (m === 'global') { on(g); off(r); } else { on(r); off(g); }
}
function scModeStatus() {
    fetch('%s').then(r=>r.json()).then(function(j){
        if (j && j.strategy) scRenderMode(j.strategy);
    }).catch(function(){});
}
function scSetMode(m) {
    var msg = document.getElementById('sc_mode_msg');
    msg.textContent = (m === 'global' ? '切换到全局模式…' : '切换到规则模式…');
    var url = SC_SETMODE_URL + '?mode=' + encodeURIComponent(m);
    // SC_GROUP 来自上面「选择节点」脚本 (同页面全局)。全局模式把 GLOBAL 指到主节点组
    // 让全局流量走用户选中的节点; 没加载到组名也不影响切模式 (服务端 select_node /
    // 冷启动 restore 还会再对齐一次)。GET 走 query (避 ucode LuCI POST body 卡死)。
    if (typeof SC_GROUP !== 'undefined' && SC_GROUP) url += '&group=' + encodeURIComponent(SC_GROUP);
    fetch(url).then(function(r){ return r.json().catch(function(){ return {}; }); }).then(function(j){
        if (j && j.ok) { scRenderMode(m); msg.textContent = (m === 'global' ? '✅ 已切到全局模式' : '✅ 已切到规则模式'); }
        else { msg.textContent = '切换失败 ('+((j&&j.code)||'?')+') — 先启动服务'; }
    }).catch(function(){ msg.textContent = '切换失败 — 先启动服务'; });
}
scModeStatus(); setInterval(scModeStatus, 5000);
</script>
]], setmode_url, status_url)
end
o.rawhtml = true

-- 服务状态 + 操作按钮 — AJAX 拉 status.
o = s:option(DummyValue, "_service_status", "服务状态")
o.cfgvalue = function(self, section)
    local status_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "status")
    local start_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "start")
    local stop_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "stop")

    -- 内联 JS 拉 status + 渲染. status / start / stop **全是 GET (call)** —— 这个
    -- ucode LuCI 下 post() 读 body 会卡死 (见 controller 注释), 全改 GET 不带 body,
    -- 也就不需要 CSRF token 了 (action 读 UCI 不读参数)。
    return string.format([[
<span id="sc_status">加载中…</span>
<button type="button" onclick="scAction(SC_START_URL)">启动</button>
<button type="button" onclick="scAction(SC_STOP_URL)">停止</button>
<script>
var SC_START_URL = '%s', SC_STOP_URL = '%s';
function scStatus() {
    fetch('%s').then(r=>r.json()).then(j=>{
        document.getElementById('sc_status').textContent =
            j.running ? '✅ 运行中' : '⏸ 已停止';
    }).catch(()=>{document.getElementById('sc_status').textContent='⚠️ 未知';});
}
// 上面「启用」Flag 的 checkbox (CBI id = cbid.<config>.<section>.<option>)。
function scEnabledBox() { return document.getElementById('cbid.sc-station.config.enabled'); }
function scAction(url) {
    var starting = (url === SC_START_URL);
    document.getElementById('sc_status').textContent = starting ? '⏳ 启动中…' : '⏳ 停止中…';
    // 启动/停止按钮跟「启用」勾选保持一致 (start/stop action 已写 UCI enabled=1/0),
    // 否则表单里勾选状态是旧的, 之后点"保存并应用"会把服务又切回去。
    var cb = scEnabledBox(); if (cb) cb.checked = starting;
    // GET (同上, 避 ucode LuCI POST body 卡死); start/stop action 读 UCI 不读参数。
    fetch(url).then(function(){
        setTimeout(scStatus, 1500);
        if (typeof scModeStatus === 'function') setTimeout(scModeStatus, 1500);
        // 启动后内核要几秒~十几秒才 ready: 带重试轮询节点列表 (20×2s), 起来自动显示,
        // 不用再手动刷新页面 / 再点一次启动。scLoadNodes 来自上面「选择节点」脚本。
        if (starting && typeof scLoadNodes === 'function') scLoadNodes(20);
    }).catch(function(){ scStatus(); });
}
// 「启用」勾选即时生效: 勾上 = 启动服务, 取消 = 停止服务 (不再要求点"保存并应用")。
(function(){
    var cb = scEnabledBox();
    if (cb) cb.addEventListener('change', function(){ scAction(cb.checked ? SC_START_URL : SC_STOP_URL); });
})();
scStatus(); setInterval(scStatus, 5000);
</script>
]], start_url, stop_url, status_url)
end
o.rawhtml = true

-- 网站访问检查 (页面下方) —— 点按钮经代理测 GitHub/Google/百度/哔哩哔哩 可达性 +
-- 延迟 (延迟按中间件打折显示; scApplyDisc 来自上面节点选择那段脚本, 同页面全局)。
-- OpenClash 风格连通性自检。
o = s:option(DummyValue, "_netcheck", "网站访问检查")
o.cfgvalue = function(self, section)
    local cc_url = luci.dispatcher.build_url(
        "admin", "services", "sc-station", "conncheck")
    return string.format([[
<button type="button" onclick="scNetCheck()">开始检查</button>
<span id="sc_nc_msg" style="margin-left:8px;color:#888"></span>
<div id="sc_nc" style="margin-top:8px;font-family:monospace;font-size:13px;line-height:1.8"></div>
<script>
function scNetCheck() {
    var msg = document.getElementById('sc_nc_msg');
    var box = document.getElementById('sc_nc');
    msg.textContent = '检查中… (约 6 秒)';
    box.innerHTML = '';
    fetch('%s').then(function(r){ return r.json(); }).then(function(j){
        msg.textContent = '';
        var order = ['google','github','baidu','bilibili'];
        var label = {google:'Google', github:'GitHub', baidu:'百度', bilibili:'哔哩哔哩'};
        var html = '';
        order.forEach(function(k){
            var v = j[k]; if (!v) return;
            var ms = (typeof scApplyDisc === 'function') ? scApplyDisc(v.ms) : v.ms;
            html += (v.ok ? ('✅ ' + (label[k]||k) + '  ' + ms + ' ms')
                          : ('❌ ' + (label[k]||k) + '  连接失败')) + '<br>';
        });
        box.innerHTML = html || '(无结果)';
    }).catch(function(){ msg.textContent = '检查失败 (先启动服务)'; });
}
</script>
]], cc_url)
end
o.rawhtml = true

return m
