-- LuCI CBI model — phase 0 stub.
--
-- 渲染配置页 (订阅 / 节点 / 启停 / 状态). 跟 UCI `/etc/config/sc-station`
-- 双向绑定 — 用户在表单改, click "保存并应用" 写回 UCI 然后 reload.
--
-- phase 0 这个文件**只立结构**, 真功能 phase 1 填:
--   * 订阅 URL 文本框 → ossUrls[0] 验证 + 拉 OSS manifest
--   * 节点下拉 (动态从 mihomo /proxies API 拉)
--   * "启动 / 停止" 按钮 → /etc/init.d/sc-station start/stop
--   * "刷新订阅" → 重 fetch + 写 config.yaml
--   * 状态显示 (running / mihomo PID / traffic stats from /traffic)

local m, s, o

-- Map 绑到 sc-station UCI config.
m = Map("sc-station",
    "SCloud VPN — 配置",
    "通过订阅链接接入 SCloud / 馒头云 (brand 看 station). 配置完点 "
        .. "'保存并应用' → 'overview → 启动'.")

-- Section 'config' (UCI 里固定 section name).
s = m:section(NamedSection, "config", "sc-station", "基本设置")
s.anonymous = true
s.addremove = false

-- enabled 开关 — bool, UCI '0'/'1'.
o = s:option(Flag, "enabled", "启用",
    "关闭后 mihomo 进程退出, LAN 设备失去 VPN. 重启路由 / 升级固件不"
        .. "影响此开关.")
o.rmempty = false
o.default = "0"

-- 订阅 URL — 必填, 大文本框 (URL 可能很长).
o = s:option(Value, "subscription_url", "订阅链接",
    "粘贴客户提供给你的订阅链接 (OSS manifest URL). 跟桌面 / 手机端"
        .. "用的是同一个链接.")
o.rmempty = false
o.placeholder = "https://example.com/subscription.json"
-- phase 1: 加 validate, URL 格式 check + (option) curl probe HEAD.

-- 接管模式选择 — phase 0 只 sidecar; phase 2 加 tproxy.
o = s:option(ListValue, "mode", "接管模式",
    "Sidecar: LAN 设备手动设代理 路由 IP:7890 (phase 1 默认). "
        .. "TProxy: 透明接管全 LAN 流量 (phase 2 才能用).")
o:value("sidecar", "Sidecar (端口代理)")
-- o:value("tproxy", "TProxy (透明代理)") -- phase 2 启用
o.default = "sidecar"

-- 端口配置 — 高级用户可改, 普通用户默认.
o = s:option(Value, "mixed_port", "Mixed Port",
    "mihomo HTTP+SOCKS 混合代理端口 (LAN 设备手动设代理时填这).")
o.datatype = "port"
o.default = "7890"

o = s:option(Value, "controller_port", "Controller Port",
    "mihomo 控制器 API 端口 (LuCI 内部用, 普通用户不用动).")
o.datatype = "port"
o.default = "9090"

-- 当前节点 — 显示, phase 1 加交互式切换.
o = s:option(DummyValue, "_selected_node_display", "当前节点")
o.cfgvalue = function(self, section)
    local val = m.uci:get("sc-station", section, "selected_node")
    if val and val ~= "" then return val end
    return "(未选择, 启动后自动选默认)"
end

-- TODO phase 1: 节点选择下拉, AJAX 从 mihomo /proxies API 拉.
-- TODO phase 2: bypass MAC / IP 多选 (uci list).
-- TODO phase 1: "启动 / 停止" 按钮 → 调 /etc/init.d/sc-station.

return m
