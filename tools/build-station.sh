#!/usr/bin/env bash
# Build sc-station-<slug>_<version>_<arch>.ipk for one (station, arch).
#
# 跑 OpenWRT SDK Docker 容器, fetch mihomo binary, sed Makefile 替换
# brand/station, 然后 make package/sc-station/compile. 出来的 .ipk
# copy 到 release/.
#
# Usage:
#   tools/build-station.sh <slug> <arch>
#
# Examples:
#   tools/build-station.sh scloud x86_64
#   tools/build-station.sh mantouyun aarch64_cortex-a53
#
# Pre-req: docker + jq. CI ubuntu-22.04 runner 都自带, 本地装 docker
# 跟 `apt install jq`.

set -euo pipefail

if [ $# -lt 2 ]; then
    echo "Usage: $0 <station-slug> <arch>" >&2
    echo "  station-slug: scloud / mantouyun / ..." >&2
    echo "  arch: x86_64 / aarch64_cortex-a53 / arm_cortex-a9_neon / ..." >&2
    exit 2
fi

STATION="$1"
ARCH="$2"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

JSON="stations/$STATION/station.json"
[ -f "$JSON" ] || { echo "stations/$STATION/station.json not found" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq not found" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "curl not found" >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { echo "tar not found" >&2; exit 1; }

BRAND="$(jq -er .brand "$JSON")"
NAME="$(jq -er .name "$JSON")"
PANEL_URL="$(jq -er '.panelEndpoints[0]' "$JSON")"
# phase 1 — global version. phase 3 改读 root VERSION file 或 git tag.
VERSION="${VERSION:-5.0.0}"
RELEASE="${RELEASE:-1}"

# mihomo binary 命名: GitHub MetaCubeX/mihomo release 用 arch tag.
# build-linux.yml (sc_linux) v1.19.24 实测过, 我们用同款.
MIHOMO_VERSION="${MIHOMO_VERSION:-v1.19.24}"

# Arch 映射 — OpenWRT 给 mihomo 的 arch label 不同, 需要 mapping table.
# OpenWRT arch (build-station.sh 输入) → mihomo asset arch (download URL).
case "$ARCH" in
    x86_64)              MIHOMO_ARCH=amd64 ;;
    aarch64_*)           MIHOMO_ARCH=arm64 ;;
    arm_cortex-a9_neon|arm_cortex-a15_neon-vfpv4)
                         MIHOMO_ARCH=armv7 ;;
    arm_cortex-a7_neon-vfpv4|arm_cortex-a7)
                         MIHOMO_ARCH=armv7 ;;
    mipsel_24kc)         MIHOMO_ARCH=mipsle-softfloat ;;
    mips_24kc)           MIHOMO_ARCH=mips-softfloat ;;
    *) echo "未知 arch $ARCH — 加 mapping 到 build-station.sh" >&2; exit 1 ;;
esac

# OpenWRT SDK 版本 + target subdir mapping. 官方下载站结构:
#   https://downloads.openwrt.org/releases/<version>/targets/<target>/<subtarget>/
#     openwrt-sdk-<version>-<arch>_<gcc>_musl.Linux-x86_64.tar.xz
#
# arch (用户传入) → target subdir + SDK 文件名各组成部分 的 mapping.
# OpenWRT target 不是按 arch 1:1, 跟实际 SoC / board family 走 — 这里
# 选最通用的:
OPENWRT_RELEASE="${OPENWRT_RELEASE:-23.05.5}"
case "$ARCH" in
    x86_64)
        TARGET_DIR="x86/64"
        ARCH_DASH="x86-64"
        GCC_VER="gcc-12.3.0_musl"
        ;;
    aarch64_cortex-a53)
        TARGET_DIR="armsr/armv8"
        ARCH_DASH="aarch64_cortex-a53"
        GCC_VER="gcc-12.3.0_musl"
        ;;
    arm_cortex-a9_neon)
        TARGET_DIR="bcm53xx/generic"
        ARCH_DASH="arm_cortex-a9_neon"
        GCC_VER="gcc-12.3.0_musl_eabi"
        ;;
    *) echo "unknown arch $ARCH — 加 mapping" >&2; exit 1 ;;
esac

