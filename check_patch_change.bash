#!/usr/bin/env bash

DEFAULT_PATCH_FILE="/home/asogii/w/NonGKI_Kernel_Build_2nd/Patches/Patch/susfs_patch_to_4.4.patch"
DEFAULT_CI_FIX_PATCH="/home/asogii/w/msm8998-patches/susfs/001_susfs.patch"
BASE_GREP="susfs.*with rej"
FIX_GREP="fix susfs rej"
TEMP_BRANCH="ni_$(date +%y%m%d)"
COMMIT_MSG="susfs patch 4.4 with rej"
EXCLUDE_DIRS=("NoMount")

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

print_step()    { echo -e "\n${BOLD}${BLUE}==> $1${NC}"; }
print_info()    { echo -e "${CYAN}    $1${NC}"; }
print_success() { echo -e "${BOLD}${GREEN}[✓] $1${NC}"; }
print_warn()    { echo -e "${BOLD}${YELLOW}[!] $1${NC}"; }
print_error()   { echo -e "${BOLD}${RED}[✗] $1${NC}" >&2; }

usage() {
    echo "用法: $(basename "$0") [-b 基准commit] [-c CI修复补丁] [-p 上游补丁] [基准commit]"
    echo "  -b  手动指定基准 commit（留空则按作者和关键词 ${BASE_GREP} 自动查找）"
    echo "  -c  指定 CI 用的 fix rej 补丁路径（默认: ${DEFAULT_CI_FIX_PATCH:-未配置}）"
    echo "  -p  指定上游 susfs 补丁路径（默认: ${DEFAULT_PATCH_FILE}）"
}

TARGET_INPUT=""
PATCH_FILE="${DEFAULT_PATCH_FILE}"
CI_FIX_PATCH="${DEFAULT_CI_FIX_PATCH}"

while getopts ":b:c:p:h" opt; do
    case "${opt}" in
        b) TARGET_INPUT="${OPTARG}" ;;
        c) CI_FIX_PATCH="${OPTARG}" ;;
        p) PATCH_FILE="${OPTARG}" ;;
        h) usage; exit 0 ;;
        :) print_error "选项 -${OPTARG} 缺少参数"; usage; exit 1 ;;
        \?) print_error "未知选项: -${OPTARG}"; usage; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

if [ -z "${TARGET_INPUT}" ] && [ "${#}" -ge 1 ]; then
    TARGET_INPUT="$1"
fi

resolve_abspath() {
    local p="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath "${p}"
    else
        (cd "$(dirname "${p}")" && printf '%s/%s\n' "$(pwd)" "$(basename "${p}")")
    fi
}

detect_patch_strip() {
    local patch_file="$1"
    if grep -qE '^(diff --git a/|\+\+\+ b/)' "${patch_file}"; then
        echo 1
        return
    fi
    local first_path
    first_path=$(awk '/^\+\+\+ / && $2 != "/dev/null" { print $2; exit }' "${patch_file}")
    if [ -n "${first_path}" ] && [ -e "${first_path}" ]; then
        echo 0
    else
        echo 1
    fi
}

