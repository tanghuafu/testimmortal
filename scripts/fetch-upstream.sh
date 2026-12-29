#!/bin/bash
#============================================================================================
# 拉取上游 ophub 基线（只读，落在 runner 上，不进仓库）
#   用法: bash scripts/fetch-upstream.sh <目标目录> [分支/tag/sha]
#   分支留空时用 config/upstream.conf 里的 UPSTREAM_REF，仍为空 = 默认分支最新
#============================================================================================
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(cd "${SELF_DIR}/../config" && pwd)"
# shellcheck source=/dev/null
source "${CONFIG_DIR}/upstream.conf"

DEST="${1:-/builder/ophub-upstream}"
REF_IN="${2:-${UPSTREAM_REF:-}}"

log() { echo -e "[upstream] $*"; }

command -v git >/dev/null 2>&1 || { echo "::error::缺少 git"; exit 1; }

rm -rf "${DEST}"
mkdir -p "$(dirname "${DEST}")"

log "源: ${UPSTREAM_REPO}"
if [[ -n "${REF_IN}" ]]; then
    log "锁定版本: ${REF_IN}"
    if ! git clone -q --depth 1 --branch "${REF_IN}" "${UPSTREAM_REPO}" "${DEST}" 2>/dev/null; then
        # tag/branch 不存在时按 sha 取
        log "按 tag/分支取失败，改用提交号"
        git init -q "${DEST}"
        git -C "${DEST}" remote add origin "${UPSTREAM_REPO}"
        git -C "${DEST}" fetch -q --depth 1 origin "${REF_IN}"
        git -C "${DEST}" checkout -q --detach FETCH_HEAD
    fi
else
    log "未锁版本：跟随默认分支最新"
    git clone -q --depth 1 "${UPSTREAM_REPO}" "${DEST}"
fi

UPSTREAM_SHA="$(git -C "${DEST}" rev-parse HEAD)"
UPSTREAM_DATE="$(git -C "${DEST}" log -1 --format=%cd --date=short)"
log "上游提交: ${UPSTREAM_SHA} (${UPSTREAM_DATE})"

# 打包阶段用的是 actions 下载的上游 action，提示两者是否一致
if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
        echo "UPSTREAM_SHA=${UPSTREAM_SHA}"
        echo "UPSTREAM_REF_USED=${REF_IN:-default-branch}"
    } >> "${GITHUB_ENV}"
fi
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        echo "### 上游 ophub 基线"
        echo "- 仓库: ${UPSTREAM_REPO}"
        echo "- 版本: ${REF_IN:-默认分支最新}"
        echo "- 提交: \`${UPSTREAM_SHA}\` (${UPSTREAM_DATE})"
        echo "- 打包层: workflow 中 \`uses: ophub/amlogic-s9xxx-openwrt@main\`"
    } >> "${GITHUB_STEP_SUMMARY}"
fi

# 基线里必须有的东西，缺了说明上游目录结构变了
for need in "config/immortalwrt_master/config" "config/openwrt_main/config" "action.yml"; do
    [[ -e "${DEST}/${need}" ]] || { echo "::error::上游基线缺少 ${need}，目录结构可能已变化"; exit 1; }
done
log "基线校验通过"
