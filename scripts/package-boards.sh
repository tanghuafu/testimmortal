#!/bin/bash
#============================================================================================
# 逐机型打包，坏的那个跳过，好的照常出包并上传（不再"一个报错全盘作废"）
#
#   背景：上游 remake 的 error_msg 是 exit 1，机型循环又是同一个 shell 里的 { } 组，
#   所以任何一个机型/内核报错都会让整轮打包直接退出；而那个 composite action 里
#   `sudo ./remake ...` 一旦非零退出，后面的 PACKAGED_STATUS=success 就写不进 GITHUB_ENV，
#   workflow 的 Upload 步骤（if: env.PACKAGED_STATUS == 'success'）于是被跳过 ——
#   结果就是：已经打好的镜像全废，Release 里一个都不上传。
#
#   本脚本把这件事拆开：
#     - 每个机型单独跑一次 remake（内核文件在 make-openwrt/kernel 里复用，不重复下载）
#     - 跑之前先用 check-kernel.sh 验这个机型的内核在不在，不在就跳过并记原因
#     - remake 失败也只是记一笔，继续下一个机型
#     - 每轮把 openwrt/out 里新出的镜像收进 packaged-images/，最后照常上传
#
#   用法:
#     bash scripts/package-boards.sh <rootfs 路径或通配> <机型列表> [内核仓库] [usage]
#                                   [auto_kernel] [openwrt_kernel] [IP] [boot/rootfs 大小] [builder]
#   例:
#     bash scripts/package-boards.sh "openwrt/output/*rootfs.tar.gz" \
#          "s905l3b,a311d-oes,s922x-oes-plus" tanghuafu-blip/kernel stable false 6.12.y
#============================================================================================
set -uo pipefail

ROOTFS_GLOB="${1:?用法: package-boards.sh <rootfs 路径或通配> <机型列表> [内核仓库] [usage] [auto_kernel] [内核版本] [IP] [大小] [builder]}"
BOARDS="${2:-all}"
KREPO="${3:-ophub/kernel}"
KUSAGE="${4:-stable}"
AUTO="${5:-true}"
KVER="${6:-}"
OIP="${7:-192.168.1.1}"
OSIZE="${8:-}"
BUILDER="${9:-ophub}"

UPSTREAM_REPO="${UPSTREAM_REPO:-https://github.com/ophub/amlogic-s9xxx-openwrt.git}"
UPSTREAM_REF="${UPSTREAM_REF:-}"
UP="${UPSTREAM_DIR:-${GITHUB_WORKSPACE:-$PWD}/.upstream-amlogic}"
OUT="${GITHUB_WORKSPACE:-$PWD}/packaged-images"
TOKEN="${GITHUB_TOKEN:-}"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SELF_DIR}/.." && pwd)"

log() { echo -e "[package] $*"; }
warn() { echo "::warning::$*"; }

declare -a OK_BOARDS=() FAIL_BOARDS=() SKIP_BOARDS=()

#-------------------------------------------------- 1. 找到 rootfs
mapfile -t rf_list < <(ls ${ROOTFS_GLOB} 2>/dev/null)
if [[ "${#rf_list[@]}" -eq 0 ]]; then
    echo "::error::没找到 rootfs 文件: ${ROOTFS_GLOB}"
    exit 1
fi
ROOTFS="${rf_list[0]}"
log "rootfs: ${ROOTFS} ($(du -h "${ROOTFS}" | cut -f1))"

#-------------------------------------------------- 2. 拉上游打包层（仓库里不保存）
if [[ ! -f "${UP}/remake" ]]; then
    log "拉取上游: ${UPSTREAM_REPO} → ${UP}"
    rm -rf "${UP}"
    ok=0
    clone_args=(--depth 1)
    [[ -n "${UPSTREAM_REF}" ]] && clone_args+=(--branch "${UPSTREAM_REF}")
    for try in 1 2 3; do
        if git clone "${clone_args[@]}" "${UPSTREAM_REPO}" "${UP}" >/dev/null 2>&1; then
            ok=1; break
        fi
        warn "clone 失败（第 ${try} 次），10 秒后重试"; sleep 10
    done
    [[ "${ok}" -eq 1 ]] || { echo "::error::上游仓库 clone 失败: ${UPSTREAM_REPO}"; exit 1; }
else
    log "复用已存在的上游目录: ${UP}"
fi
# ------------------------------------------------- 3. overlay 打到这份上游副本上
bash "${SELF_DIR}/patch-upstream-action.sh" "${UP}" || { echo "::error::overlay 打补丁失败"; exit 1; }

