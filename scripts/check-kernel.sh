#!/bin/bash
#============================================================================================
# 打包前预检：按"机型 → 内核 tag → 内核版本 → 资产是否存在"整条链路先验一遍。
#
#   上游 remake 取内核的顺序是：
#     1) 机型库 KERNEL_TAGS 列写 <tag>/<版本>            (第 9 列)
#     2) -u <usage> 只把开头的 stable 换成 usage，rk35xx/rk3588 前缀不换
#     3) auto_kernel=true 时 -k 完全不生效，版本由机型库决定
#     4) 抓 https://github.com/<repo>/releases/expanded_assets/kernel_<tag> 找最新版
#        抓不到就把 "6.12.y" 当版本号去下 6.12.y.tar.gz → 404 → 重试 10×60s
#        → 报 "Failed to download the kernel files."
#   所以"内核没找到"通常有两个根因：usage 与机型库的 tag 对不上，或该 tag 里没这个版本。
#   本脚本用 GitHub API 把这两件事在打包前一次说清，省掉 10 分钟白等。
#
#   用法:
#     bash scripts/check-kernel.sh <kernel_repo> <kernel_usage> <board|all> [auto_kernel] [openwrt_kernel] [token]
#   例:
#     bash scripts/check-kernel.sh tanghuafu/testkerl beta s905x3 true "" "$GITHUB_TOKEN"
#     bash scripts/check-kernel.sh tanghuafu-blip/kernel stable all false 6.12.y
#
#   机型库位置优先 $MODEL_DB，其次 $UPSTREAM_DIR，最后在 runner 上自动找。
#============================================================================================
set -uo pipefail

REPO="${1:?用法: check-kernel.sh <owner/repo> <usage> <board|all> [auto_kernel] [openwrt_kernel] [token]}"
USAGE="${2:-stable}"
BOARDS="${3:-all}"
AUTO="${4:-true}"
KVER="${5:-}"
TOKEN="${6:-${GITHUB_TOKEN:-}}"

# -u 的取值允许带 kernel_ 前缀
USAGE="${USAGE#kernel_}"

log() { echo -e "[kernel] $*"; }
warn() { echo "::warning::$*"; }
die() { echo "::error::$*"; exit 1; }

command -v jq >/dev/null 2>&1 || die "runner 上缺少 jq"

# ---------------------------------------------------------------- 1. 找机型库
find_model_db() {
    local c
    for c in "${MODEL_DB:-}" \
             "${UPSTREAM_DIR:-/nonexistent}/make-openwrt/openwrt-files/common-files/etc/model_database.conf" \
             "${GITHUB_WORKSPACE:-/nonexistent}/../ophub-upstream/make-openwrt/openwrt-files/common-files/etc/model_database.conf"; do
        [[ -n "${c}" && -f "${c}" ]] && { echo "${c}"; return 0; }
    done
    c="$(find "${RUNNER_WORKSPACE:-${GITHUB_WORKSPACE:-.}}/.." -maxdepth 8 -name model_database.conf -path '*make-openwrt*' 2>/dev/null | head -n 1)"
    [[ -n "${c}" ]] && { echo "${c}"; return 0; }
    return 1
}

MODEL_FILE="$(find_model_db || true)"

# ---------------------------------------------------------------- 2. 机型 → KERNEL_TAGS
declare -a TAGS_ALL=() BOARDS_HIT=()
if [[ -z "${MODEL_FILE}" ]]; then
    warn "没找到 model_database.conf，跳过「机型 → KERNEL_TAGS」这一段，只检查 usage 是否可用"
else
    log "机型库: ${MODEL_FILE}"
    mapfile -t HIT < <(
        awk -F':' -v want="${BOARDS// /}" '
            function trim(s) { gsub(/^[[:space:]]+/, "", s); gsub(/[[:space:]]+$/, "", s); return s }
            # ID 列不只数字：amlogic 是 101，rockchip 是 r306，allwinner 是 w209
            /^[[:space:]]*[A-Za-z]*[0-9]+[[:space:]]*:/ {
                if (NF < 15) next;
                tags = trim($9); plat = trim($10); board = trim($14); build = trim($15);
                if (tags == "" || board == "") next;
                n = split(want, arr, /[_,]/);
                hit = 0;
                for (i = 1; i <= n; i++) {
                    w = arr[i];
                    if (w == "") continue;
                    if (w == "all" && build == "yes") hit = 1;
                    else if ((w == "amlogic" || w == "rockchip" || w == "allwinner") && plat == w && build == "yes") hit = 1;
                    else if (w == board) hit = 1;
                }
                if (hit) print board "|" plat "|" tags;
            }' "${MODEL_FILE}"
    )
    if [[ "${#HIT[@]}" -eq 0 ]]; then
        die "机型 [ ${BOARDS} ] 在上游机型库里找不到，请核对拼写（openwrt_board 必须是机型库第 14 列的板名，如 s905x3 / a311d-oes）"
    fi

    # 逐机型打印，并收集唯一 tag
    _seen=""
    for row in "${HIT[@]}"; do
        b="${row%%|*}"; rest="${row#*|}"; p="${rest%%|*}"; t="${rest##*|}"
        log "机型 ${b} (${p}) → KERNEL_TAGS ${t}"
        case " ${_seen} " in *" ${t} "*) ;; *) _seen="${_seen} ${t}"; TAGS_ALL+=("${t}") ;; esac
    done