extract_file_patch() {
    local patch_file="$1"
    local target="$2"
    local strip="$3"
    awk -v tgt="${target}" -v strip="${strip}" '
        function match_end(line, suffix) {
            return length(line) >= length(suffix) && substr(line, length(line) - length(suffix) + 1) == suffix
        }
        /^diff --git / {
            seen_git = 1
            in_blk = (match_end($0, " b/" tgt) || match_end($0, " " tgt))
        }
        !seen_git && /^--- / {
            prev = $0
            if (getline nextline > 0) {
                if (nextline ~ /^\+\+\+ /) {
                    p = nextline
                    sub(/^\+\+\+ /, "", p)
                    sub(/[ \t].*$/, "", p)
                    if (strip == 1) sub(/^[^\/]+\//, "", p)
                    in_blk = (p == tgt)
                    if (in_blk) {
                        print prev
                        print nextline
                    }
                } else if (in_blk) {
                    print prev
                    print nextline
                }
            } else if (in_blk) {
                print prev
            }
            next
        }
        in_blk { print }
    ' "${patch_file}"
}

extract_signed_lines() {
    awk '
        function parse_count(spec,    a) {
            if (index(spec, ",") > 0) {
                split(spec, a, ",")
                return a[2] + 0
            }
            return 1
        }
        /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/ {
            old_rem = parse_count(substr($2, 2))
            new_rem = parse_count(substr($3, 2))
            next
        }
        old_rem > 0 || new_rem > 0 {
            c = substr($0, 1, 1)
            if (c == "\\") {
                next
            } else if (c == "-") {
                old_rem--
                body = substr($0, 2)
                gsub(/^[ \t]+|[ \t\r]+$/, "", body)
                if (body != "") print "-" body
            } else if (c == "+") {
                new_rem--
                body = substr($0, 2)
                gsub(/^[ \t]+|[ \t\r]+$/, "", body)
                if (body != "") print "+" body
            } else {
                old_rem--
                new_rem--
            }
        }
    ' "$1"
}

format_fix_cell() {
    local apply_st="$1"
    local rej_match="$2"
    if { [ "${apply_st}" = "OK" ] || [ "${apply_st}" = "FAIL" ]; } && [ "${rej_match}" != "-" ]; then
        printf '%s/%s' "${apply_st}" "${rej_match}"
    else
        printf '%s' "${apply_st}"
    fi
}

DIFF_COLOR_OPT=()
if diff --color=always /dev/null /dev/null >/dev/null 2>&1; then
    DIFF_COLOR_OPT=(--color=always)
fi

AUTHOR_FILTER="${AUTHOR_FILTER:-$(git config user.email 2>/dev/null || git config user.name 2>/dev/null)}"
AUTHOR_FILTER="${AUTHOR_FILTER:-asogii}"

FIND_PRUNE=(-path "./.git" -prune)
PATHSPEC_EXCLUDES=()
CLEAN_EXCLUDES=()
CLEAN_HINT="git clean -fd"
for dir in "${EXCLUDE_DIRS[@]}"; do
    dir="${dir%/}"
    FIND_PRUNE+=(-o -path "./${dir}" -prune)
    PATHSPEC_EXCLUDES+=(":(exclude)${dir}")
    CLEAN_EXCLUDES+=(-e "${dir}")
    CLEAN_HINT+=" -e ${dir}"
done

HAS_STASHED=0
STASH_MSG="auto_stash_by_check_patch_change_$(date +%Y%m%d_%H%M%S)"
ORIG_REF=""
ORIG_COMMIT=""
CLEANED_UP=0
TMP_DIR=""

cleanup_tmp() {
    if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then
        rm -rf "${TMP_DIR}"
    fi
}
trap cleanup_tmp EXIT

on_interrupt() {
    echo ""
    print_error "检测到脚本被中断！"
    if [ "${CLEANED_UP}" -eq 0 ] && [ -n "${ORIG_REF}" ]; then
        print_warn "当前可能处于分离头指针或临时分支状态，如需手动还原请执行："
        if [ "${HAS_STASHED}" -eq 1 ]; then
            print_info "${BOLD}git reset --hard && ${CLEAN_HINT} && git checkout ${ORIG_REF} && git stash pop --index${NC}"
        else
            print_info "${BOLD}git reset --hard && ${CLEAN_HINT} && git checkout ${ORIG_REF}${NC}"
        fi
    fi
    exit 130
}
trap on_interrupt INT TERM

print_step "步骤 1/6: 检查 Git 状态并解析基准 Commit / 补丁路径"
if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    print_error "错误: 当前目录 ($(pwd)) 不是有效的 Git 仓库"
    exit 1
fi

ORIG_REF=$(git symbolic-ref --short -q HEAD || git rev-parse HEAD)
ORIG_COMMIT=$(git rev-parse HEAD)
if [ -z "${ORIG_REF}" ]; then
    print_error "错误: 无法获取当前 Git HEAD 状态"
    exit 1
fi

if [ -n "${TARGET_INPUT}" ]; then
    if ! TARGET_COMMIT=$(git rev-parse --verify "${TARGET_INPUT}^{commit}" 2>/dev/null); then
        print_error "错误: 无法解析手动指定的基准 commit (${TARGET_INPUT})"
        exit 1
    fi
    TARGET_META=$(git log -1 --format="%cs | %s" "${TARGET_COMMIT}")
    print_success "使用手动指定的基准 Commit: ${TARGET_COMMIT:0:12} (${TARGET_META})"
else
    TARGET_COMMIT=$(git log -n 1 --author="${AUTHOR_FILTER}" --extended-regexp --regexp-ignore-case --grep="${BASE_GREP}" --format="%H" HEAD)
    if [ -z "${TARGET_COMMIT}" ]; then
        print_error "未找到匹配的基准 Commit（作者: ${AUTHOR_FILTER}，关键词: ${BASE_GREP}）"
        print_warn "请手动指定基准 Commit 后重新运行："
        print_info "${BOLD}$0 -b <base_commit> [-c <ci_fix_patch>]${NC}"
        exit 1
    fi
    TARGET_META=$(git log -1 --format="%cs | %s" "${TARGET_COMMIT}")
    print_success "已自动找到基准 Commit: ${TARGET_COMMIT:0:12} (${TARGET_META})"
fi

if ! git rev-parse --verify "${TARGET_COMMIT}~1" >/dev/null 2>&1; then
    print_error "错误: 找不到基准 Commit 的父提交 (${TARGET_COMMIT:0:12}~1)"
    exit 1
fi

FIX_COMMIT=$(git log -n 1 --author="${AUTHOR_FILTER}" --extended-regexp --regexp-ignore-case --grep="${FIX_GREP}" --format="%H" "${TARGET_COMMIT}..${ORIG_COMMIT}")
if [ -n "${FIX_COMMIT}" ]; then
    FIX_META=$(git log -1 --format="%cs | %s" "${FIX_COMMIT}")
    print_success "已自动找到本地 fix Commit: ${FIX_COMMIT:0:12} (${FIX_META})"
else
    print_warn "未在 ${TARGET_COMMIT:0:12}..${ORIG_COMMIT:0:12} 找到本地 fix Commit（关键词: ${FIX_GREP}）"
fi

if [ ! -f "${PATCH_FILE}" ]; then
    print_error "错误: 找不到指定的上游补丁: ${PATCH_FILE}"
    exit 1
fi
PATCH_FILE=$(resolve_abspath "${PATCH_FILE}")

CI_STRIP=1
if [ -n "${CI_FIX_PATCH}" ]; then
    if [ ! -f "${CI_FIX_PATCH}" ]; then
        print_error "错误: 找不到指定的 CI 修复补丁: ${CI_FIX_PATCH}"
        exit 1
    fi
    CI_FIX_PATCH=$(resolve_abspath "${CI_FIX_PATCH}")
    CI_STRIP=$(detect_patch_strip "${CI_FIX_PATCH}")
    print_success "已加载 CI 修复补丁: ${CI_FIX_PATCH} (-p${CI_STRIP})"
else
    print_warn "未指定 CI 修复补丁（可用 -c <path> 或在脚本顶部配置 DEFAULT_CI_FIX_PATCH），仅执行两方比对"
fi

print_info "当前工作目录: $(pwd)"
print_info "已记录初始分支/Commit: ${BOLD}${ORIG_REF}${NC} (${ORIG_COMMIT:0:12})"
print_info "上游补丁: ${BOLD}${PATCH_FILE}${NC}"
print_info "排除目录: ${BOLD}${EXCLUDE_DIRS[*]}${NC}"
print_info "预设临时分支名称: ${BOLD}${TEMP_BRANCH}${NC}"

print_step "步骤 2/6: 保护当前工作区修改并切换到 ${TARGET_COMMIT:0:12}~1"
if [ -n "$(git status --porcelain -- . ${PATHSPEC_EXCLUDES[@]+"${PATHSPEC_EXCLUDES[@]}"})" ]; then
    print_info "检测到当前存在未提交的修改（staged / 未 add / untracked），正在执行 git stash..."
    git stash push --include-untracked -m "${STASH_MSG}" -- . ${PATHSPEC_EXCLUDES[@]+"${PATHSPEC_EXCLUDES[@]}"} || {
        print_error "错误: git stash 保存当前修改失败"
        exit 1
    }
    HAS_STASHED=1
    print_success "已将当前修改安全暂存至 stash (${STASH_MSG})"
else
    print_info "当前工作区干净，无需 stash。"
fi

git checkout --detach "${TARGET_COMMIT}~1" || {
    print_error "错误: 切换到 ${TARGET_COMMIT:0:12}~1 失败"
    if [ "${HAS_STASHED}" -eq 1 ]; then
        print_warn "注意: 你之前的修改已被暂存在 git stash 中（${STASH_MSG}），可执行 'git stash pop --index' 恢复。"
    fi
    exit 1
}
print_success "已切换到基准父提交: $(git rev-parse --short HEAD) (detached HEAD)"

print_step "步骤 3/6: 应用最新上游补丁并暂存到 Stage 区"
git apply --reject -p1 "${PATCH_FILE}"
APPLY_STATUS=$?
if [ ${APPLY_STATUS} -ne 0 ]; then
    print_warn "git apply 返回非零状态码 (${APPLY_STATUS})，已生成 .rej 文件，继续暂存并执行三方比对..."
else
    print_success "上游补丁应用顺利完成（无冲突返回码）"
fi

git add -A -- . ${PATHSPEC_EXCLUDES[@]+"${PATHSPEC_EXCLUDES[@]}"}
REJ_FILES=()
mapfile -d '' REJ_FILES < <(find . \( "${FIND_PRUNE[@]}" \) -o -name "*.rej" -print0)
if [ "${#REJ_FILES[@]}" -gt 0 ]; then
    git add -f -- "${REJ_FILES[@]}"
fi
print_success "已将所有上游补丁改动及 .rej 文件加入 Stage 暂存区（已排除 ${EXCLUDE_DIRS[*]}）"

print_step "步骤 4/6: 比较当前 Stage 暂存区与基准提交 (${TARGET_COMMIT:0:12}) 的差异"
echo -e "${BOLD}------------------------------------------------------------------------------${NC}"
DIFF_OUTPUT=$(git diff --cached --name-status --no-renames "${TARGET_COMMIT}" -- . ${PATHSPEC_EXCLUDES[@]+"${PATHSPEC_EXCLUDES[@]}"})
REJ_PATH_LIST=()
declare -A CHANGED_REJ_STATUS=()
declare -A ALL_REJ_SET=()
declare -A ALL_FILE_SET=()

for f in "${REJ_FILES[@]+"${REJ_FILES[@]}"}"; do
    rel="${f#./}"
    src="${rel%.rej}"
    ALL_REJ_SET["${src}"]=1
    ALL_FILE_SET["${src}"]=1
done

if [ -n "${DIFF_OUTPUT}" ]; then
    while IFS=$'\t' read -r st path; do
        if [[ "${path}" == *.rej ]]; then
            echo -e "${BOLD}${RED}${st}\t${path}  <-- [.rej 文件变化]${NC}"
            REJ_PATH_LIST+=("${path}")
            CHANGED_REJ_STATUS["${path}"]="${st}"
            ALL_FILE_SET["${path%.rej}"]=1
        else
            echo -e "${CYAN}${st}\t${path}${NC}"
        fi
    done <<< "${DIFF_OUTPUT}"
else
    echo -e "${GREEN}（无任何文件差异）${NC}"
fi
echo -e "${BOLD}------------------------------------------------------------------------------${NC}"

print_step "步骤 5/6: 三方沙盒比对与 +/- 行核对（CI 补丁 -> 本地 fix -> 上游 .rej）"

declare -A LOCAL_FIX_SET=()
declare -A CI_FIX_SET=()
declare -A LOCAL_STATUS=()
declare -A CI_STATUS=()
declare -A LOCAL_REJ_MATCH=()
declare -A CI_REJ_MATCH=()
declare -A LOCAL_ERR=()
declare -A CI_ERR=()
declare -A CMP_STATUS=()

if [ -n "${FIX_COMMIT}" ]; then
    while IFS= read -r f; do
        [ -z "${f}" ] && continue
        [[ "${f}" == *.rej ]] && continue
        LOCAL_FIX_SET["${f}"]=1
        ALL_FILE_SET["${f}"]=1
    done < <(git diff-tree --no-commit-id --name-only -r "${FIX_COMMIT}")
fi

if [ -n "${CI_FIX_PATCH}" ]; then
    while IFS=$'\t' read -r _ _ f; do
        [ -z "${f}" ] && continue
        [[ "${f}" == *.rej ]] && continue
        CI_FIX_SET["${f}"]=1
        ALL_FILE_SET["${f}"]=1
    done < <(git apply -p"${CI_STRIP}" --numstat "${CI_FIX_PATCH}" 2>/dev/null)
fi

ALL_FILES=()
if [ "${#ALL_FILE_SET[@]}" -gt 0 ]; then
    mapfile -t ALL_FILES < <(printf '%s\n' "${!ALL_FILE_SET[@]}" | sort)
fi

TMP_DIR=$(mktemp -d)
mkdir -p "${TMP_DIR}/local" "${TMP_DIR}/ci" "${TMP_DIR}/patches" "${TMP_DIR}/ops"
git -C "${TMP_DIR}/local" init -q
git -C "${TMP_DIR}/ci" init -q

for src in "${ALL_FILES[@]+"${ALL_FILES[@]}"}"; do
    if [ -f "${src}" ]; then
        mkdir -p "${TMP_DIR}/local/$(dirname "${src}")" "${TMP_DIR}/ci/$(dirname "${src}")"
        cp -p "${src}" "${TMP_DIR}/local/${src}"
        cp -p "${src}" "${TMP_DIR}/ci/${src}"
    fi
done

HAS_REJ_CHANGE=0
HAS_DRIFT_OR_FAIL=0
HAS_REJ_LINE_DIFF=0
[ "${#REJ_PATH_LIST[@]}" -gt 0 ] && HAS_REJ_CHANGE=1

for src in "${ALL_FILES[@]+"${ALL_FILES[@]}"}"; do
    safe_name="${src//\//__}"
    rej_ops="${TMP_DIR}/ops/rej_${safe_name}.txt"
    loc_ops="${TMP_DIR}/ops/local_${safe_name}.txt"
    ci_ops="${TMP_DIR}/ops/ci_${safe_name}.txt"
    loc_patch="${TMP_DIR}/patches/local_${safe_name}.patch"
    ci_patch="${TMP_DIR}/patches/ci_${safe_name}.patch"

    has_active_rej=0
    if [[ -n "${ALL_REJ_SET[${src}]+x}" ]] && [ -f "${src}.rej" ]; then
        has_active_rej=1
        extract_signed_lines "${src}.rej" > "${rej_ops}"
    fi

    CI_REJ_MATCH["${src}"]="-"
    if [ -z "${CI_FIX_PATCH}" ]; then
        CI_STATUS["${src}"]="N/A"
    elif [[ -n "${CI_FIX_SET[${src}]+x}" ]]; then
        extract_file_patch "${CI_FIX_PATCH}" "${src}" "${CI_STRIP}" > "${ci_patch}"
        err_msg=$(git -C "${TMP_DIR}/ci" apply -p"${CI_STRIP}" --include="${src}" --check "${CI_FIX_PATCH}" 2>&1)
        if [ $? -eq 0 ]; then
            git -C "${TMP_DIR}/ci" apply -p"${CI_STRIP}" --include="${src}" "${CI_FIX_PATCH}"
            CI_STATUS["${src}"]="OK"
        else
            CI_STATUS["${src}"]="FAIL"
            CI_ERR["${src}"]="${err_msg}"
            HAS_DRIFT_OR_FAIL=1
        fi
        if [ "${has_active_rej}" -eq 1 ]; then
            extract_signed_lines "${ci_patch}" > "${ci_ops}"
            if diff -q "${ci_ops}" "${rej_ops}" >/dev/null 2>&1; then
                CI_REJ_MATCH["${src}"]="MATCH"
            else
                CI_REJ_MATCH["${src}"]="DIFF"
                HAS_REJ_LINE_DIFF=1
            fi
        fi
    else
        CI_STATUS["${src}"]="NONE"
        if [ "${has_active_rej}" -eq 1 ]; then
            HAS_REJ_LINE_DIFF=1
        fi
    fi

    LOCAL_REJ_MATCH["${src}"]="-"
    if [ -z "${FIX_COMMIT}" ]; then
        LOCAL_STATUS["${src}"]="N/A"
    elif [[ -n "${LOCAL_FIX_SET[${src}]+x}" ]]; then
        git diff "${FIX_COMMIT}~1" "${FIX_COMMIT}" -- "${src}" > "${loc_patch}"
        err_msg=$(git -C "${TMP_DIR}/local" apply --check "${loc_patch}" 2>&1)
        if [ $? -eq 0 ]; then
            git -C "${TMP_DIR}/local" apply "${loc_patch}"
            LOCAL_STATUS["${src}"]="OK"
        else
            LOCAL_STATUS["${src}"]="FAIL"
            LOCAL_ERR["${src}"]="${err_msg}"
            HAS_DRIFT_OR_FAIL=1
        fi
        if [ "${has_active_rej}" -eq 1 ]; then
            extract_signed_lines "${loc_patch}" > "${loc_ops}"
            if diff -q "${loc_ops}" "${rej_ops}" >/dev/null 2>&1; then
                LOCAL_REJ_MATCH["${src}"]="MATCH"
            else
                LOCAL_REJ_MATCH["${src}"]="DIFF"
                HAS_REJ_LINE_DIFF=1
            fi
        fi
    else
        LOCAL_STATUS["${src}"]="NONE"
        if [ "${has_active_rej}" -eq 1 ]; then
            HAS_REJ_LINE_DIFF=1
        fi
    fi

    cs_st="${CI_STATUS[${src}]}"
    ls_st="${LOCAL_STATUS[${src}]}"
    if [ "${cs_st}" = "N/A" ] || [ "${ls_st}" = "N/A" ]; then
        CMP_STATUS["${src}"]="N/A"
    elif [ "${cs_st}" = "FAIL" ] || [ "${ls_st}" = "FAIL" ]; then
        CMP_STATUS["${src}"]="APPLY_ERR"
        HAS_DRIFT_OR_FAIL=1
    elif [ "${cs_st}" = "NONE" ] && [ "${ls_st}" = "NONE" ]; then
        CMP_STATUS["${src}"]="BOTH_NONE"
    elif [ "${cs_st}" = "OK" ] && [ "${ls_st}" = "NONE" ]; then
        CMP_STATUS["${src}"]="CI_ONLY"
        HAS_DRIFT_OR_FAIL=1
    elif [ "${cs_st}" = "NONE" ] && [ "${ls_st}" = "OK" ]; then
        CMP_STATUS["${src}"]="LOCAL_ONLY"
        HAS_DRIFT_OR_FAIL=1
    else
        ci_f="${TMP_DIR}/ci/${src}"
        loc_f="${TMP_DIR}/local/${src}"
        [ -f "${ci_f}" ] || ci_f="/dev/null"
        [ -f "${loc_f}" ] || loc_f="/dev/null"
        if diff -q "${ci_f}" "${loc_f}" >/dev/null 2>&1; then
            CMP_STATUS["${src}"]="SAME"
        else
            CMP_STATUS["${src}"]="DIFF"
            HAS_DRIFT_OR_FAIL=1
        fi
    fi

    rej_st="${CHANGED_REJ_STATUS[${src}.rej]:-}"
    if [ "${rej_st}" = "D" ] && { [ "${cs_st}" = "OK" ] || [ "${cs_st}" = "FAIL" ] || [ "${ls_st}" = "OK" ] || [ "${ls_st}" = "FAIL" ]; }; then
        HAS_DRIFT_OR_FAIL=1
    fi
done

echo -e "${BOLD}--------------------------------------------------------------------------------${NC}"
printf "${BOLD}%-30s | %-10s | %-10s | %-5s | %-11s${NC}\n" "FILE" "CI_PATCH" "LOCAL_FIX" "REJ" "CI_VS_LOCAL"
echo "-------------------------------+------------+------------+-------+------------"
for src in "${ALL_FILES[@]+"${ALL_FILES[@]}"}"; do
    rej_st="${CHANGED_REJ_STATUS[${src}.rej]:-}"
    has_active_rej=0
    if [ -n "${rej_st}" ]; then
        rej_disp="[${rej_st}]"
        [ "${rej_st}" != "D" ] && has_active_rej=1
    elif [[ -n "${ALL_REJ_SET[${src}]+x}" ]]; then
        rej_disp="[=]"
        has_active_rej=1
    else
        rej_disp="[-]"
    fi
    cs_st="${CI_STATUS[${src}]}"
    ls_st="${LOCAL_STATUS[${src}]}"
    cm_st="${CI_REJ_MATCH[${src}]}"
    lm_st="${LOCAL_REJ_MATCH[${src}]}"
    cmp_st="${CMP_STATUS[${src}]}"

    cs_cell=$(format_fix_cell "${cs_st}" "${cm_st}")
    ls_cell=$(format_fix_cell "${ls_st}" "${lm_st}")

    row_color="${GREEN}"
    if [[ "${rej_st}" == "A" || "${rej_st}" == "M" || "${rej_st}" == "D" || \
          "${cs_st}" == "FAIL" || "${ls_st}" == "FAIL" || \
          "${cm_st}" == "DIFF" || "${lm_st}" == "DIFF" || \
          "${cmp_st}" == "DIFF" || "${cmp_st}" == "CI_ONLY" || "${cmp_st}" == "LOCAL_ONLY" || "${cmp_st}" == "APPLY_ERR" ]]; then
        row_color="${YELLOW}"
    fi
    if [[ "${cs_st}" == "FAIL" || "${ls_st}" == "FAIL" || "${cmp_st}" == "DIFF" || "${rej_st}" == "M" || "${rej_st}" == "A" ]] || \
       { [ "${has_active_rej}" -eq 1 ] && { [ "${cs_st}" = "NONE" ] || [ "${ls_st}" = "NONE" ]; }; }; then
        row_color="${RED}"
    fi
    printf "${row_color}%-30s | %-10s | %-10s | %-5s | %-11s${NC}\n" "${src}" "${cs_cell}" "${ls_cell}" "${rej_disp}" "${cmp_st}"
done
echo -e "${BOLD}--------------------------------------------------------------------------------${NC}"
print_info "图例 REJ: [A]新增 [M]变化 [D]已消失 [=]无变化 [-]无rej | OK/MATCH: +/-行与.rej一致 | OK/DIFF: +/-行与.rej有差异"

print_detail_report() {
    echo ""
    echo -e "${BOLD}${BLUE}====================== 三方比对与 +/- 行核对报告 ======================${NC}"
    for src in "${ALL_FILES[@]+"${ALL_FILES[@]}"}"; do
        safe_name="${src//\//__}"
        rej_ops="${TMP_DIR}/ops/rej_${safe_name}.txt"
        loc_ops="${TMP_DIR}/ops/local_${safe_name}.txt"
        ci_ops="${TMP_DIR}/ops/ci_${safe_name}.txt"
        ci_patch="${TMP_DIR}/patches/ci_${safe_name}.patch"

        rej_st="${CHANGED_REJ_STATUS[${src}.rej]:-}"
        cs_st="${CI_STATUS[${src}]}"
        ls_st="${LOCAL_STATUS[${src}]}"
        cm_st="${CI_REJ_MATCH[${src}]}"
        lm_st="${LOCAL_REJ_MATCH[${src}]}"
        cmp_st="${CMP_STATUS[${src}]}"
        has_active_rej=0
        [[ -n "${ALL_REJ_SET[${src}]+x}" ]] && [ -f "${src}.rej" ] && has_active_rej=1

        if [ -n "${rej_st}" ]; then
            rej_tag="${rej_st}"
        elif [ "${has_active_rej}" -eq 1 ]; then
            rej_tag="="
        else
            rej_tag="-"
        fi

        need_show=0
        if [ -n "${rej_st}" ] || [ "${cs_st}" = "FAIL" ] || [ "${ls_st}" = "FAIL" ] || \
           [ "${cm_st}" = "DIFF" ] || [ "${lm_st}" = "DIFF" ] || \
           [ "${cmp_st}" = "DIFF" ] || [ "${cmp_st}" = "CI_ONLY" ] || [ "${cmp_st}" = "LOCAL_ONLY" ] || [ "${cmp_st}" = "APPLY_ERR" ]; then
            need_show=1
        fi
        if [ "${has_active_rej}" -eq 1 ] && { [ "${cs_st}" = "NONE" ] || [ "${ls_st}" = "NONE" ]; }; then
            need_show=1
        fi
        [ "${need_show}" -eq 0 ] && continue

        echo ""
        echo -e "${BOLD}${YELLOW}>>> ${src}  (CI=$(format_fix_cell "${cs_st}" "${cm_st}") | LOCAL=$(format_fix_cell "${ls_st}" "${lm_st}") | REJ=${rej_tag} | CI_VS_LOCAL=${cmp_st})${NC}"

        if [ "${cs_st}" = "FAIL" ]; then
            print_error "CI 修复补丁无法干净应用到 ${src}:"
            echo "${CI_ERR[${src}]}"
            echo -e "${CYAN}--- [CI 修复补丁原始内容] ---${NC}"
            cat "${ci_patch}"
        fi

        if [ "${ls_st}" = "FAIL" ]; then
            print_error "本地 fix Commit (${FIX_COMMIT:0:12}) 无法干净应用到 ${src}:"
            echo "${LOCAL_ERR[${src}]}"
            echo -e "${CYAN}--- [本地 fix 原始补丁] ---${NC}"
            git --no-pager diff --color=always "${FIX_COMMIT}~1" "${FIX_COMMIT}" -- "${src}"
        fi

        if [ "${cmp_st}" = "DIFF" ]; then
            echo -e "${CYAN}--- [应用后源码实质差异: CI补丁 -> LOCAL(${FIX_COMMIT:0:12})] ---${NC}"
            ci_f="${TMP_DIR}/ci/${src}"
            loc_f="${TMP_DIR}/local/${src}"
            [ -f "${ci_f}" ] || ci_f="/dev/null"
            [ -f "${loc_f}" ] || loc_f="/dev/null"
            git --no-pager diff --no-index --color=always -- "${ci_f}" "${loc_f}"
        elif [ "${cmp_st}" = "CI_ONLY" ]; then
            echo -e "${CYAN}--- [仅 CI 补丁修改了此文件，本地 fix 未包含] ---${NC}"
            cat "${ci_patch}"
        elif [ "${cmp_st}" = "LOCAL_ONLY" ]; then
            echo -e "${CYAN}--- [仅本地 fix 修改了此文件，CI 补丁未包含] ---${NC}"
            git --no-pager diff --color=always "${FIX_COMMIT}~1" "${FIX_COMMIT}" -- "${src}"
        fi

        if [ "${has_active_rej}" -eq 1 ]; then
            if [ "${cm_st}" = "DIFF" ] && [ "${lm_st}" = "DIFF" ] && diff -q "${ci_ops}" "${loc_ops}" >/dev/null 2>&1; then
                echo -e "${CYAN}--- [+/- 行核对] CI 补丁 & 本地 fix (两者一致) -> 上游 ${src}.rej ---${NC}"
                diff "${DIFF_COLOR_OPT[@]+"${DIFF_COLOR_OPT[@]}"}" -u \
                    --label "CI+LOCAL(${FIX_COMMIT:0:12})" \
                    --label "REJ(${src}.rej)" \
                    "${ci_ops}" "${rej_ops}"
            else
                if [ "${cm_st}" = "DIFF" ]; then
                    echo -e "${CYAN}--- [+/- 行核对] CI 补丁 -> 上游 ${src}.rej ---${NC}"
                    diff "${DIFF_COLOR_OPT[@]+"${DIFF_COLOR_OPT[@]}"}" -u \
                        --label "CI_PATCH" \
                        --label "REJ(${src}.rej)" \
                        "${ci_ops}" "${rej_ops}"
                fi
                if [ "${lm_st}" = "DIFF" ]; then
                    echo -e "${CYAN}--- [+/- 行核对] 本地 fix (${FIX_COMMIT:0:12}) -> 上游 ${src}.rej ---${NC}"
                    diff "${DIFF_COLOR_OPT[@]+"${DIFF_COLOR_OPT[@]}"}" -u \
                        --label "LOCAL_FIX(${FIX_COMMIT:0:12})" \
                        --label "REJ(${src}.rej)" \
                        "${loc_ops}" "${rej_ops}"
                fi
            fi

            if [ "${cs_st}" = "NONE" ] && [ "${rej_st}" != "A" ] && [ "${rej_st}" != "M" ]; then
                print_error "存在活跃冲突 ${src}.rej，但 CI 补丁未修改此文件。"
            fi
            if [ "${ls_st}" = "NONE" ] && [ "${rej_st}" != "A" ] && [ "${rej_st}" != "M" ]; then
                print_error "存在活跃冲突 ${src}.rej，但本地 fix 未修改此文件。"
            fi
        fi

        case "${rej_st}" in
            D)
                print_warn "冲突已消失：若下方显示 CI 或 LOCAL 仍有改动，对应 hunk 已废弃需移除。"
                if [ "${cs_st}" = "OK" ]; then
                    echo -e "${CYAN}--- [CI 补丁中已废弃的改动] ---${NC}"
                    cat "${ci_patch}"
                fi
                if [ "${ls_st}" = "OK" ] && [ "${cmp_st}" != "SAME" ]; then
                    echo -e "${CYAN}--- [本地 fix 中已废弃的改动] ---${NC}"
                    git --no-pager diff --color=always "${FIX_COMMIT}~1" "${FIX_COMMIT}" -- "${src}"
                fi
                ;;
            M)
                echo -e "${CYAN}--- [上游 .rej 变化] 旧 ${TARGET_COMMIT:0:12} -> 新 ${src}.rej ---${NC}"
                git --no-pager diff --color=always "${TARGET_COMMIT}" --cached -- "${src}.rej"
                echo -e "${CYAN}--- [当前完整 ${src}.rej] ---${NC}"
                cat "${src}.rej"
                ;;
            A)
                echo -e "${CYAN}--- [新增 ${src}.rej 完整内容] ---${NC}"
                cat "${src}.rej"
                ;;
        esac
    done
    echo -e "${BOLD}${BLUE}=======================================================================${NC}"
}

