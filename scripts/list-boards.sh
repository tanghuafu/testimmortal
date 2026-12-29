#!/bin/bash
#============================================================================================
# 把机型写法展开成具体机型清单（每个一行），并按「本次选的内核 tag」过滤。
#
#   为什么需要它：上游 remake 拿着一句 `-b all` 会自己去机型库展开，但它不会因为你选了
#   kernel_usage=beta 就把「只用 rk35xx 内核」的机型排除掉 —— 于是那些机型的
#   kernel_rk35xx 一旦下载失败，整轮打包（含已经打好的镜像）全废。
#   这里先把机型列表展开并过滤，再逐个机型单独打包，就能做到
#   「选了一个 tag 就只编那几个包」。
#
#   展开规则与 remake 完全一致：
#     all                              → 机型库里 build=yes 的全部机型
#     amlogic / rockchip / allwinner   → 该平台全部机型
#     rockchip50 / amlogic50_100       → 该平台前 50 个 / 第 50~100 个（sort -u 顺序）
#     first50 / last50                 → 全部机型的前 50 / 后 50
#     range50_100                      → 全部机型第 50~100 个
#     s905l3b,a311d-oes                → 逗号分隔的机型名
#     s905l3b_wxy-oect                 → 下划线分隔的机型名
#
#   过滤规则（remake 第 730 行）：机型库第 9 列 <tag>/<版本> 里的 tag 若写成 stable，
#   实际会被替换成本次 kernel_usage；其它 tag（rk35xx / rk3588）原样使用。
#   所以「实际使用的 tag」= (tag == stable ? usage : tag)。
#   给了 usage 时，只保留「实际使用的 tag == usage」的机型。
#
#   用法:
#     bash scripts/list-boards.sh "<机型写法>" [usage|-]
#   例:
#     bash scripts/list-boards.sh all beta          # 只要 stable→beta 那批机型
#     bash scripts/list-boards.sh all -             # 不做 tag 过滤
#     bash scripts/list-boards.sh all rk35xx        # 只要 rk35xx 那批机型
#============================================================================================
set -uo pipefail

TOKENS="${1:?用法: list-boards.sh \"<all|amlogic|rockchip|first50|机型,机型>\" [usage|-]}"
USAGE="${2:--}"
[[ "${USAGE}" == "kernel_"* ]] && USAGE="${USAGE#kernel_}"
[[ "${USAGE}" == "none" ]] && USAGE="-"

log() { echo -e "[boards] $*" >&2; }
warn() { echo "::warning::$*" >&2; }

# ---------------------------------------------------------------- 找机型库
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
[[ -n "${MODEL_FILE}" ]] || { warn "没找到 model_database.conf，只能原样输出机型写法（不做展开/过滤）"; echo "${TOKENS//,/$'\n'}"; exit 0; }

# 输出 "机型|平台|build|tag"（第 14 / 10 / 15 / 9 列）
# 注意：ID 列不只数字（amlogic=101 这类纯数字，rockchip=r306、allwinner=w209 带字母），
# 用 ^[0-9]+: 匹配会漏掉全部 rockchip / allwinner 机型。
mapfile -t ROWS < <(
    awk -F':' '
        function trim(s) { gsub(/^[[:space:]]+/, "", s); gsub(/[[:space:]]+$/, "", s); return s }
        /^[[:space:]]*[A-Za-z]*[0-9]+[[:space:]]*:/ {
            if (NF < 15) next;
            board = trim($14); tags = trim($9); plat = trim($10); build = trim($15);
            if (board == "" || tags == "") next;
            print board "|" plat "|" build "|" tags
        }' "${MODEL_FILE}"
)
[[ "${#ROWS[@]}" -gt 0 ]] || { warn "机型库是空的: ${MODEL_FILE}"; exit 1; }

# ---------------------------------------------------------------- 工具函数
# 这一行机型实际会用哪个 tag
row_key() {           # $1="机型|平台|build|tag"
    local tags="${1##*|}" key
    key="${tags%%/*}"
    [[ "${key}" == "stable" ]] && key="${USAGE_OK}"
    echo "${key}"
}

