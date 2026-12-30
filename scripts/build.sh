#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET="${1:-}"
SUBTARGET="${2:-}"
PROFILE="${3:-}"
PACKAGES_PROFILE="${4:-}"
VERSION="${5:-}"

if [ -z "$TARGET" ] || [ -z "$SUBTARGET" ] || [ -z "$PROFILE" ] || [ -z "$PACKAGES_PROFILE" ]; then
    echo "Usage: $0 <TARGET> <SUBTARGET> <PROFILE> <PACKAGES_PROFILE> [VERSION]" >&2
    exit 1
fi

log() {
    printf '[%s] %s\n' "$(date +'%T')" "$*"
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +'%T')" "$*" >&2
    exit 1
}

resolve_version() {
    local req="${1:-}"
    local default_major="25.12"
    if [ -z "$req" ] || [ "$req" = "latest" ]; then
        req="$default_major"
    fi

    local versions
    versions=$(curl -fsSL --retry 3 https://downloads.openwrt.org/releases/ 2>/dev/null | \
        grep -oE 'href="[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?/"' | \
        sed 's/href="//;s/\///;s/"//' | sort -V || true)

    if [ -z "$versions" ]; then
        versions=$(git ls-remote --tags --refs https://github.com/openwrt/openwrt.git 2>/dev/null | awk -F'/' '{print $NF}' | sed 's/^v//' || true)
    fi

    if echo "$versions" | grep -qx "$req"; then
        echo "$req"
        return
    fi

    local matched
    local escaped_req="${req//./\\.}"
    matched=$(echo "$versions" | grep -E "^${escaped_req}\.[0-9]+" | grep -v 'rc' | sort -V | tail -n 1 || true)
    if [ -n "$matched" ]; then
        echo "$matched"
        return
    fi

    matched=$(echo "$versions" | grep -E "^${escaped_req}" | grep -v 'rc' | sort -V | tail -n 1 || true)
    if [ -n "$matched" ]; then
        echo "$matched"
        return
    fi

    echo "${req:-25.12.6}"
}

VERSION=$(resolve_version "$VERSION")
log "Using OpenWrt release: ${VERSION}"
# OpenWrt 主版本系列（如 25.12.6 -> 25.12），用于固定安装对应分支的 ImmortalWrt 签名公钥。
OPENWRT_SERIES=$(printf '%s' "$VERSION" | grep -oE '^[0-9]+\.[0-9]+' || true)

case "$TARGET" in
    x86)
        ARCH="x86_64"
        ;;
    rockchip)
        ARCH="aarch64_generic"
        ;;
    *)
        die "Unsupported target: ${TARGET}"
        ;;
esac

WORK_DIR="${ROOT_DIR}/build_${TARGET}_${SUBTARGET}_${PROFILE}"
OUTPUT_DIR="${ROOT_DIR}/artifact"
mkdir -p "$WORK_DIR" "$OUTPUT_DIR"

# --- 第三方源配置 -----------------------------------------------------------
# QiuSimons 源：受信任（带公钥），可直接写入 repositories。
CUSTOM_KEY_URL="https://qiusimons.github.io/OpenWrt-Add/keys/custom-feed.rsa.pub"
CUSTOM_FEED_URL="https://qiusimons.github.io/OpenWrt-Add/${ARCH}/packages.adb"
CLEANUP_SCRIPT_URL="https://raw.githubusercontent.com/QiuSimons/OpenWrt-Add/master/core/tools/clean-overlay.sh"

