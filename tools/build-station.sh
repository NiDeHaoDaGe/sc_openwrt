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
command -v docker >/dev/null 2>&1 || { echo "docker not found" >&2; exit 1; }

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

# OpenWRT SDK 镜像版本. 23.05 当前 stable.
OPENWRT_RELEASE="${OPENWRT_RELEASE:-23.05.5}"
SDK_IMAGE="openwrtorg/sdk:${OPENWRT_RELEASE}-${ARCH}"

echo "[sc_openwrt] station=$STATION ($BRAND) arch=$ARCH mihomo=$MIHOMO_ARCH"
echo "[sc_openwrt] panel_url=$PANEL_URL"
echo "[sc_openwrt] SDK=$SDK_IMAGE"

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

# ---- Docker SDK build -----------------------------------------------------
# 跑 OpenWRT SDK 容器: 把我们的 build/sc-station-<slug>/ 当 OpenWRT
# 单包 source feed. 容器内 `make package/sc-station-<slug>/compile`
# 出 .ipk.
mkdir -p "$REPO_ROOT/release"

# Image pull (cache)
echo "[docker] pulling $SDK_IMAGE"
docker pull "$SDK_IMAGE" >/dev/null

# 容器内步骤 (写成 heredoc 一次性跑):
docker run --rm \
    -v "$BUILD_DIR:/host/sc-station:ro" \
    -v "$REPO_ROOT/release:/host/release" \
    -u 1000:1000 \
    "$SDK_IMAGE" \
    /bin/bash -c '
        set -euo pipefail
        cd /home/build/openwrt

        # 把我们的包丢进 package/ tree.
        mkdir -p package/sc-station-stage
        cp -r /host/sc-station/. package/sc-station-stage/

        # 默认 SDK feeds.conf (mihomo 不需要别的 feed, luci 已经在 default).
        ./scripts/feeds update -a >/dev/null
        ./scripts/feeds install -a >/dev/null

        # 编译这一个包.
        make defconfig >/dev/null
        make package/sc-station-stage/compile V=s

        # 复制 .ipk 出来. 路径 bin/packages/<arch>/base/sc-station-<slug>_*.ipk
        cp bin/packages/*/base/sc-station-*.ipk /host/release/ 2>/dev/null || {
            echo "ERROR: 没找到 .ipk 产物" >&2
            find bin -name "*.ipk" >&2
            exit 1
        }
    '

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