# 按 tag 过滤（USAGE=- 时不过滤）
#   usage = stable/flippy/beta：只留「机型库 tag 是 stable（会被替换成该 usage）」的机型，
#                              也就是不会去碰 rk35xx / rk3588 / s905x4 这些专用内核的机型。
#   usage = rk35xx/rk3588/s905x4：只留机型库 tag 就是它的机型（rockchip 那批）。
keep_row() {
    [[ "${USAGE}" == "-" ]] && return 0
    local tag
    tag="$(row_tags "${1}")"
    tag="${tag%%/*}"
    case "${USAGE}" in
        stable|flippy|beta) [[ "${tag}" == "stable" || "${tag}" == "${USAGE}" ]] ;;
        *)                  [[ "${tag}" == "${USAGE}" ]] ;;
    esac
}

board_of() { echo "${1%%|*}"; }
plat_of()  { local r="${1#*|}"; echo "${r%%|*}"; }
build_of() { local r="${1#*|}"; r="${r#*|}"; echo "${r%%|*}"; }

USAGE_OK="${USAGE}"

# 机型名 → "平台|build|tags" 索引（同一机型重复出现时取第一条）
declare -A ROW_OF=()
for r in "${ROWS[@]}"; do
    _b="${r%%|*}"
    [[ -n "${ROW_OF[${_b}]:-}" ]] || ROW_OF[${_b}]="${r#*|}"
done
unset _b

row_plat()  { local v="$1"; echo "${v%%|*}"; }
row_build() { local v="$1"; v="${v#*|}"; echo "${v%%|*}"; }
row_tags()  { local v="$1"; echo "${v##*|}"; }
row_key()   { local k; k="$(row_tags "$1")"; k="${k%%/*}"; [[ "${k}" == "stable" ]] && k="${USAGE_OK}"; echo "${k}"; }

# 按 tag 过滤（USAGE=- 时不过滤）
#   usage = stable/flippy/beta：只留「机型库 tag 是 stable（会被替换成该 usage）」的机型，
#                              也就是不会去碰 rk35xx / rk3588 / s905x4 这些专用内核的机型。
#   usage = rk35xx/rk3588/s905x4：只留机型库 tag 就是它的机型（rockchip 那批）。
keep_row() {
    [[ "${USAGE}" == "-" ]] && return 0
    local tag
    tag="$(row_tags "${1}")"
    tag="${tag%%/*}"
    case "${USAGE}" in
        stable|flippy|beta) [[ "${tag}" == "stable" || "${tag}" == "${USAGE}" ]] ;;
        *)                  [[ "${tag}" == "${USAGE}" ]] ;;
    esac
}

# 机型名 → 行（找不到返回空），走索引，O(1)
tag_of_board() { [[ -n "${ROW_OF[$1]:-}" ]] && { echo "${ROW_OF[$1]}"; return 0; }; return 1; }

board_of() { echo "${1%%|*}"; }
plat_of()  { local r="${1#*|}"; echo "${r%%|*}"; }
build_of() { local r="${1#*|}"; r="${r#*|}"; echo "${r%%|*}"; }

# build=yes 的全部机型（remake 用 sort -u 顺序）
mapfile -t ALL_BOARDS < <(
    for r in "${ROWS[@]}"; do [[ "$(build_of "${r}")" == "yes" ]] && board_of "${r}"; done | sort -u
)

# ---------------------------------------------------------------- 展开
declare -a PICK=()
declare -a DROPPED=()
declare -A SEEN=()

emit() {   # $1=机型名 $2=来源行"平台|build|tags"（可为空）
    local b="$1"
    local row="$2"
    [[ -n "${SEEN[${b}]:-}" ]] && return 0
    SEEN[${b}]=1
    if [[ -n "${row}" ]] && ! keep_row "${row}"; then
        DROPPED+=("${b}（机型库 tag=$(row_tags "${row}")）")
        return 0
    fi
    PICK+=("${b}")
}