# ImmortalWrt 源：无受信公钥，**不得**写入 repositories（apk 会因 UNTRUSTED signature
# 拒绝解析，且会劫持 kmod-* 优先级导致 404 / ABI 不匹配）。
# 改为：缺失包按需下载 .apk 直接放入 ${IB_DIR}/packages/ 成为 IB 本地受信仓库成员。
#
# ImmortalWrt 目录布局（两者互斥，不可叠加）：
#   分支源：  https://downloads.immortalwrt.org/releases/<branch>/packages/<arch>/<feed>/
#   主线快照：https://downloads.immortalwrt.org/snapshots/packages/<arch>/<feed>/   （无 releases/ 前缀）
# IMMORTALWRT_BASE_URL 指到 packages/ 的上一级目录，默认使用主线快照。
IMMORTALWRT_BASE_URL="${IMMORTALWRT_BASE_URL:-https://downloads.immortalwrt.org/snapshots}"
IMMORTALWRT_FEEDS="${IMMORTALWRT_FEEDS:-luci packages}"
# 公钥来源：git 仓库 immortalwrt/keyring 的 apk/*.pem（注意是 .pem 不是 .pub：
# 分支源用 immortalwrt-<branch>.pem，主线快照用 immortalwrt-snapshots.pem）。
# 一律 git clone，不要用 GitHub API 列举（CI 共享出口 IP 易限流）。
KEYRING_GIT="${KEYRING_GIT:-https://github.com/immortalwrt/keyring.git}"
KEYRING_DIR="${WORK_DIR}/imm-keys"