restore_original_state() {
    print_info "正在清空临时暂存区并切回初始状态 ${BOLD}${ORIG_REF}${NC}..."
    git reset --hard >/dev/null 2>&1
    git clean -fd ${CLEAN_EXCLUDES[@]+"${CLEAN_EXCLUDES[@]}"} >/dev/null 2>&1
    git checkout "${ORIG_REF}" || {
        print_error "错误: 切回 ${ORIG_REF} 失败"
        exit 1
    }
    if [ "${HAS_STASHED}" -eq 1 ]; then
        print_info "正在从 git stash 恢复之前的 staged 及未 add 的文件修改..."
        if git stash pop --index >/dev/null 2>&1; then
            print_success "已完整还原之前的 staged 状态与未 add 的文件修改！"
        else
            print_warn "使用 --index 恢复时遇到冲突，正在尝试直接 git stash pop..."
            git stash pop
        fi
    fi
    CLEANED_UP=1
    print_success "已完全还原 Git 状态。"
}

print_step "步骤 6/6: 处理分支状态与预应用选项"
KEEP_BRANCH=0

if [ "${HAS_REJ_CHANGE}" -eq 1 ]; then
    print_warn "检查结果：【有 .rej 变化】检测到 ${#REJ_PATH_LIST[@]} 个 .rej 文件发生变化！"
    print_detail_report
    KEEP_BRANCH=1