slice_arr() {   # $1=start $2=count，打印切片
    local start="$1"
    local count="$2"
    local i
    for ((i = start; i < start + count && i < ${#ALL_BOARDS[@]}; i++)); do
        echo "${ALL_BOARDS[i]}"
    done
}

expand_token() {
    local t="$1"
    local b
    case "${t}" in
        all)
            for b in "${ALL_BOARDS[@]}"; do emit "${b}" "$(tag_of_board "${b}" || true)"; done
            ;;
        first[0-9]*|last[0-9]*)
            local n
            if [[ "${t}" == last* ]]; then
                n="${t#last}"
                local start
                start=$(( ${#ALL_BOARDS[@]} - n ))
                ((start < 0)) && start=0
                for b in $(slice_arr "${start}" "${n}"); do emit "${b}" "$(tag_of_board "${b}" || true)"; done
            else
                n="${t#first}"
                for b in $(slice_arr 0 "${n}"); do emit "${b}" "$(tag_of_board "${b}" || true)"; done
            fi
            ;;
        range[0-9]*_[0-9]*)
            local s
            local e
            s="${t#range}"
            e="${s#*_}"
            s="${s%%_*}"
            for b in $(slice_arr "${s}" "$((e - s))"); do emit "${b}" "$(tag_of_board "${b}" || true)"; done
            ;;
        amlogic[0-9]*|rockchip[0-9]*|allwinner[0-9]*)
            local plat
            local rng
            plat="${t%%[0-9]*}"
            rng="${t#"${plat}"}"
            local -a plats=()
            local r
            for r in "${ROWS[@]}"; do
                [[ "$(build_of "${r}")" == "yes" && "$(plat_of "${r}")" == "${plat}" ]] && plats+=("$(board_of "${r}")")
            done
            mapfile -t plats < <(for p in "${plats[@]}"; do echo "${p}"; done | sort -u)
            if [[ "${rng}" =~ ^([0-9]+)_([0-9]+)$ ]]; then
                local from="${BASH_REMATCH[1]}"
                local to="${BASH_REMATCH[2]}"
                for b in "${plats[@]:from:$((to - from))}"; do emit "${b}" "$(tag_of_board "${b}" || true)"; done
            else
                for b in "${plats[@]:0:${rng}}"; do emit "${b}" "$(tag_of_board "${b}" || true)"; done
            fi
            ;;
        amlogic|rockchip|allwinner)
            local r
            for r in "${ROWS[@]}"; do
                [[ "$(build_of "${r}")" == "yes" && "$(plat_of "${r}")" == "${t}" ]] && emit "$(board_of "${r}")" "${r#*|}"
            done
            ;;
        *)
            local row
            if row="$(tag_of_board "${t}")"; then
                emit "${t}" "${row}"
            else
                warn "机型 [ ${t} ] 不在机型库里，原样保留（打包时会由 remake 报错）"
                emit "${t}" ""
            fi
            ;;
    esac
}

# 逗号分组 → 每组先看是不是分组写法，否则按下划线拆机型
# 注意：不要用 GROUPS 作变量名 —— bash 把它当特殊数组（组 ID 列表），
# 在 bash 5.1+ 里赋值会被静默拒绝，read -ra GROUPS 永远拿到 [0]="<GID>"。
IFS=',' read -ra _GROUPS_TOKENS <<< "${TOKENS// /}"
for g in "${_GROUPS_TOKENS[@]}"; do
    [[ -z "${g}" ]] && continue
    case "${g}" in
        all|first[0-9]*|last[0-9]*|range[0-9]*_[0-9]*|amlogic|rockchip|allwinner|amlogic[0-9]*|rockchip[0-9]*|allwinner[0-9]*)
            expand_token "${g}"
            ;;
        *)
            IFS='_' read -ra _PARTS <<< "${g}"
            for p in "${_PARTS[@]}"; do [[ -n "${p}" ]] && expand_token "${p}"; done
            ;;
    esac
done

# ---------------------------------------------------------------- 输出
if [[ "${#DROPPED[@]}" -gt 0 ]]; then
    log "按 kernel_usage=${USAGE} 过滤掉 ${#DROPPED[@]} 个机型："
    printf '        - %s\n' "${DROPPED[@]}" >&2
    log "（这些机型要另外打：把 kernel_usage 改成对应 tag，或把 same_kernel_usage_only 设为 false）"
fi
if [[ "${#PICK[@]}" -eq 0 ]]; then
    log "展开后没有机型可用（tag=${USAGE}）"
    exit 0
fi
log "展开后机型 ${#PICK[@]} 个，tag=${USAGE}"
printf '%s\n' "${PICK[@]}"
