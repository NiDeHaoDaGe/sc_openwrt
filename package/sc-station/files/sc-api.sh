#!/bin/sh
#
# sc-station API client (shell version) — 跟桌面/手机 client 调同一组
# Xboard panel API endpoint.
#
# 默认**明文 HTTPS API** (直连 panelEndpoints / 明文转发中间件)。**可选加密**:
# 对只认加密请求的中间件 (cu.k 这种 ENCRYPTED_REQUEST_ONLY=true 的反扫描
# 中间件, 对明文请求一律返 404 伪装), 调 sc_api_enable_crypto 打开后, 每个
# 请求带 x-salt (随机 IV), POST body 用 AES-128-GCM 加密 —— 跟桌面/手机
# client + middleware 同一套 (key=PBKDF2(pw,pw,10000,16), iv=12 随机字节,
# body=base64(AES-128-GCM(key,iv).Seal))。busybox 不带 GCM, 加解密走按 arch
# 交叉编译的 Go 小工具 sc-crypto (build-station.sh 只为加密站点编译它)。
# 响应不要求加密 (不发 x-encrypt-response), 中间件返明文, 下面照旧 jq 解析。
#
# 用法 (LuCI Lua io.popen 调, 或者 SSH 手工):
#   . /usr/lib/sc-station/sc-api.sh
#   sc_api_set_panel "https://1.fzdwd.top"
#   token=$(sc_api_login "user@example.com" "password")
#   sub_url=$(sc_api_get_subscribe "$token")
#
# **只用 `curl` + busybox `grep`/`sed` 解析 JSON, 不依赖 jq 也不依赖 jsonfilter**。
# 5.1.2-2 把 jq 换 jsonfilter, 5.1.2-3 又发现 snapshot/精简固件 (Kiddin' /
# LuCI Master 自编版) 连 jsonfilter 都没装 → "login failed: unknown"。busybox
# 的 grep/sed 任何 OpenWrt 一定有, 字段提取走 _sc_json_str。

# 全局变量 — sc_api_set_panel 设置后续 API 调用的 base URL.
SC_API_PANEL=""
SC_API_TIMEOUT="${SC_API_TIMEOUT:-15}"
SC_API_UA="${SC_API_UA:-Mozilla/5.0 (compatible; sc-station/1.0; OpenWRT)}"

# ---- 可选加密 (x-salt + AES-128-GCM) --------------------------------------
# SC_API_ENCRYPT=1 时所有请求走加密路径 (见 _sc_api_curl / fetch_yaml /
# resolve_panel)。sc_api_enable_crypto 打开它; 明文站点保持 0。
SC_API_ENCRYPT="0"
SC_API_SEC_PASSWORD=""
SC_CRYPTO_BIN="${SC_CRYPTO_BIN:-/usr/bin/sc-crypto}"

# 打开加密: 校验 sc-crypto 助手存在 + 密码非空, 再置 SC_API_ENCRYPT=1。
# 助手缺失 (明文站点没编译它) 或密码空 → 保持明文 (return 非 0, caller 可忽略)。
sc_api_enable_crypto() {
    local sec_password="$1"
    [ -n "$sec_password" ] || { echo "sc-api: enable_crypto 没给密码, 保持明文" >&2; return 1; }
    [ -x "$SC_CRYPTO_BIN" ] || {
        echo "sc-api: $SC_CRYPTO_BIN 不存在 (加密站点要重 build 带 sc-crypto), 保持明文" >&2
        return 1
    }
    # **实跑一次确认 sc-crypto 能在本设备执行** —— `-x` 只看文件在+可执行位, 不保证
    # CPU 架构匹配。装包是 PKGARCH:=all (opkg 不查 CPU 架构) → 给 ARM/MIPS 设备装了
    # x86_64 包 (或反之) 时, sc-crypto 是 wrong-arch ELF, execve 报 ENOEXEC → busybox
    # 退化成把 ELF 字节当 shell 脚本跑 → 满屏 "ELF...not found / unterminated quoted
    # string" 喷进 LuCI 登录页 (客户实际撞到的报错)。跑个最便宜的 `salt` 探一下, 失败
    # 就报清楚的"架构不符, 按设备 CPU 重新 build", 不让乱码泄漏到页面; crypto 保持关
    # → 后续走明文 (CucuCloud 还能回落 dbzk 明文端点登录)。但 mihomo 同样 wrong-arch
    # 起不来 → **真正的修法仍是按设备架构重 build 整个包**, 这里只是把乱码变成人话。
    if ! "$SC_CRYPTO_BIN" salt >/dev/null 2>&1; then
        echo "sc-api: sc-crypto 跑不起来 (架构不符?) — 本机 $(uname -m 2>/dev/null), 这个安装包不是给本设备 CPU 编的。按 \`opkg print-architecture\` 的架构重新 build 整个包。" >&2
        return 1
    fi
    SC_API_SEC_PASSWORD="$sec_password"
    SC_API_ENCRYPT="1"
}

