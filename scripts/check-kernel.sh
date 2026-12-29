#!/bin/bash
#============================================================================================
# 打包前预检内核：确认所选内核仓库里真的有 kernel_<usage> 这个 release，并列出可用版本
#
#   上游 remake 的做法是抓 https://github.com/<repo>/releases/expanded_assets/kernel_<tag>
#   这个 HTML 页面，抓不到就把 "6.12.y" 当成版本号去下载 6.12.y.tar.gz，
#   结果 404 → 重试 10 次 × 60 秒 → 报 "Failed to download the kernel files."，
#   看起来就是"内核没找到"。这里改用 GitHub API 提前把话说清楚。
#
#   用法: bash scripts/check-kernel.sh <owner/repo> <usage> <期望版本,如 6.12.y_6.18.y> [token]
#============================================================================================
set -uo pipefail

REPO="${1:?用法: check-kernel.sh <owner/repo> <usage> [版本] [token]}"
USAGE="${2:-stable}"
KVER="${3:-}"
TOKEN="${4:-}"

log() { echo -e "[kernel] $*"; }

api="https://api.github.com/repos/${REPO}/releases?per_page=100"
hdr=(-H "Accept: application/vnd.github+json" -H "User-Agent: openwrt-kernel-check")
[[ -n "${TOKEN}" ]] && hdr+=(-H "Authorization: Bearer ${TOKEN}")

json="$(curl -fsSL --retry 2 --max-time 60 "${hdr[@]}" "${api}")" || {
    echo "::error::读取内核仓库 ${REPO} 的 release 列表失败（网络或权限问题）"; exit 1; }
[[ -z "${json}" || "${json}" == "null" ]] && { echo "::error::内核仓库 ${REPO} 没有可用的 release"; exit 1; }

command -v jq >/dev/null 2>&1 || { echo "::error::缺少 jq"; exit 1; }

tags="$(echo "${json}" | jq -r '.[].tag_name' | sort)"
log "仓库 ${REPO} 现有 tag: $(echo ${tags} | tr '\n' ' ')"
echo "${json}" | jq -r '.[] | "  \(.tag_name): " + ([.assets[]?.name | select(test("\\.tar\\.gz$"))] | join(" "))'

target="kernel_${USAGE}"
if ! echo "${tags}" | grep -qx "${target}"; then
    echo "::error::内核仓库 ${REPO} 里没有 ${target}，请把 kernel_usage 改成该仓库实际有的 tag（$(echo ${tags} | tr '\n' ' ')）"
    exit 1
fi

versions="$(echo "${json}" | jq -r --arg t "${target}" '.[] | select(.tag_name==$t) | .assets[].name | select(test("\\.tar\\.gz$"))' \
    | sed -E 's/^(deb-)?([0-9]+\.[0-9]+\.[0-9]+)\.tar\.gz/\2/' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -urV | tr '\n' ' ')"
[[ -z "${versions}" ]] && { echo "::error::${target} 里没有 <版本>.tar.gz 形式的 assets"; exit 1; }
log "${target} 可用版本: ${versions}"

# 提示：内核版本从机型库的 KERNEL_TAGS 来（auto_kernel=true 时 -k 参数不生效）
log "提醒: auto_kernel=true 时用的是机型库 KERNEL_TAGS 里的版本，-k 参数仅作展示；只有 auto_kernel=false 才按 -k 指定"

# 检查请求的每个 X.Y 系列在目标 tag 下是否存在
if [[ -n "${KVER}" ]]; then
    IFS='_' read -ra want <<<"${KVER}"
    miss=0
    for v in "${want[@]}"; do
        vp="$(echo "${v}" | awk -F '.' '{print $1"."$2}')"
        if echo " ${versions} " | grep -q " ${vp}\.[0-9]"; then
            log "请求的 ${vp}.x 有可用版本 ✔"
        else
            echo "::warning::${target} 里没有 ${vp}.x 版本，该机型的 KERNEL_TAGS 若指向 ${vp}.y 会失败"
            miss=1
        fi
    done
    [[ "${miss}" -eq 0 ]] || log "可用版本清单见上面，换机型或换内核仓库/usage"
fi
log "内核预检通过"