# 按 IMMORTALWRT_BASE_URL 选择匹配的签名公钥文件名。
IMMORTALWRT_BASE_CLEAN="${IMMORTALWRT_BASE_URL%/}"
case "$IMMORTALWRT_BASE_CLEAN" in
    */snapshots)
        IMMORTALWRT_KEY_NAME="immortalwrt-snapshots.pem"
        ;;
    */releases/*)
        # 分支源目录名为 25.12-SNAPSHOT（或 25.12），公钥名为 immortalwrt-25.12.pem。
        IMMORTALWRT_BRANCH="$(basename "$IMMORTALWRT_BASE_CLEAN")"
        IMMORTALWRT_KEY_NAME="immortalwrt-${IMMORTALWRT_BRANCH%-SNAPSHOT}.pem"
        ;;
    *)
        IMMORTALWRT_KEY_NAME=""
        ;;
esac

IB_NAME="openwrt-imagebuilder-${VERSION}-${TARGET}-${SUBTARGET}.Linux-x86_64"
IB_DIR="${WORK_DIR}/${IB_NAME}"

if [ ! -d "$IB_DIR" ]; then
    bash "${SCRIPT_DIR}/download-imagebuilder.sh" "$TARGET" "$SUBTARGET" "$VERSION"
    IB_ARCHIVE="${IB_CACHE_DIR:-${ROOT_DIR}/.cache/imagebuilder}/${IB_NAME}.tar.zst"
    tar --zstd -xf "$IB_ARCHIVE" -C "$WORK_DIR"
fi

patch_imagebuilder_abi_suffix() {
    local makefile="${IB_DIR}/Makefile"
    local old="awk -F= '{print \$\$2; exit}'"
    local new="awk -F= '{split(\$\$2,a,\" \"); print a[1]; exit}'"

    if grep -qF -- "$old" "$makefile"; then
        sed -i "s|$old|$new|" "$makefile"
        log "Patched ImageBuilder Makefile to strip extra apk tags from ABI suffixes"
    fi
}

patch_imagebuilder_abi_suffix

mkdir -p "${IB_DIR}/keys"
log "Fetching feed signing key: ${CUSTOM_KEY_URL}"
curl -fsSL --retry 3 --retry-delay 2 "$CUSTOM_KEY_URL" -o "${IB_DIR}/keys/custom-feed.rsa.pub" || die "Failed to download feed signing key"

# repositories 只接受纯 URL（每行一条）；opkg 式 "src/gz" 前缀会让 apk 拒绝整个文件。
# 只保留官方源 + QiuSimons 受信源。
if ! grep -qxF "$CUSTOM_FEED_URL" "${IB_DIR}/repositories"; then
    sed -i "1i ${CUSTOM_FEED_URL}" "${IB_DIR}/repositories"
fi

fetch_immortalwrt_keyring() {
    rm -rf "$KEYRING_DIR"
    if git clone --depth 1 "$KEYRING_GIT" "$KEYRING_DIR" >/dev/null 2>&1; then
        local count
        count=$(find "${KEYRING_DIR}/apk" -maxdepth 1 \( -name '*.pem' -o -name '*.pub' \) 2>/dev/null | wc -l | tr -d ' ')
        log "Installed ${count} ImmortalWrt signing key(s) from keyring repository"
    else
        log "WARNING: Failed to clone ImmortalWrt keyring ${KEYRING_GIT}; firmware will lack ImmortalWrt apk keys"
        rm -rf "$KEYRING_DIR"
    fi
}

fetch_immortalwrt_keyring

OVERLAY_DIR="${WORK_DIR}/overlay"
rm -rf "$OVERLAY_DIR"
mkdir -p "$OVERLAY_DIR"

if [ -d "${ROOT_DIR}/files" ]; then
    cp -af "${ROOT_DIR}/files/." "$OVERLAY_DIR/"
fi

mkdir -p "${OVERLAY_DIR}/usr/bin"
log "Fetching clean-overlay utility: ${CLEANUP_SCRIPT_URL}"
curl -fsSL --retry 3 --retry-delay 2 "$CLEANUP_SCRIPT_URL" -o "${OVERLAY_DIR}/usr/bin/clean-overlay" || die "Failed to download clean-overlay.sh"
chmod +x "${OVERLAY_DIR}/usr/bin/clean-overlay"

mkdir -p "${OVERLAY_DIR}/etc/apk/keys"
cp -af "${IB_DIR}/keys/custom-feed.rsa.pub" "${OVERLAY_DIR}/etc/apk/keys/"

# 将 ImmortalWrt 公钥写入固件 /etc/apk/keys/（用于设备端 apk 信任 ImmortalWrt 源）。
# 安装两把：与 IMMORTALWRT_BASE_URL 匹配的 feed 公钥（默认 snapshots），
# 以及当前 OpenWrt 系列对应的分支公钥（如 25.12 -> immortalwrt-25.12.pem），
# 这样无论设备端加的是 snapshots 源还是 25.12 分支源都能通过签名校验。
# 两把都不存在时回退为安装 keyring 里所有 immortalwrt-*.pem / *.pub。
if [ -d "${KEYRING_DIR}/apk" ]; then
    installed_key=0
    key_seen=" "
    for name in "$IMMORTALWRT_KEY_NAME" "immortalwrt-${OPENWRT_SERIES}.pem"; do
        [ -n "$name" ] || continue
        case "$key_seen" in
            *" ${name} "*) continue ;;
        esac
        key_seen="${key_seen}${name} "
        if [ -f "${KEYRING_DIR}/apk/${name}" ]; then
            cp -af "${KEYRING_DIR}/apk/${name}" "${OVERLAY_DIR}/etc/apk/keys/"
            log "Installed ImmortalWrt signing key into firmware: ${name}"
            installed_key=$((installed_key + 1))
        else
            log "WARNING: ImmortalWrt signing key '${name}' not found in keyring"
        fi
    done

    if [ "$installed_key" = "0" ]; then
        log "WARNING: No matching ImmortalWrt signing key found in keyring; installing all immortalwrt keys as fallback"
        for key in "${KEYRING_DIR}"/apk/immortalwrt-*.pem "${KEYRING_DIR}"/apk/immortalwrt-*.pub; do
            [ -f "$key" ] || continue
            cp -af "$key" "${OVERLAY_DIR}/etc/apk/keys/"
            log "Installed ImmortalWrt signing key into firmware: $(basename "$key")"
        done
    fi
fi

mkdir -p "${OVERLAY_DIR}/etc/apk/repositories.d"
echo "$CUSTOM_FEED_URL" > "${OVERLAY_DIR}/etc/apk/repositories.d/customfeeds.list"

if [ "$TARGET" = "rockchip" ]; then
    mkdir -p "${OVERLAY_DIR}/etc/apk"
    echo "aarch64_generic" >> "${OVERLAY_DIR}/etc/apk/arch"
fi

load_packages() {
    local file="$1"
    [ -f "$file" ] || die "Package profile not found: $file"
    grep -v '^[[:space:]]*#' "$file" | grep -v '^[[:space:]]*$' | tr '\n' ' '
}

PACKAGES="$(load_packages "${ROOT_DIR}/profiles/packages.common") $(load_packages "${ROOT_DIR}/profiles/${PACKAGES_PROFILE}")"
BUILD_LOG="${WORK_DIR}/build.log"
SKIPPED_PACKAGES=""
INJECTED_PACKAGES=""
MAX_SKIP_ROUNDS=5
MAX_BUILD_RETRIES=2
MAX_INJECT_ROUNDS=20

build_firmware() {
    local packages="$1"
    make -C "$IB_DIR" image \
        PROFILE="$PROFILE" \
        PACKAGES="$packages" \
        FILES="$OVERLAY_DIR" \
        ROOTFS_PARTSIZE="1024" 2>&1 | tee "$BUILD_LOG"
}

missing_packages_from_log() {
    local log_file="$1"
    # apk (OpenWrt 25.x): "<pkg> (no such package):"
    sed -nE 's/^[[:space:]]*([^ ]+) \(no such package\):[[:space:]]*$/\1/p' "$log_file"
    # opkg (OpenWrt 24.x and older): "opkg_install_cmd: Cannot install package <pkg>."
    sed -nE 's/.*opkg_install_cmd: Cannot install package ([^ ]+)\.$/\1/p' "$log_file"
}

list_contains() {
    case " $1 " in
        *" $2 "*) return 0 ;;
        *) return 1 ;;
    esac
}

# 从 ImmortalWrt feed 目录拉取 <pkg> 的 .apk 并放入 IB 本地仓库（${IB_DIR}/packages/）。
# 成功返回 0；所有 feed 都未命中/下载失败则逐条留 WARNING 并返回 1。
imm_fetch_pkg() {
    local pkg="$1"
    local feed feed_url listing file

    for feed in $IMMORTALWRT_FEEDS; do
        feed_url="${IMMORTALWRT_BASE_URL}/packages/${ARCH}/${feed}/"

        if ! listing=$(curl -fsSL --retry 3 --retry-delay 2 "$feed_url" 2>/dev/null); then
            log "WARNING: Unable to list ImmortalWrt feed '${feed}': ${feed_url}"
            continue
        fi

        # 精确匹配 "<pkg>-<数字>...apk"，取版本号最大者（sort -V）。
        file=$(printf '%s\n' "$listing" | \
            grep -oE 'href="[^"]+\.apk"' | \
            sed 's/^href="//; s/"$//' | \
            awk -v p="$pkg" 'index($0, p "-") == 1 { r = substr($0, length(p) + 2); if (r ~ /^[0-9]/) print }' | \
            sort -V | tail -n 1)

        if [ -z "$file" ]; then
            log "WARNING: Package '${pkg}' not found in ImmortalWrt feed '${feed}'"
            continue
        fi

        mkdir -p "${IB_DIR}/packages"
        if curl -fsSL --retry 3 --retry-delay 2 "${feed_url}${file}" -o "${IB_DIR}/packages/${file}"; then
            # 强制 IB 依据 packages/ 目录重新生成本地仓库索引（packages.adb）。
            rm -f "${IB_DIR}/packages/packages.adb"
            log "Downloaded ${file} from ImmortalWrt '${feed}' feed into local repository"
            return 0
        fi

        rm -f "${IB_DIR}/packages/${file}"
        log "WARNING: Failed to download '${pkg}' (${file}) from ImmortalWrt feed '${feed}'"
    done

    return 1
}

write_immortalwrt_feeds_list() {
    local feed
    mkdir -p "${OVERLAY_DIR}/etc/apk/repositories.d"
    : > "${OVERLAY_DIR}/etc/apk/repositories.d/immortalwrt-feeds.list"
    for feed in $IMMORTALWRT_FEEDS; do
        echo "${IMMORTALWRT_BASE_URL}/packages/${ARCH}/${feed}/packages.adb" >> "${OVERLAY_DIR}/etc/apk/repositories.d/immortalwrt-feeds.list"
    done
}

log "Assembling firmware for ${PROFILE} (${VERSION})..."
skip_round=0
build_retry=0
inject_round=0
while :; do
    if build_firmware "$PACKAGES"; then
        break
    fi

    missing="$(missing_packages_from_log "$BUILD_LOG" | sort -u)"

    # 1) 尝试从 ImmortalWrt 本地注入缺失包。
    if [ -n "$missing" ]; then
        injected_any=0
        for pkg in $missing; do
            if list_contains "$INJECTED_PACKAGES" "$pkg"; then
                continue
            fi
            if imm_fetch_pkg "$pkg"; then
                injected_any=1
                INJECTED_PACKAGES="${INJECTED_PACKAGES}${INJECTED_PACKAGES:+ }${pkg}"
            fi
        done

        if [ "$injected_any" = "1" ]; then
            inject_round=$((inject_round + 1))
            if [ "$inject_round" -gt "$MAX_INJECT_ROUNDS" ]; then
                die "Too many ImmortalWrt injection rounds (${MAX_INJECT_ROUNDS}); see ${BUILD_LOG}"
            fi
            write_immortalwrt_feeds_list
            log "Injected ImmortalWrt package(s) into local repository; rebuilding..."
            continue
        fi
    fi

    # 2) 没有可注入的缺失包：若日志里根本没有缺失包，按瞬时故障重试。
    if [ -z "$missing" ]; then
        if [ "$build_retry" -lt "$MAX_BUILD_RETRIES" ]; then
            build_retry=$((build_retry + 1))
            log "WARNING: Firmware build failed without unavailable package(s); retrying (${build_retry}/${MAX_BUILD_RETRIES})..."
            continue
        fi
        die "Firmware build failed (no unavailable package detected). See ${BUILD_LOG}"
    fi

    # 3) 跳过回路：从 PACKAGES 中移除确实不可用的包后重建。
    kept=""
    skipped=""
    for pkg in $PACKAGES; do
        if printf '%s\n' "$missing" | grep -qxF -- "$pkg"; then
            skipped="${skipped}${skipped:+ }${pkg}"
        else
            kept="${kept}${kept:+ }${pkg}"
        fi
    done

    if [ -z "$skipped" ]; then
        die "Firmware build failed: missing package(s) not present in PACKAGES list: $(printf '%s' "$missing" | tr '\n' ' '). See ${BUILD_LOG}"
    fi

    skip_round=$((skip_round + 1))
    if [ "$skip_round" -gt "$MAX_SKIP_ROUNDS" ]; then
        die "Too many unavailable packages; last skipped: ${skipped}. See ${BUILD_LOG}"
    fi

    log "WARNING: Package(s) not available in repositories, skipping: ${skipped}"
    SKIPPED_PACKAGES="${SKIPPED_PACKAGES}${SKIPPED_PACKAGES:+ }${skipped}"
    PACKAGES="$kept"
done

if [ -n "$SKIPPED_PACKAGES" ]; then
    log "WARNING: Firmware built without unavailable package(s): ${SKIPPED_PACKAGES}"
fi

if [ -n "$INJECTED_PACKAGES" ]; then
    log "Firmware built with ImmortalWrt package(s) injected from local repository: ${INJECTED_PACKAGES}"
fi

IB_BIN_DIR="${IB_DIR}/bin/targets/${TARGET}/${SUBTARGET}"
[ -d "$IB_BIN_DIR" ] || die "Output directory not found: $IB_BIN_DIR"

DATE_STR=$(date +%Y-%m-%d)
PLATFORM_LABEL=$(echo "$PROFILE" | sed 's/^friendlyarm_nanopi-/nanopi-/; s/^generic$/x86-64/')

MATCH_PATTERN="*sysupgrade.img.gz"
if [ "$TARGET" = "x86" ]; then
    MATCH_PATTERN="*combined-efi.img.gz"
fi

find "$IB_BIN_DIR" -type f -name "$MATCH_PATTERN" | while read -r img; do
    fname=$(basename "$img")
    clean_suffix=$(echo "$fname" | sed -E "s/^openwrt-.*-${TARGET}-${SUBTARGET}-${PROFILE}-//")
    out_name="YAOF-${PLATFORM_LABEL}-${VERSION}-${DATE_STR}-${clean_suffix}"
    cp -f "$img" "${OUTPUT_DIR}/${out_name}"
    log "Saved: ${out_name}"
done

log "Build completed successfully for ${PROFILE}."
