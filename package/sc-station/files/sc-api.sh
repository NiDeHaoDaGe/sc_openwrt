#!/bin/sh
#
# sc-station API client (shell version) — 跟桌面/手机 client 调同一组
# Xboard panel API endpoint, 但**直连 panel 不走 AES-128-GCM 中间件加密**.
#
# 路由器上 Lua 实现 AES-GCM + sha1 path obfuscator 太重 (busybox openssl
# 也不一定带 GCM mode), 直接走 panelEndpoints[0] 明文 HTTPS API. 加密
# 在中间件那一跳, 我们绕过的代价: 节点 IP / 密钥走明文 HTTPS 一层加密
# 而不是 HTTPS + AES-128-GCM 双层. 跟 sc_linux 桌面 "面板直连" fallback
# 模式同款.
#
# 用法 (LuCI Lua io.popen 调, 或者 SSH 手工):
#   . /usr/lib/sc-station/sc-api.sh
#   sc_api_set_panel "https://1.fzdwd.top"
#   token=$(sc_api_login "user@example.com" "password")
#   sub_url=$(sc_api_get_subscribe "$token")
#
# 不依赖任何 OpenWRT-specific 工具 — `curl` 跟 `jq` (`opkg install
# jq` ~100KB). Makefile DEPENDS 已经把这俩列上.

# 全局变量 — sc_api_set_panel 设置后续 API 调用的 base URL.
SC_API_PANEL=""
SC_API_TIMEOUT="${SC_API_TIMEOUT:-15}"
SC_API_UA="${SC_API_UA:-Mozilla/5.0 (compatible; sc-station/1.0; OpenWRT)}"

# 设置 panel base URL. 调任何其他 sc_api_* 之前必须 call 一次.
# 通常从 stations/<slug>/station.json 的 panelEndpoints[0] 读出来,
# 烧进 UCI sc-station.config.panel_url (build-station.sh 时写入).
sc_api_set_panel() {
    SC_API_PANEL="$1"
}

# OSS 端点发现 —— 跟 Flutter OssManifestResolver 对齐。从 OSS manifest URL
# 列表 (station.json 的 ossUrls) 拉端点清单, 优先用 OSS-discovered 的;
# OSS 全挂才 fallback 到烧死的 apiEndpoints。这样运营方换中间件地址只需更新
# OSS 上的 hi.json, 不用重发 .ipk —— 之前 sc-api.sh 直接用烧死的 apiEndpoints,
# 地址一失效 (如 dbzk.api.97nr.com 解析不了) 就登录不了, 跟 Flutter 客户端
# 不一致 (它们 OSS-discovered 优先)。
#   $1 = oss_urls (逗号分隔, 可空)
#   $2 = fallback (apiEndpoints[0], OSS 全失败时用)
# stdout: 选定的 API base URL。
sc_api_resolve_panel() {
    local oss_urls="$1"
    local fallback="$2"
    local oldifs="$IFS"
    # 1. 拉 OSS manifest, 取**全部**端点 (第一个能解析的 manifest 赢)。
    local eps=""
    IFS=','
    # shellcheck disable=SC2086
    set -- $oss_urls
    IFS="$oldifs"
    local oss manifest
    for oss in "$@"; do
        [ -n "$oss" ] || continue
        manifest=$(curl -fsSL --max-time 8 -A "$SC_API_UA" "$oss" 2>/dev/null) || continue
        # hi.json: ["https://.."] 或 {"endpoints":["https://.."]}, 取全部端点
        eps=$(printf '%s' "$manifest" | jq -r \
            'if type=="array" then .[] elif type=="object" then (.endpoints[]?) else empty end' \
            2>/dev/null)
        [ -n "$eps" ] && break
    done
    # 2-3. 候选 = OSS-discovered 端点 (按 OSS 里的顺序) + fallback (apiEndpoints);
    #      **逐个 probe 连通性, 选第一个能连上的** (DNS+TCP+TLS 通即可)。这才是
    #      关键: OSS 列表里**第一个可能已失效** (如 dbzk.api.97nr.com 解析不了),
    #      要 probe 出当前活的那个用 —— 跟 Flutter XboardClient._pickEndpoint
    #      "哪个通用哪个" 一致, 而不是死认列表第一个。
    local ep
    for ep in $eps "$fallback"; do
        [ -n "$ep" ] || continue
        ep="${ep%/}"  # 去尾部斜杠
        # probe **明文 API 是否真能用** (不是光看连得上): GET guest/comm/config
        # 返 2xx 才算活 (-f 让 HTTP 错误码也当失败)。三种会被跳过:
        #   ① DNS 解析失败 (如 dbzk.api.97nr.com)
        #   ② 中间件**要求加密 x-salt**, 对明文路径返 nginx 404 (cu.k 这种)
        #   ③ panel 直连被 nginx 挡 /api/v1 → 404
        # 只有**明文转发** (返 200) 的端点被选 —— sc-api.sh 走明文 API, 只能用
        # 这种。连通 probe 不够 (cu.k 连得上但明文 login 404), 必须 probe 真 API。
        if curl -fsS --max-time 5 -A "$SC_API_UA" -o /dev/null \
               "$ep/api/v1/guest/comm/config" 2>/dev/null; then
            printf '%s' "$ep"
            return 0
        fi
    done
    # 4. 一个都没 probe 通, 仍回 fallback (让后续 login 报具体网络错误)。
    printf '%s' "$fallback"
}