SDK_TARBALL="openwrt-sdk-${OPENWRT_RELEASE}-${ARCH_DASH}_${GCC_VER}.Linux-x86_64.tar.xz"
SDK_URL="https://downloads.openwrt.org/releases/${OPENWRT_RELEASE}/targets/${TARGET_DIR}/${SDK_TARBALL}"

echo "[sc_openwrt] station=$STATION ($BRAND) arch=$ARCH mihomo=$MIHOMO_ARCH"
echo "[sc_openwrt] panel_url=$PANEL_URL"
echo "[sc_openwrt] SDK=$SDK_URL"

# ---- Fetch mihomo binary --------------------------------------------------
mkdir -p "$REPO_ROOT/_mihomo_cache"
MIHOMO_GZ="$REPO_ROOT/_mihomo_cache/mihomo-linux-${MIHOMO_ARCH}-${MIHOMO_VERSION}.gz"
MIHOMO_BIN="$REPO_ROOT/_mihomo_cache/mihomo-linux-${MIHOMO_ARCH}-${MIHOMO_VERSION}"
if [ ! -f "$MIHOMO_BIN" ]; then
    echo "[mihomo] fetching $MIHOMO_VERSION/$MIHOMO_ARCH"
    curl -fL --retry 3 -o "$MIHOMO_GZ" \
        "https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VERSION}/mihomo-linux-${MIHOMO_ARCH}-${MIHOMO_VERSION}.gz"
    gunzip -f "$MIHOMO_GZ"
    chmod +x "$MIHOMO_BIN"
fi

# ---- Prep package source: sed Makefile + UCI defaults ---------------------
# Docker 容器内 mount 的 source 是 immutable, 我们 cp 一份到 build/ 再
# sed, 避免改 commit-controlled file.
BUILD_DIR="$REPO_ROOT/build/sc-station-${NAME}"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
cp -r "$REPO_ROOT/package/sc-station/." "$BUILD_DIR/"

# Makefile: PKG_NAME → sc-station-<slug>
sed -i -E "s/^(PKG_NAME:=).*/\1sc-station-${NAME}/" "$BUILD_DIR/Makefile"
sed -i -E "s/^(PKG_VERSION:=).*/\1${VERSION}/" "$BUILD_DIR/Makefile"
sed -i -E "s/^(PKG_RELEASE:=).*/\1${RELEASE}/" "$BUILD_DIR/Makefile"

# Makefile Package/$(PKG_NAME) 也要跟着改, 但我们用 $(PKG_NAME) 引用所以
# 自动同步. 只 TITLE 加 brand 显示名.
sed -i -E "s|^  TITLE:=.*|  TITLE:=${BRAND} VPN (mihomo + LuCI)|" "$BUILD_DIR/Makefile"

# UCI config 默认值: brand / station / panel_url (login 页面用).
sed -i -E \
    -e "s|^(\toption brand ').*'|\1${BRAND}'|" \
    -e "s|^(\toption station ').*'|\1${NAME}'|" \
    "$BUILD_DIR/files/sc-station.config"
# panel_url UCI 字段 phase 0 没 declare, 加进去.
if ! grep -q '^\toption panel_url ' "$BUILD_DIR/files/sc-station.config"; then
    sed -i "/^\toption station '/a\\
\toption panel_url '${PANEL_URL}'" "$BUILD_DIR/files/sc-station.config"
fi

# 复制 mihomo binary 到 package files/ (Makefile Build/Compile 验证 +
# install copy 到 /usr/bin/sccore).
cp "$MIHOMO_BIN" "$BUILD_DIR/files/sccore"
chmod +x "$BUILD_DIR/files/sccore"

# ---- Native SDK build (no Docker) -----------------------------------------
# 之前 phase 1 试用 openwrtorg/sdk Docker image — 实际 image 不可靠
# publish 到 Docker Hub (报 'repository does not exist'). 改用 OpenWRT
# 官方 downloads.openwrt.org 拉 SDK tarball, native install 在 CI runner
# 上 build. ubuntu-22.04 自带 build-essential + gcc 满足 SDK requirements.
#
# SDK 解压后~500MB, GitHub Actions runner 有 14GB free, 没压力.
mkdir -p "$REPO_ROOT/release"

SDK_CACHE="$REPO_ROOT/_openwrt_sdk_cache"
mkdir -p "$SDK_CACHE"