# 生成一个 x-salt header 值 (随机 12 字节 IV 的 base64) —— body-less (GET)
# 请求只需这个 (中间件对空 body 不解密, 明文 query 容忍)。
_sc_api_salt() {
    "$SC_CRYPTO_BIN" salt 2>/dev/null
}

# 从 JSON 取一个**字符串字段值** —— 纯 busybox grep/sed, **jq 和 jsonfilter
# 都不依赖**。5.1.2-2 用 jsonfilter 后仍有 snapshot/精简固件报 "login failed:
# unknown" —— jsonfilter 在那些固件上也没装。busybox 的 sed 一定在。$1=字段名,
# JSON 从 stdin; 只认简单字段 (值里无嵌套引号/转义, Xboard 的 auth_data /
# token / message 都满足); 找不到输出空。
_sc_json_str() {
    tr -d '\r\n' | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

# 设置 panel base URL. 调任何其他 sc_api_* 之前必须 call 一次.
# 通常从 stations/<slug>/station.json 的 panelEndpoints[0] 读出来,
# 烧进 UCI sc-station.config.panel_url (build-station.sh 时写入).
sc_api_set_panel() {
    SC_API_PANEL="$1"
}

# OSS 端点发现 + 自动选活端点 —— 跟 Flutter OssManifestResolver + _pickEndpoint
# 对齐。候选 = OSS-discovered → apiEndpoints → panelEndpoints, 逐个 probe 选第一个
# **明文 API 真能用**的。运营方换地址只更新 OSS, 不用重发 .ipk。
#
# **关键: probe 绝不能看 HTTP 状态码!** 这个 Xboard 变种**成功也返 HTTP 404**
# (反扫描伪装), 跟 Flutter xboard_client.dart 注释一致 ("returns HTTP 404 even on
# success as an anti-scanner trick" / "some panels return 404 even on success")。
# 之前我用 -f (要 2xx) 正好踩这坑, 活端点被当死的跳过。唯一可靠信号 = **响应
# body 是不是明文 Xboard JSON (有 .data)**:
#   - 明文 panel / 中间件 (即使 HTTP 404) body 有 .data  → 选中 (sc-api 明文能用)
#   - **加密中间件** (cu.k 这种要 x-salt) body 是密文/解不了 → jq 失败 → 跳过
#     (sc-api.sh 不实现 x-salt + AES-GCM, 用不了加密中间件, 只能用明文 panel)
#   - nginx 真挡的 404 (body 是 HTML 无 .data) → 跳过
#   - DNS 失败 (body 空) → 跳过
#
#   $1 = oss_urls        (逗号分隔, 可空)
#   $2 = api_endpoints   (逗号分隔, 烧死中间件)
#   $3 = panel_endpoints (逗号分隔, panel 直连 last resort, 可空)
# stdout: 选定的 API base URL。
sc_api_resolve_panel() {
    local oss_urls="$1"
    local api_endpoints="$2"
    local panel_endpoints="$3"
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
        # hi.json: ["https://.."] 或 {"endpoints":["https://.."]}。直接 grep 出
        # 所有 http(s):// URL (数组/对象两种格式都覆盖), 纯 busybox, 不依赖
        # jq/jsonfilter。grep -o 取匹配段, [^"]+ 到下一个引号截断 = 一个完整 URL。
        eps=$(printf '%s' "$manifest" | grep -oE 'https?://[^"]+' 2>/dev/null)
        [ -n "$eps" ] && break
    done
    # 2. 候选顺序 = OSS-discovered → apiEndpoints → panelEndpoints (逗号转空格)。
    local api_list panel_list
    api_list=$(printf '%s' "$api_endpoints" | tr ',' ' ')
    panel_list=$(printf '%s' "$panel_endpoints" | tr ',' ' ')
    # 3. 逐个 probe: 拿 body 看是不是 Xboard JSON (有 .data), **不看状态码**。
    #    **加密站点 probe 也要带 x-salt** —— 否则加密中间件 (cu.k) 对明文 GET
    #    返反扫描 404 → probe 误判它死的跳过, 选不到它。带 x-salt 它才回真实
    #    config JSON (有 .data) 被选中。x-salt 用不带空格的 header 格式 (这条
    #    curl 不走 eval, 靠 word-split, 带空格会被拆成两段)。
    local probe_salt=""
    [ "$SC_API_ENCRYPT" = "1" ] && probe_salt=$(_sc_api_salt)
    local ep body
    # shellcheck disable=SC2086
    for ep in $eps $api_list $panel_list; do
        [ -n "$ep" ] || continue
        ep="${ep%/}"  # 去尾部斜杠
        body=$(curl -sS --max-time 5 -A "$SC_API_UA" \
                   ${probe_salt:+-H x-salt:$probe_salt} \
                   "$ep/api/v1/guest/comm/config" 2>/dev/null)
        # Xboard JSON 判据: body 含 "data" 字段 (明文 panel/中间件即使 HTTP 404
        # body 也有它; 加密响应/nginx HTML 没有)。grep 字面串, 纯 busybox。
        if [ -n "$body" ] && printf '%s' "$body" | grep -q '"data"' 2>/dev/null; then
            printf '%s' "$ep"
            return 0
        fi
    done
    # 4. 一个都没 probe 通, 回**第一个候选** (OSS[0] → api[0] → panel[0])。
    #    probe 用 guest/comm/config, 但有的中间件 (cu.k) 对这个路径 nginx 404、
    #    却对 login 路径正常转发 → probe 误杀。fallback 回第一个候选给它机会,
    #    让后续 login 用真实账号实际试 (去 -f 后 login 看 body 不看状态码)。
    #    不再固定回 apiEndpoints[0] —— 那可能是已失效的 dbzk 这种死地址。
    local first
    # shellcheck disable=SC2086
    for first in $eps $api_list $panel_list; do
        [ -n "$first" ] && { printf '%s' "${first%/}"; return 0; }
    done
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
    # **不要 -f**: 这个 Xboard 变种**成功也返 HTTP 404**(反扫描伪装), -f 会把
    # 带 token 的 404 响应当失败 → 就是 login 报 "curl 404 / HTTP failed" 的
    # 真因 (后端明文没问题, 是 -f 错杀)。-sS 拿到 body, 由 caller (login /
    # get_subscribe) 用 jq 解析字段 (.data.auth_data / .subscribe_url) 判断成败,
    # **不看 HTTP 状态码**。真网络失败 (DNS/连接) curl 仍返回非 0, caller || catch。
    local args="-sS --max-time $SC_API_TIMEOUT -A '$SC_API_UA'"

    [ -n "$token" ] && args="$args -H 'Authorization: $token'"

    if [ "$SC_API_ENCRYPT" = "1" ]; then
        # 加密路径: 每个请求带 x-salt (随机 IV)。POST body 用 AES-128-GCM 加密
        # (iv 跟 x-salt 同一个 —— sc-crypto encrypt 一次出 iv+body 两行)。GET 无
        # body 只带 x-salt。真实 path (中间件在 x-salt 在时接受真实路径)。明文
        # query 中间件容忍。不发 x-encrypt-response → 响应明文, caller 照旧解析。
        if [ "$method" = "POST" ] && [ -n "$data" ]; then
            local enc iv encbody
            # 2>/dev/null: 兜底——万一 enable_crypto 的预检过了但这里仍失败,
            # 也不让 wrong-arch ELF 当脚本跑的乱码漏进 LuCI。
            enc=$(printf '%s' "$data" | "$SC_CRYPTO_BIN" encrypt "$SC_API_SEC_PASSWORD" 2>/dev/null) || {
                echo "sc-api: encrypt 失败 (sc-crypto) — 架构不符? 本机 $(uname -m 2>/dev/null), 按设备架构重新 build" >&2; return 3; }
            iv=$(printf '%s\n' "$enc" | sed -n '1p')
            encbody=$(printf '%s\n' "$enc" | sed -n '2p')
            # encbody 是 base64 (无 @ / 换行), -d 原样发; 显式 json content-type
            # 描述解密后的 payload (中间件解密后转发给 Xboard)。
            args="$args -X POST -H 'Content-Type: application/json' -H 'x-salt: $iv' -d '$encbody'"
        else
            local iv
            iv=$(_sc_api_salt) || { echo "sc-api: salt 失败 (sc-crypto)" >&2; return 3; }
            args="$args -H 'x-salt: $iv'"
            [ "$method" = "GET" ] && args="$args -X GET"
        fi
    else
        [ "$method" = "POST" ] && [ -n "$data" ] && \
            args="$args -X POST -H 'Content-Type: application/json' -d '$data'"
        [ "$method" = "GET" ] && args="$args -X GET"
    fi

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
    token=$(printf '%s' "$resp" | _sc_json_str auth_data)
    if [ -z "$token" ]; then
        local msg
        msg=$(printf '%s' "$resp" | _sc_json_str message)
        # 没 auth_data 也没 message —— 不是简单密码错 (那会有 message)。给线索
        # 方便排错: 空响应 = 网络/端点不可达; 否则贴头 80 字节看响应是什么
        # (登录失败响应是 {"message":...} 或 HTML, 不含后端地址, 贴出来安全)。
        if [ -z "$msg" ]; then
            if [ -z "$resp" ]; then
                msg="空响应 (网络 / 选错端点 / 端点不可达)"
            else
                msg="非预期响应: $(printf '%s' "$resp" | tr -d '\r\n' | head -c 80)"
            fi
        fi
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

    # Response: { "data": { "token": "<subscribe_token>", "subscribe_url": "..." } }
    # **取 .data.token** (稳定的订阅 token), **不是 .data.subscribe_url** ——
    # subscribe_url 是 5 分钟过期的签名直链 (指向 cu.d 加密中间件域名), 明文
    # curl 它 403。跟 Win10 一致 (subscription.dart 取 info['token'] 不取 url)。
    local sub
    sub=$(printf '%s' "$resp" | _sc_json_str token)
    [ -n "$sub" ] || {
        echo "sc-api: subscribe token not in response" >&2
        return 1
    }

    printf '%s' "$sub"
}

# 用 subscribe token 拉 mihomo YAML 写到文件。**核心修复** (对齐 Win10
# subscription.dart): 用 /api/v1/client/subscribe?token=<>&flag=meta + UA
# **clash.meta** —— Xboard subscribe controller 按 UA 切输出格式: `clash.meta`
# → 含 anytls/hysteria2 的 mihomo YAML; 普通 UA → 阉割版甚至 403 (sc-station
# 之前用 'mihomo/sc-station OpenWRT' 就吃了 403)。明文中间件不像加密中间件
# 那样自动注入 flag=meta, 这里显式带上。不要 -f (Xboard 反扫描 404), 看 body
# 是不是 mihomo YAML (含 proxies:)。
#   $1 = subscribe token   $2 = 输出文件路径 (写原始 YAML)
sc_api_fetch_yaml() {
    local sub_token="$1"
    local out_file="$2"
    [ -n "$sub_token" ] || { echo "sc-api: fetch_yaml needs subscribe token" >&2; return 2; }
    [ -n "$out_file" ] || { echo "sc-api: fetch_yaml needs output path" >&2; return 2; }
    [ -n "$SC_API_PANEL" ] || { echo "sc-api: panel URL not set" >&2; return 2; }

    mkdir -p "$(dirname "$out_file")"
    # **先写临时文件, 校验通过才 mv 原子替换正式文件** (5.1.5-4)。旧版 curl -o 直接
    # 写正式文件、失败再 rm -f 它 —— 刷新订阅一失败, 已保存的好节点就被覆盖/删掉,
    # 服务随之起不来 ("没有节点配置")。现在失败只删临时文件, 已保存的 subscribe.yaml
    # 原样保留, 刷新订阅据此**回退用已保存的节点**; mv 同目录原子, init 不会读到半截。
    # curl 写文件 (-o) 不经 shell 变量 —— 订阅 YAML 几十 KB, 塞进 busybox ash 变量再
    # `case` 匹配不可靠 (大 body 假阴性 "no proxies"), grep 处理大文件稳。
    # 加密站点: 带 x-salt (GET 无 body, 只需 header)。token/flag query 明文 ——
    # 中间件 decryptQuery 解不开就当明文容忍 (我们这条 query 故意不加密)。
    local tmp_file="${out_file}.new"
    local ysalt=""
    rm -f "$tmp_file"
    [ "$SC_API_ENCRYPT" = "1" ] && ysalt=$(_sc_api_salt)
    # umask 077: 临时文件一落盘就是 600 (含节点 IP/密码, 不让 LAN 用户 cat)
    ( umask 077
      curl -sS --max-time 40 -A "clash.meta" ${ysalt:+-H x-salt:$ysalt} -o "$tmp_file" \
          "${SC_API_PANEL}/api/v1/client/subscribe?token=${sub_token}&flag=meta" 2>/dev/null )

    # 有效 mihomo YAML 判据: 有 proxies: (内联节点) 或 proxy-providers: (订阅
    # provider)。不看 HTTP 状态码 (Xboard 反扫描 404 也可能是成功)。
    if grep -Eq '^(proxies|proxy-providers):' "$tmp_file" 2>/dev/null; then
        chmod 600 "$tmp_file"
        mv -f "$tmp_file" "$out_file"
        return 0
    fi
    # 区分原因给可操作错误 (controller 已用 {...} 2>&1 捕获, 会显示到 LuCI):
    #   空 body = 端点/DNS/token/加密问题; 有 body 没 proxies = 套餐/订阅为空。
    if [ ! -s "$tmp_file" ]; then
        echo "sc-api: client/subscribe 返回空 (端点不可达 / DNS / token 无效, panel=$SC_API_PANEL)" >&2
    else
        echo "sc-api: 订阅无可用节点 (返回体没有 proxies —— 套餐到期/未购/账号被禁?)" >&2
    fi
    rm -f "$tmp_file"  # 只删临时文件, 已保存的正式节点文件不动 (供回退)
    return 1
}

# 一站式: getSubscribe 拿 token → fetch YAML 写本地。login / refresh 都用它,
# 把节点配置缓存到本地 (跟 Win10 一样), 之后启动 mihomo 读本地不再拉网络。
# stdout: subscribe token (caller 存 UCI 供 refresh 复用); 失败 stderr + 非 0。
#   $1 = auth token (Authorization)   $2 = 输出 YAML 文件路径
sc_api_fetch_to_file() {
    local auth_token="$1"
    local out_file="$2"
    local sub_token i=0
    # **重试 6 次 (间隔 2s)** —— kmlab 客户真机实测: getSubscribe 稳, 但
    # **client/subscribe (经 km.k 加密中间件拉节点 YAML) 间歇性返回空**, 重试一两次
    # 就拿到 (24KB 真节点 YAML)。客户卡"正在获取节点"正是连续撞空 + 旧版只重试 3 次
    # 不够 → subscribe.yaml 一直没写成。6 次把"连续全空"概率压到很低; 成功立即返回
    # (不白等), 空响应是快速返回 (非超时), 6 次最坏也就 ~20s, LuCI 刷新扛得住。
    while [ $i -lt 6 ]; do
        if sub_token=$(sc_api_get_subscribe "$auth_token") && \
           [ -n "$sub_token" ] && \
           sc_api_fetch_yaml "$sub_token" "$out_file"; then
            printf '%s' "$sub_token"
            return 0
        fi
        i=$((i + 1))
        [ $i -lt 6 ] && sleep 2
    done
    return 1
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

# 拉中间件「显示配置」(延迟打折) —— 跟桌面/手机端 display_config.dart 完全一致:
# GET /api/v1/scloud/display (中间件自己读 .env 的 LATENCY_DISCOUNT / LATENCY_FLOOR_MS
# 返回, **不转 Xboard**)。响应 { "data": { "latency_discount": 0.7, "latency_floor_ms": 50 } }。
# 客户端按 max(round(real*discount), floor) 显示延迟 (打折让节点显得更快, 运营方
# 在中间件统一配)。需 auth token; 加密站点 _sc_api_curl 自动带 x-salt。
# stdout: 完整 JSON; 失败 stderr + 非 0。
sc_api_display_config() {
    local token="$1"
    [ -n "$token" ] || { echo "sc-api: display_config needs token" >&2; return 2; }
    _sc_api_curl GET /api/v1/scloud/display "" "$token"
}
