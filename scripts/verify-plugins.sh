#!/bin/bash
#============================================================================================
# make defconfig 之后校验：plugins.conf 里标了 y 的包是不是真的进了 .config
#   被 defconfig 静默丢弃（依赖不满足 / 包名不存在 / 架构不支持）时直接失败，
#   避免抱着“我明明开了”的错觉去刷机
#   用法: bash scripts/verify-plugins.sh <分支> <openwrt 目录>
#============================================================================================
set -uo pipefail

BRANCH="${1:-}"
OPENWRT_DIR="${2:-/builder/openwrt}"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(cd "${SELF_DIR}/../config" && pwd)"
# shellcheck source=/dev/null
source "${CONFIG_DIR}/upstream.conf"

CFG="${OPENWRT_DIR}/.config"
[[ -f "${CFG}" ]] || { echo "::error::找不到 ${CFG}"; exit 1; }

plugin_enabled() { [[ " ${PLUGIN_BRANCHES} " == *" $1 "* ]]; }
if ! plugin_enabled "${BRANCH}"; then
    echo "[verify] 分支 ${BRANCH} 不用插件层，跳过校验"
    exit 0
fi

missing_required=()
missing_optional=()
ok_list=()

while IFS= read -r raw || [[ -n "${raw}" ]]; do
    line="$(echo "${raw}" | sed -e 's/[[:space:]]#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "${line}" || "${line:0:1}" == "#" ]] && continue
    pkg="$(echo "${line}" | awk '{print $1}')"
    state="$(echo "${line}" | awk '{print $2}')"
    [[ -z "${state}" ]] && state="y"
    case "${state}" in
        y|Y)
            if grep -q "^CONFIG_PACKAGE_${pkg}=y" "${CFG}"; then ok_list+=("${pkg}"); else missing_required+=("${pkg}"); fi ;;
        y\?|Y\?)
            if grep -q "^CONFIG_PACKAGE_${pkg}=y" "${CFG}"; then ok_list+=("${pkg}"); else missing_optional+=("${pkg}"); fi ;;
        *) : ;;
    esac
done < "${CONFIG_DIR}/plugins.conf"

echo "[verify] 已编入 ${#ok_list[@]} 个包: ${ok_list[*]:-无}"

if [[ ${#missing_optional[@]} -gt 0 ]]; then
    for p in "${missing_optional[@]}"; do
        echo "::warning::可选包 ${p} 被 defconfig 丢弃（不影响编译）"
    done
fi

if [[ ${#missing_required[@]} -gt 0 ]]; then
    echo "::error::以下包被 defconfig 丢弃，plugins.conf 与源码/依赖不匹配："
    for p in "${missing_required[@]}"; do
        echo "  - ${p}"
    done
    # 给出可查线索
    echo "排查方向: package/ 下是否有 ${missing_required[0]} 的 Makefile；feeds 里是否 install 成功；依赖是否含 kmod-*（本构建内核预编译，编不了）"
    exit 1
fi

echo "[verify] 插件校验通过"
