#!/usr/bin/env bash
# Build sc-station-<slug>_<version>_<arch>.ipk for one (station, arch).
#
# 跑 OpenWRT SDK Docker 容器, mount 我们 package/sc-station/ 进去当
# feed, sed 改 Makefile 替换 PKG_NAME / brand / station, 然后 make
# package/sc-station-<slug>/compile. 出来的 .ipk copy 到 release/.
#
# Usage:
#   tools/build-station.sh <slug> <arch>
#
# Examples:
#   tools/build-station.sh scloud x86_64
#   tools/build-station.sh mantouyun aarch64_cortex-a53
#
# Phase 0 stub — 没真跑 Docker SDK, 只 echo 步骤让 CI / dev 能 dry-run.
# Phase 3 真实现 (CI matrix 也是 phase 3 才 wire up).
#
# Pre-req (phase 3):
#   * docker (CI 上 GitHub Actions 自带)
#   * jq (parse station.json)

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
if [ ! -f "$JSON" ]; then
    echo "stations/$STATION/station.json not found" >&2
    exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
    echo "jq not found — install via: apt install jq (or brew install jq)" >&2
    exit 1
fi

BRAND="$(jq -er .brand "$JSON")"
NAME="$(jq -er .name "$JSON")"
VERSION="5.0.0"  # phase 0 — phase 3 改成读 a global version file

# OpenWRT SDK 镜像 — phase 3 决定具体 version. immortalwrt SDK 中文社区
# 用得多, openwrtorg/sdk 是官方. CI matrix 跟 ARCH 走.
#
# 跟 release version 对齐: 23.05 是当前 stable, 21.02 是 LTS. 24.10 即
# 将出 — phase 3 时再决定 pin 哪个.
OPENWRT_RELEASE="23.05.5"
SDK_IMAGE="openwrtorg/sdk:${OPENWRT_RELEASE}-${ARCH}"

echo "[sc_openwrt] station=$STATION ($BRAND) arch=$ARCH version=$VERSION"
echo "[sc_openwrt] SDK image=$SDK_IMAGE"
echo
echo "[phase 0] this is a stub — real build runs in phase 3."
echo "[phase 0] todo:"
echo "  1. docker pull $SDK_IMAGE"
echo "  2. mount $REPO_ROOT into /home/build/openwrt/feeds/sc/"
echo "  3. sed PKG_NAME -> sc-station-$NAME in package/sc-station/Makefile"
echo "  4. sed UCI default brand=$BRAND station=$NAME into sc-station.config"
echo "  5. (phase 1+) fetch mihomo binary for $ARCH → files/sccore"
echo "  6. ./scripts/feeds update sc && ./scripts/feeds install -a -p sc"
echo "  7. make package/sc-station/compile V=s"
echo "  8. cp bin/packages/*/sc/sc-station-${NAME}_*_${ARCH}.ipk release/"
echo
echo "[phase 0] done (no .ipk produced)"