if [ ! -f "$SDK_CACHE/$SDK_TARBALL" ]; then
    echo "[sdk] fetching $SDK_URL"
    curl -fL --retry 3 -o "$SDK_CACHE/$SDK_TARBALL" "$SDK_URL"
fi

# 解压到 build/ 旁边. 每次 fresh extract — SDK 占 ~500MB 不复用, 避免
# 跨 build 状态污染.
SDK_WORK="$REPO_ROOT/build/sdk-${ARCH}"
rm -rf "$SDK_WORK"
mkdir -p "$SDK_WORK"
echo "[sdk] extracting $SDK_TARBALL"
tar xJf "$SDK_CACHE/$SDK_TARBALL" -C "$SDK_WORK" --strip-components=1

# OpenWRT SDK 需要 host 装 build deps. ubuntu-22.04 GitHub runner 大多
# 自带, 装个 fallback list 防漏.
if ! command -v ccache >/dev/null 2>&1; then
    echo "[sdk] installing host build deps"
    sudo apt-get install -y \
        build-essential ccache ecj fastjar file g++ gawk \
        gettext git java-propose-classpath libelf-dev libncurses5-dev \
        libncursesw5-dev libssl-dev python3 python3-distutils \
        python3-setuptools rsync subversion swig time \
        xsltproc zlib1g-dev unzip || true
fi

cd "$SDK_WORK"

# 把我们的 package 丢进 SDK package/ tree.
mkdir -p package/sc-station-stage
cp -r "$BUILD_DIR/." package/sc-station-stage/

# 拉所有 feeds (luci-base / luci-mod-admin-full 等是 luci feed).
echo "[sdk] feeds update + install"
./scripts/feeds update -a
./scripts/feeds install -a

# defconfig 用 SDK 自带 .config (针对这个 target build 好的最小集),
# 我们只 build 我们这一个 package, 不动 image config.
make defconfig

echo "[sdk] make package/sc-station-stage/compile"
# -j1 顺序 build, parallel error 跟别的 output 交织看不清. V=s verbose
# 让 patchelf / strip 子工具 output 直接可见.
#
# **make 返非零不直接 abort 整个 script** — 实测 OpenWRT SDK make 在 .ipk
# 已经产出的情况下还是会因为 sub-step warning (Go static binary patchelf
# / package index 之类) 返 exit 2. 不能 trust make exit code 当 build
# success/failure signal, 改成 "看 .ipk 是否产出" 作为真 success criterion.
make package/sc-station-stage/compile V=s -j1 || MAKE_EXIT=$?

# .ipk 在 bin/packages/<arch>/base/. 不在 → make 真 failed, 提取关键
# 错误信息让 CI log 一眼能找原因.
IPK_FILES=$(find bin/packages -name 'sc-station-*.ipk' 2>/dev/null)
if [ -z "$IPK_FILES" ]; then
    echo "ERROR: 没找到 .ipk 产物 (make exit=${MAKE_EXIT:-?})" >&2
    find bin -name '*.ipk' 2>/dev/null >&2 || echo "  (bin/ 下没任何 .ipk)" >&2
    exit 1
fi

# .ipk 出来了, build 算 success. make 返非零是 sub-step warning 误报.
if [ -n "${MAKE_EXIT:-}" ]; then
    echo "[sdk] note: make returned exit=$MAKE_EXIT but .ipk produced — sub-step warning, treating as success"
fi

cp $IPK_FILES "$REPO_ROOT/release/"
cd "$REPO_ROOT"

# ---- Output ---------------------------------------------------------------
OUT=$(ls -t "$REPO_ROOT/release/sc-station-${NAME}_${VERSION}-${RELEASE}_${ARCH}.ipk" 2>/dev/null | head -1)
if [ -z "$OUT" ]; then
    # filename 可能不完全 match (e.g. release suffix), grep 任何 station+arch.
    OUT=$(ls -t "$REPO_ROOT/release/sc-station-${NAME}_"*"_${ARCH}.ipk" 2>/dev/null | head -1)
fi

if [ -n "$OUT" ] && [ -f "$OUT" ]; then
    echo "[done] $OUT ($(stat -c '%s' "$OUT") bytes)"
else
    echo "ERROR: 找不到 .ipk 输出" >&2
    ls -la "$REPO_ROOT/release/" >&2
    exit 1
fi
