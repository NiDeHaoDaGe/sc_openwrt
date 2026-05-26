# sc_openwrt

SCloud family VPN plugin for **OpenWRT routers** — mihomo-based 透明代理 +
LuCI 配置界面,sibling repo of `sc_win` (Windows) / `sc_mac` (macOS) /
`sc_linux` (Linux desktop) / `sc_android`.

跟 desktop / mobile client 一致 brand-neutral 架构: 同一 `stations/<slug>/
station.json` schema, 同一订阅 / 加密协议, 用户在路由器上一次配置, 全
LAN 内所有设备走代理。

## Status

**Phase 0** (this commit) — 仓库骨架, design doc, station.json schema,
CI Docker build stub. 不能装,**先看 docs/roadmap.md 了解 5 phase 计划**。

```
sc_openwrt/
├── stations/<slug>/                 # 跟 sc_linux/sc_mac 同款 schema
│   ├── station.json                 # brand / endpoints / sec password
│   └── icon.png                     # LuCI 菜单图标
├── package/sc-station/              # OpenWRT .ipk source tree
│   ├── Makefile                     # OpenWRT package Makefile (核心)
│   ├── files/                       # /etc/config/sc-station + init.d
│   ├── luasrc/                      # LuCI Lua: controller + CBI model
│   └── htdocs/luci-static/          # JS / CSS / 图标
├── tools/build-station.sh           # 跟 sc_linux 同款风格,出 .ipk
└── .github/workflows/build.yml      # Docker OpenWRT SDK
```

## 怎么用 (phase 1 之后)

```
# LuCI 上传 .ipk:
浏览器访问路由器 (http://192.168.1.1) → 系统 → 软件包 →
点 "本地软件包" 选 sc-station-scloud_*.ipk → 安装

# 装完 LuCI 菜单出现 "SCloud VPN" (或 "馒头云" 看 station):
菜单 → 配置 → 粘贴订阅链接 → 启动
```

**不需要 SSH**。用户从买路由器到能用,全部在 web 界面完成。

## 路线图

详见 [docs/roadmap.md](docs/roadmap.md)。简要:

* **Phase 0** ✅ 仓库骨架 + design + CI stub (this commit)
* **Phase 1** ⏳ LuCI 主功能: 订阅 / 节点 / 启停 mihomo + procd init
* **Phase 2** ⏳ 透明代理 (TPROXY / fw_mark) + GFW 分流 + LAN 白名单
* **Phase 3** ⏳ 多 arch CI matrix (x86_64 / aarch64 / arm-cortex-a9 /
   mipsel) + .ipk Release
* **Phase 4** ⏳ 实测 + bug fix + 用户文档

## 梨鲜路由器 (Asuswrt-Merlin)

**不在本 repo**。Asus 闭源固件,SDK / 钩子 / hard-code lib 路径完全不同
(Entware `/opt/` 而不是 OpenWRT `/usr/`,nat-start 等 user scripts 钩子)。
**先做 OpenWRT phase 1-4 拿真实用户反馈,再起 sc_merlin repo**(2026 Q3
之后)。

## License

Same as sibling clients — proprietary (this is the GUI / config layer;
mihomo 核心 GPL-3.0 我们只调用不修改,沿用 mihomo 的协议)。