fi

# ---------------------------------------------------------------- 3. tag → (key, 版本列表)
substitution_note() {
    local t="${1#stable/}"
    [[ "${t}" == "${1}" ]] && log "注意: KERNEL_TAGS [ ${1} ] 不是 stable 开头，-u ${USAGE} 对它不起作用"
}

declare -A NEED         # key -> "版本..."
declare -a KEYS=()
if [[ "${#TAGS_ALL[@]}" -eq 0 ]]; then
    # 没机型库时按常见默认值推一遍，仅作提示
    TAGS_ALL=("stable/all")
    warn "按 stable/all 的默认值继续检查（结果仅供参考）"
fi

for tag in "${TAGS_ALL[@]}"; do
    item="${tag}"
    if [[ "${item}" == "stable/"* && -n "${USAGE}" ]]; then
        substitution_note "${item}"
        item="${USAGE}/${item#stable/}"
    else
        substitution_note "${tag}"
    fi
    key="${item%%/*}"; val="${item#*/}"

    case "${val}" in
        all)
            case "${key}" in
                stable|flippy|beta) vals="6.12.y 6.18.y" ;;
                rk3588|rk35xx)      vals="6.1.y 6.12.y" ;;
                *)                  warn "机型库里有未知的 tag 前缀 [ ${key} ]，请确认 kernel_${key} 这个 release 存在"; vals="" ;;
            esac
            ;;
        6.x.y) vals="6.1.y 6.6.y 6.12.y 6.18.y" ;;
        5.x.y) vals="5.10.y 5.15.y" ;;
        *)     vals="${val//_/ }" ;;
    esac

    if [[ "${AUTO}" != "true" && "${AUTO}" != "yes" ]]; then
        if [[ -z "${KVER}" ]]; then
            die "auto_kernel=false 但没给 openwrt_kernel（-k），上游会报 Please use the -k parameter to specify the kernel version."
        fi
        vals="${KVER//_/ }"
        log "auto_kernel=false → 忽略机型库版本，统一用 openwrt_kernel [ ${KVER} ]"
    fi

    [[ -n "${vals}" && "${vals}" != "${NEED[${key}]:-}" ]] || continue
    if [[ -z "${NEED[${key}]:-}" ]]; then
        NEED[${key}]="${vals}"; KEYS+=("${key}")
    else
        NEED[${key}]="${NEED[${key}]} ${vals}"
    fi
done

log "需要的内核组: $(for k in "${KEYS[@]}"; do echo -n "kernel_${k}( ${NEED[${k}]} ) "; done)"

# ---------------------------------------------------------------- 4. 逐组查资产
hdr=(-H "Accept: application/vnd.github+json" -H "User-Agent: openwrt-kernel-check")
[[ -n "${TOKEN}" ]] && hdr+=(-H "Authorization: Bearer ${TOKEN}")

# 资产存在还不够：remake 会在解包后的目录里找 boot-<版本>*.tar.gz / dtb-<平台>-<版本>*.tar.gz，
# 如果包内文件名里的版本号和资产名不一样（例如资产叫 6.12.174.tar.gz，里面却是 6.1.174 的文件），
# remake 会跑完前面几步再报 "Missing kernel files for [ 6.12.174 ]"。这里只拉包的前 500KB 看文件名。
list_assets() {   # $1=key，打印该 release 的全部资产名（每行一个）；取不到返回 1
    local key="$1" html names
    html="$(curl -fsSL --retry 2 --max-time 60 -H "User-Agent: Mozilla/5.0" \
        "https://github.com/${REPO}/releases/expanded_assets/kernel_${key}" 2>/dev/null || true)"
    names="$(echo "${html}" | grep -oE '/releases/download/[^"?]+' | sed 's|.*/||' | sort -u)"
    if [[ -z "${names}" && -n "${TOKEN}" ]]; then
        names="$(curl -fsSL --retry 2 --max-time 60 "${hdr[@]}" \
            "https://api.github.com/repos/${REPO}/releases/tags/kernel_${key}" 2>/dev/null \
            | jq -r '[.assets[]? | .name] | .[]' 2>/dev/null || true)"
    fi
    [[ -n "${names}" ]] || return 1
    echo "${names}"
}

