#!/bin/bash
#============================================================================================
# diy-part1.sh —— feeds update 之前执行：把「官方 feeds 里没有、需要源码编译」的包放进 package/
#
#   约定（和 plugins.conf 一一对应）：
#     第三方源 → 克隆到临时目录 → 只把真正的包目录（含 Makefile）拷进 package/
#     拷贝后必须校验 Makefile，缺了直接 ::error:: 失败，不让 defconfig 静默丢弃
#
#   用法: config/diy-part1.sh <分支>
#   版本策略: 一律跟随上游默认分支 / 最新 release，不 pin commit
#============================================================================================
set -euo pipefail

BRANCH="${1:-}"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SELF_DIR}/upstream.conf"

log() { echo -e "[diy-part1] $*"; }
plugin_enabled() { [[ " ${PLUGIN_BRANCHES} " == *" $1 "* ]]; }

# 拷包并校验：copy_pkg <源目录> <package/ 下的名字>
copy_pkg() {
    local src="$1" name="$2"
    [[ -f "${src}/Makefile" ]] || { echo "::error::${src} 里没有 Makefile，不能当包拷入"; exit 1; }
    rm -rf "package/${name}"
    cp -rf "${src}" "package/${name}"
    [[ -f "package/${name}/Makefile" ]] || { echo "::error::拷贝后 package/${name}/Makefile 不存在"; exit 1; }
    log "package/${name} ✔"
}

[[ -d "package" ]] || { echo "::error::当前目录不是 OpenWrt 源码根目录"; exit 1; }

if ! plugin_enabled "${BRANCH}"; then
    log "分支 ${BRANCH} 不在 PLUGIN_BRANCHES（${PLUGIN_BRANCHES}），跳过第三方源码准备"
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

#-------------------------------------------------- Lucky（界面 + 核心）
if git clone -q --depth 1 https://github.com/sirpdboy/luci-app-lucky.git "${TMP}/lucky"; then
    copy_pkg "${TMP}/lucky/luci-app-lucky" "luci-app-lucky"
    copy_pkg "${TMP}/lucky/lucky" "lucky"
else
    echo "::error::sirpdboy/luci-app-lucky 拉取失败（plugins.conf 里开了 luci-app-lucky）"
    exit 1
fi

#-------------------------------------------------- Vantage 主题（取最新 release tag，失败退回默认分支）
VANTAGE_REPO="https://github.com/anothaDev/luci-theme-vantage.git"
VANTAGE_API="https://api.github.com/repos/anothaDev/luci-theme-vantage/releases/latest"
VANTAGE_PKGS="luci-theme-vantage luci-app-vantage luci-app-vantage-aps luci-app-vantage-traffic luci-app-vantage-updater"

vantage_tag=""
if command -v curl >/dev/null 2>&1; then
    vantage_json="$(curl -fsSL --retry 3 --max-time 30 "${VANTAGE_API}" 2>/dev/null || true)"
else
    vantage_json="$(wget -qO- --timeout=30 "${VANTAGE_API}" 2>/dev/null || true)"
fi
[ -n "${vantage_json}" ] && vantage_tag="$(printf '%s' "${vantage_json}" \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"

if [[ -n "${vantage_tag}" ]] && git clone -q --depth 1 --branch "${vantage_tag}" "${VANTAGE_REPO}" "${TMP}/vantage"; then
    log "vantage 使用最新 release: ${vantage_tag}"
elif git clone -q --depth 1 "${VANTAGE_REPO}" "${TMP}/vantage"; then
    log "vantage 取 release tag 失败，改用默认分支最新提交"
else
    echo "::error::anothaDev/luci-theme-vantage 拉取失败（plugins.conf 里开了 vantage 系列）"
    exit 1
fi
for p in ${VANTAGE_PKGS}; do
    copy_pkg "${TMP}/vantage/${p}" "${p}"
done

#-------------------------------------------------- OpenAppFilter 用户态
if git clone -q --depth 1 https://github.com/destan19/OpenAppFilter.git "${TMP}/oaf"; then
    copy_pkg "${TMP}/oaf/luci-app-oaf" "luci-app-oaf"
    copy_pkg "${TMP}/oaf/open-app-filter" "open-app-filter"
    # 本构建用上游预编译内核，kmod-oaf 编不了；去掉这条硬依赖，否则 luci-app-oaf 会被 defconfig 丢弃
    if grep -q '+kmod-oaf' "package/luci-app-oaf/Makefile"; then
        sed -i 's/+kmod-oaf[[:space:]]*//g' "package/luci-app-oaf/Makefile"
        log "已去掉 luci-app-oaf 的 +kmod-oaf 依赖"
    fi
else
    echo "::error::destan19/OpenAppFilter 拉取失败（plugins.conf 里开了 luci-app-oaf）"
    exit 1
fi

#-------------------------------------------------- UniShare 三件套
if git clone -q --depth 1 --branch main https://github.com/linkease/nas-packages-luci.git "${TMP}/nas-luci"; then
    copy_pkg "${TMP}/nas-luci/luci/luci-app-unishare" "luci-app-unishare"
else
    echo "::error::linkease/nas-packages-luci 拉取失败（plugins.conf 里开了 luci-app-unishare）"
    exit 1
fi
if git clone -q --depth 1 --branch master https://github.com/linkease/nas-packages.git "${TMP}/nas"; then
    copy_pkg "${TMP}/nas/network/services/unishare" "unishare"
    copy_pkg "${TMP}/nas/network/services/webdav2" "webdav2"
else
    echo "::error::linkease/nas-packages 拉取失败（plugins.conf 里开了 unishare/webdav2）"
    exit 1
fi

log "第三方源码准备完成"