# 内部 helper: 跑 curl, 返回 body 跟 status code. body 走 stdout,
# status code 通过 last line marker 区分. caller 用 sed/grep 解.
_sc_api_curl() {
    local method="$1"
    local path="$2"
    local data="$3"
    local token="$4"

    [ -n "$SC_API_PANEL" ] || {
        echo "sc-api: panel URL not set (call sc_api_set_panel first)" >&2
        return 2
    }

    local url="${SC_API_PANEL}${path}"
    local args="-fsS --max-time $SC_API_TIMEOUT -A '$SC_API_UA'"

    [ -n "$token" ] && args="$args -H 'Authorization: $token'"
    [ "$method" = "POST" ] && [ -n "$data" ] && \
        args="$args -X POST -H 'Content-Type: application/json' -d '$data'"
    [ "$method" = "GET" ] && args="$args -X GET"

    # eval 因为 args 含 quoted shell strings. 简单 string interp 不
    # 安全但 caller 传的都是我们 controlled value (UCI / hardcoded path).
    eval curl $args "'$url'"
}

# Login: email + password → token.
#
# stdout 输出 token string (成功) 或空 (失败); stderr 输出错误信息.
# 失败时 return 非 0 让 caller `set -e` 能 catch.
sc_api_login() {
    local email="$1"
    local password="$2"

    # JSON escape (basic — email / password 一般不含 special char,
    # 但 password 可能有 `"` `\` `$`. jq 工具最稳但 caller 可能没装,
    # 用 sed 简单 escape).
    local e_escaped p_escaped
    e_escaped=$(printf '%s' "$email" | sed 's/\\/\\\\/g; s/"/\\"/g')
    p_escaped=$(printf '%s' "$password" | sed 's/\\/\\\\/g; s/"/\\"/g')

    local body="{\"email\":\"$e_escaped\",\"password\":\"$p_escaped\"}"

    local resp
    resp=$(_sc_api_curl POST /api/v1/passport/auth/login "$body" "") || {
        echo "sc-api: login HTTP failed" >&2
        return 1
    }

    # Response shape (Xboard):
    #   { "data": { "token": "<...>", "auth_data": "<...>", "is_admin": 0 } }
    # 或 error:
    #   { "message": "用户名或密码错误" }
    #
    # ⚠️ **认证 token 是 auth_data, 不是 token** —— auth_data 才是后续 API
    # 的 Authorization header 值 (跟桌面/手机 client auth.dart 完全一致:
    # 它存 data['auth_data'] 当 token, 用它做 Authorization)。data.token 是
    # 另一个东西 (订阅相关), 拿它做 Authorization 会 401 / 或登录返回里压根
    # 没 token 字段 → 取到空直接误报"登录失败"。取错字段 = OpenWrt 端登录
    # 一直失败的真因 (之前用假密码只测到 endpoint 通, 没走到取字段这步)。
    local token
    token=$(printf '%s' "$resp" | jq -r '.data.auth_data // empty')
    if [ -z "$token" ]; then
        local msg
        msg=$(printf '%s' "$resp" | jq -r '.message // "unknown"')
        echo "sc-api: login failed: $msg" >&2
        return 1
    fi

    printf '%s' "$token"
}

# Get subscribe URL (用 mihomo 拉真实订阅 YAML).
#
# stdout: subscribe_url string. 失败 stderr + return 非 0.
sc_api_get_subscribe() {
    local token="$1"
    [ -n "$token" ] || {
        echo "sc-api: get_subscribe needs token (login first)" >&2
        return 2
    }

    local resp
    resp=$(_sc_api_curl GET /api/v1/user/getSubscribe "" "$token") || {
        echo "sc-api: getSubscribe HTTP failed" >&2
        return 1
    }

    # Response: { "data": { "subscribe_url": "https://.../api/v1/client/subscribe?token=..." } }
    local sub
    sub=$(printf '%s' "$resp" | jq -r '.data.subscribe_url // empty')
    [ -n "$sub" ] || {
        echo "sc-api: subscribe_url not in response" >&2
        return 1
    }

    printf '%s' "$sub"
}

# Get user info (用户名 / 套餐 / 到期 / 流量) — overview 页显示用.
#
# stdout: 完整 JSON (caller 用 jq 解); 失败 stderr + 非 0.
sc_api_user_info() {
    local token="$1"
    [ -n "$token" ] || {
        echo "sc-api: user_info needs token" >&2
        return 2
    }

    _sc_api_curl GET /api/v1/user/info "" "$token"
}