elif [ "${HAS_DRIFT_OR_FAIL}" -eq 1 ] || [ "${HAS_REJ_LINE_DIFF}" -eq 1 ]; then
    if [ "${HAS_DRIFT_OR_FAIL}" -eq 1 ] && [ "${HAS_REJ_LINE_DIFF}" -eq 1 ]; then
        print_warn "检查结果：【.rej 无变化，但 CI/本地存在差异且 +/- 行与 .rej 不完全一致】"
    elif [ "${HAS_DRIFT_OR_FAIL}" -eq 1 ]; then
        print_warn "检查结果：【.rej 无变化，但 CI 补丁与本地 fix 存在差异或应用失败】"
    else
        print_warn "检查结果：【.rej 无变化且 CI/本地一致，但 +/- 行与上游 .rej 存在差异（请确认是 4.4 适配改动还是漏合）】"
    fi
    print_detail_report
    echo ""
    read -r -p "$(echo -e "${YELLOW}是否保留临时分支 '${TEMP_BRANCH}' 以便在最新补丁基础上重新合并导出？(y/N): ${NC}")" KEEP_ANS
    KEEP_ANS=${KEEP_ANS:-N}
    case "${KEEP_ANS}" in
        [Yy]|[Yy][Ee][Ss]) KEEP_BRANCH=1 ;;
        *) KEEP_BRANCH=0 ;;
    esac
