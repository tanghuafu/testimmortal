#!/bin/bash
#============================================================================================
# 把 overlay/ 里的补丁叠加到上游打包层（runner 上的 ophub action 副本）
#
#   上游在 workflow 里以 composite action 形式被调用：
#       uses: ophub/amlogic-s9xxx-openwrt@main
#   runner 会把它下载到 _actions/ophub/amlogic-s9xxx-openwrt/<ref>/，action 内部
#   `cd ${{ github.action_path }}` 之后就用这个目录里的 make-openwrt 打包。
#   所以：把 overlay/ 里同相对路径的文件拷进去 = 给上游打包层打补丁，
#   本仓库依然不需要保存上游代码。
#
#   overlay/ 目录结构与上游仓库保持一致，例如：
#       overlay/make-openwrt/openwrt-files/common-files/etc/model_database.conf
#       overlay/make-openwrt/openwrt-files/different-files/<board>/rootfs/...
#
#   用法: bash scripts/patch-upstream-action.sh [上游目录]
#     不给参数时自动去 _actions/ 里找（uses: 调用时用）
#     给了参数就把 overlay 打到那个目录上（scripts/package-boards.sh 自己 clone 的那份）
#   幂等：每次都是覆盖拷贝，重复运行结果一致
#============================================================================================

set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SELF_DIR}/.." && pwd)"
OVERLAY_DIR="${REPO_DIR}/overlay"
TARGET_DIR="${1:-}"

log() { echo -e "[overlay] $*"; }

#-------------------------------------------------- 1. overlay 里除了说明文件以外没有东西就跳过
mapfile -t overlay_files < <(find "${OVERLAY_DIR}" -type f ! -name 'README.md' ! -name '.gitkeep' 2>/dev/null | sort)
if [[ ${#overlay_files[@]} -eq 0 ]]; then
    log "overlay/ 为空，保持上游原样（不打补丁）"
    exit 0
fi

#-------------------------------------------------- 2. 定位上游 action 目录
find_action_dir() {
    local base cand
    for base in "/home/runner/work/_actions" "${RUNNER_WORKSPACE:-}/_actions" "${GITHUB_WORKSPACE:-${PWD}}/../_actions"; do
        [[ -n "${base}" && -d "${base}" ]] || continue
        cand="$(find "${base}" -maxdepth 4 -type d -path '*ophub/amlogic-s9xxx-openwrt*' -name 'make-openwrt' -printf '%h\n' 2>/dev/null | head -n 1)"
        [[ -n "${cand}" && -f "${cand}/action.yml" ]] && { echo "${cand}"; return 0; }
    done
    # 兜底：任意位置找带 Make OpenWrt 的 action.yml
    cand="$(grep -rl --include=action.yml 'Make OpenWrt' "/home/runner/work/_actions" 2>/dev/null | head -n 1)"
    [[ -n "${cand}" ]] && { dirname "${cand}"; return 0; }
    return 1
}

if [[ -n "${TARGET_DIR}" ]]; then
    ACTION_DIR="${TARGET_DIR}"
    [[ -f "${ACTION_DIR}/action.yml" || -f "${ACTION_DIR}/remake" ]] || {
        echo "::error::指定的上游目录不像 ophub 打包层（没有 action.yml / remake）: ${ACTION_DIR}"; exit 1; }
else
    ACTION_DIR="$(find_action_dir || true)"
    if [[ -z "${ACTION_DIR}" ]]; then
        echo "::error::找不到上游 ophub action 目录，无法打 overlay 补丁（workflow 里 uses: ophub/amlogic-s9xxx-openwrt@... 是否存在？）"
        exit 1
    fi
fi
log "上游目录: ${ACTION_DIR}"

#-------------------------------------------------- 3. 逐个文件覆盖 + 校验
failed=0
for f in "${overlay_files[@]}"; do
    rel="${f#${OVERLAY_DIR}/}"
    dest="${ACTION_DIR}/${rel}"
    if [[ ! -e "${dest}" ]]; then
        echo "::error::overlay 文件在上游不存在，相对路径可能已变: ${rel}"
        failed=1
        continue
    fi
    cp -f "${f}" "${dest}"
    log "已覆盖 ${rel}  sha256=$(sha256sum "${dest}" | cut -c1-12)"
done

[[ "${failed}" -eq 0 ]] || exit 1
log "overlay 打补丁完成（${#overlay_files[@]} 个文件）"
