#!/bin/bash
#============================================================================================
# 生成 openwrt/.config：上游 ophub 基线 + 自有 extra.conf + plugins.conf 插件层
#   用法: bash scripts/build-config.sh <分支> <上游目录> <openwrt 目录>
#   幂等：同名 KEY 先删后写，重复运行结果一致
#============================================================================================
set -euo pipefail

BRANCH="${1:?用法: build-config.sh <分支> <上游目录> <openwrt 目录>}"
UPSTREAM_DIR="${2:-/builder/ophub-upstream}"
OPENWRT_DIR="${3:-/builder/openwrt}"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$(cd "${SELF_DIR}/../config" && pwd)"
# shellcheck source=/dev/null
source "${CONFIG_DIR}/upstream.conf"

CONFIG_FILE="${OPENWRT_DIR}/.config"
BEGIN_MARK="# --- custom-layer BEGIN (由 scripts/build-config.sh 生成，勿手改) ---"
END_MARK="# --- custom-layer END ---"

log() { echo -e "[config] $*"; }

[[ -d "${OPENWRT_DIR}" ]] || { echo "::error::OpenWrt 源码目录不存在: ${OPENWRT_DIR}"; exit 1; }

#-------------------------------------------------- 1. 选基线 .config
base=""
if [[ -f "${CONFIG_DIR}/${BRANCH}/config" ]]; then
    base="${CONFIG_DIR}/${BRANCH}/config"
    log "基线: 本仓库自有 config/${BRANCH}/config"
elif [[ -f "${UPSTREAM_DIR}/config/${BRANCH}/config" ]]; then
    base="${UPSTREAM_DIR}/config/${BRANCH}/config"
    log "基线: 上游 ophub config/${BRANCH}/config"
else
    echo "::error::找不到 ${BRANCH} 的基线 config（自有与上游都没有）"
    exit 1
fi
cp -f "${base}" "${CONFIG_FILE}"
log "基线已写入 ${CONFIG_FILE}（$(wc -l < "${CONFIG_FILE}") 行）"

#-------------------------------------------------- 2. 去重工具
# drop_key <文件> <KEY>：删掉该 KEY 的已存在行（含注释掉的 not set 写法）
drop_key() {
    local file="$1" key="$2" tmp
    tmp="$(mktemp)"
    grep -v -E "^#?[[:space:]]*${key}[=[:space:]]" "${file}" > "${tmp}" || true
    mv -f "${tmp}" "${file}"
}

#-------------------------------------------------- 3. 自有额外 config
if [[ -f "${CONFIG_DIR}/extra.conf" ]]; then
    extra_count=0
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ "${line}" =~ ^[[:space:]]*$ ]] && continue
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        key="${line%%=*}"
        key="$(echo "${key}" | tr -d '[:space:]')"
        [[ -z "${key}" ]] && continue
        drop_key "${CONFIG_FILE}" "${key}"
        printf '%s\n' "${line}" >> "${CONFIG_FILE}"
        extra_count=$((extra_count + 1))
    done < "${CONFIG_DIR}/extra.conf"
    log "extra.conf: 写入 ${extra_count} 项"
fi

#-------------------------------------------------- 4. 插件层
plugin_enabled() { [[ " ${PLUGIN_BRANCHES} " == *" $1 "* ]]; }

if plugin_enabled "${BRANCH}"; then
    # 先清掉上一轮生成的段落，整段重写（幂等）
    tmp="$(mktemp)"
    awk -v b="${BEGIN_MARK}" -v e="${END_MARK}" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        skip != 1 { print }
    ' "${CONFIG_FILE}" > "${tmp}"
    mv -f "${tmp}" "${CONFIG_FILE}"

    {
        echo "${BEGIN_MARK}"
        on_count=0; off_count=0
        while IFS= read -r raw || [[ -n "${raw}" ]]; do
            line="$(echo "${raw}" | sed -e 's/[[:space:]]#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            [[ -z "${line}" ]] && continue
            [[ "${line}" =~ ^# ]] && continue
            pkg="$(echo "${line}" | awk '{print $1}')"
            state="$(echo "${line}" | awk '{print $2}')"
            [[ -z "${state}" ]] && state="y"
            case "${state}" in
                y|Y)      echo "CONFIG_PACKAGE_${pkg}=y"; on_count=$((on_count + 1)) ;;
                "y?"|"Y?") echo "CONFIG_PACKAGE_${pkg}=y"; on_count=$((on_count + 1)) ;;
                n|N)      echo "# CONFIG_PACKAGE_${pkg} is not set"; off_count=$((off_count + 1)) ;;
                *)        echo "::warning::plugins.conf 里 ${pkg} 的状态无法识别: ${state}" ;;
            esac
        done < "${CONFIG_DIR}/plugins.conf"
        echo "${END_MARK}"
    } > "${SELF_DIR}/.plugins.block"
    log "plugins.conf: 启用 ${on_count} 项，关闭 ${off_count} 项"

    # 先删同名 KEY 的旧行，再追加整段（顺序：先删后加，保证只剩一段）
    while IFS= read -r raw || [[ -n "${raw}" ]]; do
        pkg="$(echo "${raw}" | sed -nE 's/^CONFIG_PACKAGE_([^=]+)=.*/\1/p')"
        [[ -n "${pkg}" ]] && drop_key "${CONFIG_FILE}" "CONFIG_PACKAGE_${pkg}"
    done < "${SELF_DIR}/.plugins.block"
    cat "${SELF_DIR}/.plugins.block" >> "${CONFIG_FILE}"
    rm -f "${SELF_DIR}/.plugins.block"
else
    log "分支 ${BRANCH} 不在 PLUGIN_BRANCHES（${PLUGIN_BRANCHES}），插件层跳过"
fi

log "最终 .config: $(wc -l < "${CONFIG_FILE}") 行"