else
    print_success "检查结果：【完全一致】CI 补丁、本地 fix、上游 .rej 及 +/- 行核对全部通过。"
fi

if [ "${KEEP_BRANCH}" -eq 1 ]; then
    if git show-ref --verify --quiet "refs/heads/${TEMP_BRANCH}"; then
        print_warn "检测到同名临时分支 '${TEMP_BRANCH}' 已存在！"
        read -r -p "$(echo -e "${YELLOW}是否删除已存在的分支 '${TEMP_BRANCH}' 并继续创建？(Y/n): ${NC}")" CONFIRM
        CONFIRM=${CONFIRM:-Y}
        case "${CONFIRM}" in
            [Yy]|[Yy][Ee][Ss])
                if [ "${ORIG_REF}" = "${TEMP_BRANCH}" ]; then
                    ORIG_REF="${ORIG_COMMIT}"
                fi
                print_info "正在删除旧的临时分支 '${TEMP_BRANCH}'..."
                git branch -D "${TEMP_BRANCH}" || {
                    print_error "错误: 删除分支 '${TEMP_BRANCH}' 失败"
                    if [ "${HAS_STASHED}" -eq 1 ]; then
                        print_warn "注意: 你之前的修改已被暂存在 git stash 中（${STASH_MSG}）。"
                    fi
                    exit 1
                }
                ;;
            *)
                print_error "用户取消删除已存在的临时分支 '${TEMP_BRANCH}'，脚本终止。"
                print_info "当前改动仍保留在分离头指针 (detached HEAD) 的暂存区中。"
                if [ "${HAS_STASHED}" -eq 1 ]; then
                    print_warn "重要提示：你之前未提交的修改已保存在 git stash 中（${STASH_MSG}）！"
                    print_info "如需放弃当前对比并还原，请执行: ${BOLD}git reset --hard && ${CLEAN_HINT} && git checkout ${ORIG_REF} && git stash pop --index${NC}"
                fi
                exit 1
                ;;
        esac
    fi

    print_info "正在创建并切换到临时分支: ${BOLD}${TEMP_BRANCH}${NC}"
    git checkout -b "${TEMP_BRANCH}" || {
        print_error "错误: 创建临时分支 '${TEMP_BRANCH}' 失败"
        exit 1
    }

    print_info "正在提交当前更改，Commit Message: '${COMMIT_MSG}'"
    git commit --allow-empty -m "${COMMIT_MSG}" || {
        print_error "错误: git commit 失败"
        exit 1
    }
    CLEANED_UP=1
    print_success "已保留临时分支 ${BOLD}${TEMP_BRANCH}${NC} 并完成提交 ($(git rev-parse --short HEAD))"

    if [ -n "${CI_FIX_PATCH}" ] || [ -n "${FIX_COMMIT}" ]; then
        echo ""
        PROMPT_OPTS=""
        [ -n "${CI_FIX_PATCH}" ] && PROMPT_OPTS="c=预应用CI补丁"
        [ -n "${FIX_COMMIT}" ] && PROMPT_OPTS="${PROMPT_OPTS:+${PROMPT_OPTS} / }l=预应用本地fix"
        PROMPT_OPTS="${PROMPT_OPTS:+${PROMPT_OPTS} / }n=不预应用(默认)"
        read -r -p "$(echo -e "${YELLOW}选择预应用基线（自动跳过 [D] 已消失冲突对应文件） [${PROMPT_OPTS}]: ${NC}")" PRE_CHOICE
        PRE_CHOICE=${PRE_CHOICE:-n}
        case "${PRE_CHOICE}" in
            [Cc])
                if [ -n "${CI_FIX_PATCH}" ]; then
                    CI_EXCLUDES=()
                    for f in "${ALL_FILES[@]+"${ALL_FILES[@]}"}"; do
                        [[ "${CHANGED_REJ_STATUS[${f}.rej]:-}" == "D" ]] && CI_EXCLUDES+=(--exclude="${f}")
                    done
                    if git apply -p"${CI_STRIP}" ${CI_EXCLUDES[@]+"${CI_EXCLUDES[@]}"} --check "${CI_FIX_PATCH}" >/dev/null 2>&1; then
                        git apply -p"${CI_STRIP}" ${CI_EXCLUDES[@]+"${CI_EXCLUDES[@]}"} "${CI_FIX_PATCH}"
                        print_success "已预应用 CI 修复补丁（跳过已废弃文件）。"
                        for f in "${!CI_FIX_SET[@]}"; do
                            if [ -f "${f}.rej" ] && [[ -z "${CHANGED_REJ_STATUS[${f}.rej]+x}" ]] && [[ "${CHANGED_REJ_STATUS[${f}.rej]:-}" != "D" ]] && [ "${CI_REJ_MATCH[${f}]}" = "MATCH" ]; then
                                rm -f "${f}.rej"
                                print_info "已清理无变化且 +/- 匹配的冲突文件: ${f}.rej"
                            fi
                        done
                    else
                        print_warn "存在上下文偏移，改用 git apply --reject 预应用..."
                        git apply -p"${CI_STRIP}" ${CI_EXCLUDES[@]+"${CI_EXCLUDES[@]}"} --reject "${CI_FIX_PATCH}"
                    fi
                fi
                ;;
            [Ll])
                if [ -n "${FIX_COMMIT}" ]; then
                    KEEP_FILES=()
                    for f in "${!LOCAL_FIX_SET[@]}"; do
                        [[ "${CHANGED_REJ_STATUS[${f}.rej]:-}" == "D" ]] && continue
                        KEEP_FILES+=("${f}")
                    done
                    if [ "${#KEEP_FILES[@]}" -gt 0 ]; then
                        pfile="${TMP_DIR}/pre_local.patch"
                        git diff "${FIX_COMMIT}~1" "${FIX_COMMIT}" -- "${KEEP_FILES[@]}" > "${pfile}"
                        if git apply --check "${pfile}" >/dev/null 2>&1; then
                            git apply "${pfile}"
                            print_success "已预应用本地 fix（跳过已废弃文件）。"
                            for f in "${KEEP_FILES[@]}"; do
                                if [ -f "${f}.rej" ] && [[ -z "${CHANGED_REJ_STATUS[${f}.rej]+x}" ]] && [ "${LOCAL_REJ_MATCH[${f}]}" = "MATCH" ]; then
                                    rm -f "${f}.rej"
                                    print_info "已清理无变化且 +/- 匹配的冲突文件: ${f}.rej"
                                fi
                            done
                        else
                            print_warn "存在上下文偏移，改用 git apply --reject 预应用..."
                            git apply --reject "${pfile}"
                        fi
                    fi
                fi
                ;;
        esac
    fi

    echo ""
    print_info "手动处理完剩余 .rej 后，可直接导出最新 CI 补丁："
    if [ -n "${CI_FIX_PATCH}" ]; then
        print_info "${BOLD}git diff -- ':(exclude)*.rej' > \"${CI_FIX_PATCH}\"${NC}"
    else
        print_info "${BOLD}git diff -- ':(exclude)*.rej' > /path/to/ci_fix_rej.patch${NC}"
    fi

    if [ "${HAS_STASHED}" -eq 1 ]; then
        echo ""
        print_warn "重要提示：你之前未提交的修改已保存在 git stash 中（${STASH_MSG}）！"
        print_info "切回 ${BOLD}${ORIG_REF}${NC} 后请执行: ${BOLD}git checkout ${ORIG_REF} && git stash pop --index${NC}"
    fi
else
    restore_original_state
fi