probe_asset() {   # $1=key $2=ver；返回 1 表示资产名与包内文件名明显不一致
    local key="${1}" ver="${2}" url part files
    [[ "${KERNEL_PROBE:-1}" == "0" ]] && return 0
    url="https://github.com/${REPO}/releases/download/kernel_${key}/${ver}.tar.gz"
    # tar 读截断的流会报错，忽略；只看已经列出来的前几条
    part="$(curl -fsSL -m 180 -r 0-800000 "${url}" 2>/dev/null | tar -tz 2>/dev/null | head -n 40 || true)"
    # 先去掉包里那层以版本命名的顶层目录（例如 "6.12.174/"）再比文件名，
    # 否则 "6.12.174/dtb-rockchip-6.1.174-...tar.gz" 会因为路径前缀命中 6.12.174 而误判为一致。
    files="$(echo "${part}" | sed 's|^[^/]*/||' | grep -E '(^|/)(boot|dtb|modules)-' || true)"
    if [[ -z "${files}" ]]; then
        log "  (没探到包内文件名，跳过这项检查)"
        return 0
    fi
    if echo "${files}" | grep -Fq -- "-${ver}"; then
        log "  ✔ 包内文件名与资产名一致: $(echo "${files}" | head -n 1)"
        return 0
    fi
    warn "资产 ${ver}.tar.gz 里前几个文件名不含 ${ver}:"
    echo "${files}" | sed 's/^/      /'
    return 1
}

FAILED=0
REPORT=()
for key in "${KEYS[@]}"; do
    # 资产列表优先走 GitHub 网页的 expanded_assets 接口（和 remake 用的同一招）：
    # 不需要 token、也不吃 API 每分钟 60 次的匿名限额（共享 runner 上经常已经被打满，
    # 打满时会误报"没有这个 release"，于是所有机型都被判"内核不可用"而跳过）。
    if ! names="$(list_assets "${key}")"; then
        FAILED=1
        REPORT+=("kernel_${key}: 仓库 ${REPO} 里没有这个 release（或取资产列表失败）")
        continue
    fi

    for v in ${NEED[${key}]}; do
        if [[ "${v}" == *.y ]]; then
            vp="$(echo "${v}" | awk -F'.' '{print $1"."$2}')"
            got="$(echo "${names}" | grep -E "^${vp//./\\.}\.[0-9]+\.tar\.gz$" | sort -urV | head -n 1)"
            if [[ -z "${got}" ]]; then
                FAILED=1
                REPORT+=("kernel_${key} 里没有 ${vp}.x 系列（机型库要 ${v}）")
                continue
            fi
            ver="${got%.tar.gz}"
        else
            ver="${v}"
            if ! echo "${names}" | grep -qx "${ver}.tar.gz"; then
                FAILED=1
                REPORT+=("kernel_${key} 里没有 ${ver}.tar.gz")
                continue
            fi
        fi
        log "✔ kernel_${key} / ${ver} → ${REPO}/releases/download/kernel_${key}/${ver}.tar.gz"
        if ! probe_asset "${key}" "${ver}"; then
            FAILED=1
            REPORT+=("kernel_${key} / ${ver}.tar.gz 的包内文件名不含 ${ver}：资产名与内容对不上，remake 会报 Missing kernel files for [ ${ver} ]")
        fi
    done

    log "kernel_${key} 现有版本: $(echo "${names}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz$' | sed 's/\.tar\.gz$//' | sort -urV | tr '\n' ' ')"
done

if [[ "${FAILED}" -ne 0 ]]; then
    echo "--------------------------------------------------------------"
    for line in "${REPORT[@]}"; do echo "  ✘ ${line}"; done
    echo "--------------------------------------------------------------"
    die "内核预检未通过。改法（按顺序试）：
  1) 换内核仓库：把 kernel_repo 换成有该 tag 的仓库（tanghuafu/testkerl 有 kernel_beta/kernel_rk35xx；tanghuafu-blip/kernel 有 kernel_stable/kernel_rk35xx；ophub/kernel 最全）
  2) 换 kernel_usage：stable / beta / flippy（只影响 stable 开头的机型，rk35xx、rk3588 不受影响）
  3) 换机型：该机型机型库要求的版本族在目标仓库没有时，换一个版本族对得上的机型
  4) 若提示「包内文件名不含 <版本>」：那个内核包本身有问题（编译时的 kernel_source 与 kernel_version 不匹配，
     例如源码选 ophub/linux-6.1.y-rockchip、版本却选 6.12.y，打出来的包名是 6.12.174、里面的文件还是 6.1.174）。
     删掉这个资产重新按对得上的源码+版本编译，或直接换仓库（ophub/kernel 的 rk35xx 现成可用：6.12.81 / 6.1.174）
  想跳过这项包内探测，可在步骤里加 env: KERNEL_PROBE=0"
fi

log "内核预检通过 ✔（机型 ${BOARDS} / 仓库 ${REPO} / usage ${USAGE}）"