#-------------------------------------------------- 4. 准备目录
mkdir -p "${UP}/openwrt-armsr" "${UP}/openwrt/out" "${OUT}"
# 让 check-kernel.sh 直接用这份上游的机型库
export MODEL_DB="${UP}/make-openwrt/openwrt-files/common-files/etc/model_database.conf"
# remake 从 openwrt-armsr/*rootfs.tar.gz 取 rootfs
find "${UP}/openwrt-armsr" -maxdepth 1 -name '*.tar.gz' -delete 2>/dev/null || true
cp -f "${ROOTFS}" "${UP}/openwrt-armsr/"
log "rootfs 已就位: ${UP}/openwrt-armsr/$(basename "${ROOTFS}")"

#-------------------------------------------------- 5. 逐机型打包
is_group_token() {
    case "${1}" in
        all|amlogic|rockchip|allwinner|first[0-9]*|last[0-9]*|*[0-9]_[0-9]*) return 0 ;;
        *) return 1 ;;
    esac
}

collect_output() {
    local n=0 f
    for f in "${UP}/openwrt/out"/*; do
        [[ -f "${f}" ]] || continue
        cp -f "${f}" "${OUT}/" 2>/dev/null && n=$((n + 1))
    done
    echo "${n}"
}

IFS=',' read -ra BOARD_LIST <<< "${BOARDS// /}"
log "机型列表（${#BOARD_LIST[@]} 项）: ${BOARD_LIST[*]}"

for b in "${BOARD_LIST[@]}"; do
    [[ -z "${b}" ]] && continue

    # 5.1 先验这个机型的内核在不在
    if is_group_token "${b}"; then
        log "机型组 [ ${b} ]：分组内机型较多，跳过逐机型预检，直接交给 remake"
    else
        if ! bash "${SELF_DIR}/check-kernel.sh" "${KREPO}" "${KUSAGE}" "${b}" "${AUTO}" "${KVER}" "${TOKEN}"; then
            warn "跳过机型 [ ${b} ]：内核不可用（详见上面 [kernel] 输出）"
            SKIP_BOARDS+=("${b}（内核不可用）")
            continue
        fi
    fi

    # 5.2 跑 remake，失败只记账不中断
    make_args=(-b "${b}" -r "${KREPO}" -u "${KUSAGE}" -p "${OIP}")
    [[ -n "${KVER}"  ]] && make_args+=(-k "${KVER}")
    [[ -n "${AUTO}"  ]] && make_args+=(-a "${AUTO}")
    [[ -n "${OSIZE}" ]] && make_args+=(-s "${OSIZE}")
    [[ -n "${BUILDER}" ]] && make_args+=(-n "${BUILDER}")

    log "===== 机型 ${b}: sudo ./remake ${make_args[*]}"
    ( cd "${UP}" && sudo ./remake "${make_args[@]}" )
    rc=$?
    got="$(collect_output)"
    if [[ "${rc}" -eq 0 ]]; then
        log "机型 ${b} 打包成功（本轮收集 ${got} 个文件）"
        OK_BOARDS+=("${b}")
    else
        warn "机型 ${b} 打包失败（remake 退出码 ${rc}），已产出的 ${got} 个文件仍会保留并上传"
        FAIL_BOARDS+=("${b}（remake 退出码 ${rc}）")
    fi
done

#-------------------------------------------------- 6. 汇总
shopt -s nullglob
img_count=0
for f in "${OUT}"/*; do
    [[ "${f}" == *.img.gz || "${f}" == *.img ]] && img_count=$((img_count + 1))
done
shopt -u nullglob

log "产出目录: ${OUT}"
ls -lh "${OUT}" 2>/dev/null || true
log "成功机型(${#OK_BOARDS[@]}): ${OK_BOARDS[*]:-无}"
log "失败机型(${#FAIL_BOARDS[@]}): ${FAIL_BOARDS[*]:-无}"
log "跳过机型(${#SKIP_BOARDS[@]}): ${SKIP_BOARDS[*]:-无}"
log "镜像文件数: ${img_count}"

{
    echo "PACKAGED_OUTPUTPATH=${OUT}"
    echo "PACKAGE_OK=${img_count}"
    echo "PACKAGE_FAILED=${#FAIL_BOARDS[@]}"
} >> "${GITHUB_ENV:-/dev/null}"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        echo "## 打包结果"
        echo ""
        echo "| 项 | 内容 |"
        echo "|---|---|"
        echo "| 成功机型 | ${OK_BOARDS[*]:-无} |"
        echo "| 失败机型 | ${FAIL_BOARDS[*]:-无} |"
        echo "| 跳过机型 | ${SKIP_BOARDS[*]:-无} |"
        echo "| 产出镜像数 | ${img_count} |"
    } >> "${GITHUB_STEP_SUMMARY}"
fi

if [[ "${img_count}" -eq 0 ]]; then
    echo "::error::本轮没有产出任何镜像（成功 0 个机型），详见上面每个机型的原因"
    exit 1
fi

[[ "${#FAIL_BOARDS[@]}" -eq 0 ]] || echo "::warning::有 ${#FAIL_BOARDS[@]} 个机型失败/跳过，其余镜像已照常上传"
