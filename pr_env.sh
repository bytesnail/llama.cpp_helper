#!/bin/bash
# ============================================================
# pr_env.sh — llama.cpp 指定 PR 的隔离构建环境
# 目标：在独立目录中检出 PR head 并构建，与主环境（release 版本）
#       的源码树、build 目录与锁文件完全隔离。
# 说明：本脚本是对 build.sh 环境变量覆盖能力的薄封装；版本更新不走
#       update.sh（其 release tag 语义会把 PR commit 切换掉）。
# Usage: bash pr_env.sh <create|update|build> <PR号> [--src DIR] [-i]
# ============================================================

# 仅在正常执行时启用严格模式（为测试提取而 source 时不启用）
if [[ "${_LLAMA_SOURCE_ONLY:-}" != "1" ]]; then
    set -euo pipefail
fi

# 防止重复 source（与 build.sh/update.sh 同款守卫）
_LLAMA_PR_ENV_SOURCED=${_LLAMA_PR_ENV_SOURCED:-0}
if [[ "$_LLAMA_PR_ENV_SOURCED" -eq 1 ]]; then
    return 0 2>/dev/null || true
fi
_LLAMA_PR_ENV_SOURCED=1

# source common.sh 需要 SCRIPT_DIR，故此处内联初始化
# readlink -f 先解析符号链接：经符号链接调用（如 ~/.local/bin 里的包装链接、dotfiles
# 管理器做的链接）时，BASH_SOURCE[0] 是链接所在目录而非本项目目录，会找不到同目录的
# common.sh/config.sh（已实证）；非 GNU readlink（不支持 -f）时回退原始路径
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" >/dev/null && pwd)"
readonly SCRIPT_DIR
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/config.sh"

# --- 脚本级状态（_parse_args 写入，main 读取） -----------------
pr_command=""
pr_number=""
pr_src=""
pr_incremental=0

# --- 帮助信息 ------------------------------------------------
# Usage: _show_help
_show_help() {
    llama_show_help \
        "$(basename "$0")" \
        "创建、更新并构建 llama.cpp 指定 PR 的隔离环境（独立源码树与构建目录）。" \
        "  create <PR号> [--src DIR]       克隆并检出 PR head，执行完整构建
  update <PR号> [--src DIR]       拉取 PR 最新 head，变化时增量构建
  build  <PR号> [--src DIR] [-i]  构建已有隔离环境（-i 增量）
  -h, --help                      显示此帮助信息
      --version                   显示版本信息" \
        "  bash pr_env.sh create 29625
  bash pr_env.sh update 29625
  bash pr_env.sh build 29625 -i

默认源码目录：与 LLAMA_CPP_SRC 同级的 llama.cpp-pr<PR号>"
}

# --- 纯函数 --------------------------------------------------
# Usage: _pr_branch <PR号>
_pr_branch() {
    printf 'pr-%s' "$1"
}

# Usage: _default_pr_src <PR号>
# 默认把隔离源码树放在主源码树同级（默认 <本项目同级>/llama.cpp-pr<N>）。
_default_pr_src() {
    local base
    base=$(dirname -- "${LLAMA_CPP_SRC:?LLAMA_CPP_SRC 未设置}")
    printf '%s/llama.cpp-pr%s' "$base" "$1"
}

# Usage: _pr_lock_file <PR号>
# 每个 PR 独立锁文件：默认锁文件只按 UID 区分，不覆盖会与主环境构建互斥。
_pr_lock_file() {
    printf '%s/llama_cpp_helper-pr%s-%s.lock' \
        "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}" "$1" "$UID"
}

# Usage: _is_positive_int <value>
_is_positive_int() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

# --- 参数解析 ------------------------------------------------
# Usage: _parse_args <args...>
# 返回：0=解析成功，1=参数错误，2=已输出帮助/版本（调用方按成功退出）。
_parse_args() {
    pr_command=""
    pr_number=""
    pr_src=""
    pr_incremental=0

    if (($# == 0)); then
        llama_err "缺少子命令（create/update/build）"
        return 1
    fi

    case "$1" in
        create|update|build)
            pr_command="$1"
            shift
            ;;
        -h|--help)
            _show_help
            return 2
            ;;
        --version)
            llama_show_version
            return 2
            ;;
        *)
            llama_err "未知子命令: $1"
            llama_detail "可用子命令: create, update, build"
            return 1
            ;;
    esac

    if (($# == 0)); then
        llama_err "缺少 PR 编号"
        return 1
    fi
    pr_number="$1"
    shift
    if ! _is_positive_int "$pr_number"; then
        llama_err "PR 编号必须为正整数: $pr_number"
        return 1
    fi

    while (($# > 0)); do
        case "$1" in
            --src)
                if (($# < 2)) || [[ -z "$2" ]]; then
                    llama_err "--src 需要一个目录参数"
                    return 1
                fi
                pr_src="$2"
                shift 2
                ;;
            -i|--incremental)
                if [[ "$pr_command" == "create" ]]; then
                    llama_err "create 不支持 -i/--incremental（首次构建必须完整）"
                    return 1
                fi
                pr_incremental=1
                shift
                ;;
            -h|--help)
                _show_help
                return 2
                ;;
            --version)
                llama_show_version
                return 2
                ;;
            *)
                llama_err "未知选项: $1"
                return 1
                ;;
        esac
    done
    return 0
}

# --- 前置检查 ------------------------------------------------
# Usage: _require_repo
_require_repo() {
    if [[ ! -d "$pr_src" ]]; then
        llama_err "源码目录不存在: ${pr_src}"
        llama_detail "请先执行: bash $(basename "$0") create ${pr_number}"
        return 1
    fi
    # rev-parse 而非 [[ -d .git ]]：git worktree 检出的 .git 是文件而非目录，
    # 目录判据会把合法仓库误报为"不是 Git 仓库"
    if ! git -C "$pr_src" rev-parse --git-dir >/dev/null 2>&1; then
        llama_err "源码目录不是 Git 仓库: ${pr_src}"
        return 1
    fi
    return 0
}

# Usage: _require_clean_worktree
# fail-closed：git status 失败时不能把"空输出"误判为干净。
_require_clean_worktree() {
    local porcelain status_rc=0
    porcelain=$(git -C "$pr_src" status --porcelain --untracked-files=no 2>/dev/null) || status_rc=$?
    if [[ "$status_rc" -ne 0 ]]; then
        llama_err "无法读取 Git 仓库状态: ${pr_src}"
        return 1
    fi
    if [[ -n "$porcelain" ]]; then
        llama_err "检测到未提交的更改，请先处理后再更新:"
        printf '%s\n' "$porcelain"
        return 1
    fi
    return 0
}

# --- Git 操作 ------------------------------------------------
# Usage: _pr_git_net <git-args...>
# 带低速保护的网络 git 调用（与 update.sh 的 _git_net 同一对 config.sh
# 常量；形制用 -c 配置而非 env——本脚本调用点已按 -C 目标自由组合）：
# 对端半挂起（连接建立但不响应）时中止传输。clone 是数百 MB 的首次大
# 下载，半挂起不加保护会无限期挂起前台终端。
_pr_git_net() {
    git \
        -c http.lowSpeedLimit="${GIT_HTTP_LOW_SPEED_LIMIT}" \
        -c http.lowSpeedTime="${GIT_HTTP_LOW_SPEED_TIME}" \
        "$@"
}

# Usage: _fetch_pr_head
# 直接从规范上游拉取 PR head 到本地分支 pr-<N>（不依赖 origin 配置），
# 并以 + 强制更新该本地分支以跟随 PR 的新提交。
_fetch_pr_head() {
    local branch
    branch=$(_pr_branch "$pr_number")
    llama_info "拉取 PR #${pr_number} head（refs/pull/${pr_number}/head）..."
    local fetch_rc=0
    _pr_git_net -C "$pr_src" \
        fetch "$REPO_URL" "+refs/pull/${pr_number}/head:refs/heads/${branch}" || fetch_rc=$?
    if [[ "$fetch_rc" -ne 0 ]]; then
        llama_err "拉取 PR head 失败 (退出码: ${fetch_rc})"
        llama_detail "请确认 PR #${pr_number} 存在且网络可访问"
        return 1
    fi
    return 0
}

# Usage: _resolve_pr_sha
# 输出 PR 本地跟踪分支当前指向的 commit SHA。
_resolve_pr_sha() {
    local branch
    branch=$(_pr_branch "$pr_number")
    git -C "$pr_src" rev-parse --verify --quiet "refs/heads/${branch}^{commit}"
}

# Usage: _checkout_pr_sha <sha>
_checkout_pr_sha() {
    local sha="$1"
    local checkout_rc=0
    git -C "$pr_src" checkout --quiet --detach "$sha" || checkout_rc=$?
    if [[ "$checkout_rc" -ne 0 ]]; then
        llama_err "检出 PR commit 失败 (退出码: ${checkout_rc}): ${sha}"
        return 1
    fi
    return 0
}

# --- 构建 ----------------------------------------------------
# Usage: _run_build <incremental 0|1>
_run_build() {
    local incremental="$1"
    local lock_file
    lock_file=$(_pr_lock_file "$pr_number")
    local -a build_args=()
    if [[ "$incremental" -eq 1 ]]; then
        build_args+=("-i")
    fi

    llama_step "构建隔离环境 PR #${pr_number}"
    llama_detail "源码: ${pr_src}"
    llama_detail "构建: ${pr_src}/build"
    llama_detail "锁:   ${lock_file}"

    # 流式输出：不捕获 build.sh 输出（长时编译需要可见进度）
    # 注入必须经 env 而非命令前缀赋值：config.sh 把 LOCK_FILE 声明为 readonly，
    # bash 拒绝对 readonly 变量做前缀赋值（报 "readonly variable"；本脚本的
    # set -e 下直接以退出码 1 中止，build.sh 根本不会启动——此前三个子命令全都
    # 无法构建，已实证）。env 的 NAME=VALUE 只是普通参数，不受 readonly 限制
    # BUILD_BIN_DIR/BUILD_STAMP 一并注入：config.sh 以 ${VAR:-默认} 接受环境覆盖，
    # 用户为自定义主环境布局 export 过它们时，只注入 BUILD_DIR 会让 PR 构建继承
    # 主环境的路径——验证的是主环境二进制、stamp 写进主环境（已实证）
    local build_rc=0
    env LLAMA_CPP_SRC="$pr_src" \
        BUILD_DIR="${pr_src}/build" \
        BUILD_BIN_DIR="${pr_src}/build/bin" \
        BUILD_STAMP="${pr_src}/build/.build-stamp" \
        LOCK_FILE="$lock_file" \
        bash "${SCRIPT_DIR}/build.sh" ${build_args[@]+"${build_args[@]}"} || build_rc=$?
    if [[ "$build_rc" -ne 0 ]]; then
        llama_err "构建失败 (退出码: ${build_rc})"
        return "$build_rc"
    fi

    llama_ok "PR #${pr_number} 隔离环境构建完成"
    llama_detail "二进制目录: ${pr_src}/build/bin"
    return 0
}

# --- 子命令 --------------------------------------------------
# Usage: _cmd_create
_cmd_create() {
    if [[ -e "$pr_src" ]]; then
        if [[ -d "$pr_src" ]] && [[ -z "$(ls -A "$pr_src" 2>/dev/null)" ]]; then
            llama_info "目标目录为空，将直接克隆到: ${pr_src}"
        else
            llama_err "目标目录已存在且非空: ${pr_src}"
            llama_detail "如需更新已有环境，请使用: bash $(basename "$0") update ${pr_number}"
            return 1
        fi
    fi

    local seed="${LLAMA_CPP_SRC:-}"
    local clone_url="$REPO_URL"
    # rev-parse 而非 [[ -d .git ]]：种子为 worktree 检出时 .git 是文件
    if [[ -n "$seed" ]] && git -C "$seed" rev-parse --git-dir >/dev/null 2>&1; then
        clone_url="$seed"
        llama_info "从本地仓库克隆（种子: ${seed}）"
    else
        llama_info "从上游克隆: ${REPO_URL}"
    fi

    local clone_rc=0
    _pr_git_net clone -- "$clone_url" "$pr_src" || clone_rc=$?
    if [[ "$clone_rc" -ne 0 ]]; then
        llama_err "克隆失败 (退出码: ${clone_rc})"
        return 1
    fi

    local remote_rc=0
    git -C "$pr_src" remote set-url origin "$REPO_URL" || remote_rc=$?
    if [[ "$remote_rc" -ne 0 ]]; then
        llama_err "设置 origin 失败 (退出码: ${remote_rc})"
        return 1
    fi

    # 克隆成功后的 git 阶段与 update 同理持 PR 锁（并发的 update/build 可能已在操作
    # 同一目录）；失败时目录保留（源码树完整，可直接续建），指引续建/重来两条路——
    # 否则 re-run create 会因目录非空被拒且无出路
    local git_rc=0
    _create_checkout_pr_head || git_rc=$?
    llama_release_lock
    if [[ "$git_rc" -ne 0 ]]; then
        _create_resume_hint
        return 1
    fi

    _run_build 0
}

# Usage: _acquire_pr_lock
# 取 PR 独立锁（与注入给 build.sh 的是同一个文件）。持锁阶段结束后调用方必须
# llama_release_lock——build.sh 子进程取的是同一把锁，不释放则其取锁必然失败
_acquire_pr_lock() {
    llama_acquire_lock "$(_pr_lock_file "$pr_number")"
}

# Usage: _create_checkout_pr_head
# create 克隆成功后的 git 阶段（持 PR 锁）：fetch PR head 并检出。
# 返回 0 成功、1 失败；调用方负责 llama_release_lock。
_create_checkout_pr_head() {
    _acquire_pr_lock || return 1
    if ! _fetch_pr_head; then
        return 1
    fi
    local sha
    if ! sha=$(_resolve_pr_sha); then
        llama_err "无法解析 PR head commit"
        return 1
    fi
    llama_info "检出 PR head: ${sha}"
    _checkout_pr_sha "$sha" || return 1
    return 0
}

# Usage: _create_resume_hint
# create 在克隆成功后失败时打印续建指引：保留的目录经 update 即可完成
# fetch + checkout + 构建，无需整份重新克隆。
_create_resume_hint() {
    llama_detail "隔离环境目录已保留: ${pr_src}"
    llama_detail "续建: bash $(basename "$0") update ${pr_number}；或删除该目录后重新 create"
}

# Usage: _detach_if_on_pr_branch
# 当前 HEAD 就在脚本自建的 pr-<N> 分支上时（用户为调试切上去过），先脱离到同一
# commit 的 detached HEAD：git 拒绝 fetch 更新"已检出的分支"（refusing to fetch
# into branch ... checked out），其报错会被 _fetch_pr_head 那条与网络/PR 号相关的
# 提示误导。调用前提是工作区已确认干净，detached HEAD 本就是本脚本的稳态。
_detach_if_on_pr_branch() {
    local branch head_ref sha
    branch=$(_pr_branch "$pr_number")
    head_ref=$(git -C "$pr_src" symbolic-ref --quiet HEAD 2>/dev/null || true)
    if [[ "$head_ref" == "refs/heads/${branch}" ]]; then
        llama_info "当前在分支 ${branch} 上（fetch 不能更新已检出分支），先脱离为 detached HEAD"
        sha=$(git -C "$pr_src" rev-parse HEAD) || return 1
        _checkout_pr_sha "$sha" || return 1
    fi
    return 0
}

# Usage: _update_pr_worktree
# update 的 git 阶段：取 PR 锁 → fetch PR head → 有变化时检出新 head。
# 持锁范围必须覆盖 fetch 与 checkout：此前二者在锁外执行，同一 PR 的另一次
# update 可以在 build.sh 持锁编译期间切换共享的源码树——运行中的 ninja 不会察觉
# 源码被换，产出混合版本的二进制并盖上新 head 的 stamp（已实证）。
# 返回：0 = head 已切换（需要构建）；2 = head 未变化；1 = 失败。
# 调用方负责在返回后 llama_release_lock（build.sh 子进程自行取同一把锁）。
_update_pr_worktree() {
    # 只读预检查在取锁前做：拒绝路径不产生锁文件副作用
    _require_repo || return 1
    _require_clean_worktree || return 1
    _acquire_pr_lock || return 1
    _detach_if_on_pr_branch || return 1

    local old_sha new_sha
    old_sha=$(git -C "$pr_src" rev-parse HEAD 2>/dev/null || true)
    if [[ -z "$old_sha" ]]; then
        llama_err "无法读取当前 HEAD: ${pr_src}"
        return 1
    fi

    _fetch_pr_head || return 1
    new_sha=$(_resolve_pr_sha) || {
        llama_err "无法解析 PR head commit"
        return 1
    }

    if [[ "$new_sha" == "$old_sha" ]]; then
        llama_ok "已是最新 PR head: ${new_sha:0:12}"
        llama_detail "如需强制重建，请执行: bash $(basename "$0") build ${pr_number}"
        return 2
    fi

    llama_info "PR head 更新: ${old_sha:0:12} → ${new_sha:0:12}"
    _checkout_pr_sha "$new_sha" || return 1
    return 0
}

# Usage: _cmd_update
_cmd_update() {
    local phase_rc=0
    _update_pr_worktree || phase_rc=$?
    # git 阶段结束（无论成败）释放 PR 锁：后续 _run_build 由 build.sh 子进程取同一把锁
    llama_release_lock
    case "$phase_rc" in
        0) ;;
        2) return 0 ;;
        *) return 1 ;;
    esac
    _run_build 1
}

# Usage: _cmd_build
_cmd_build() {
    _require_repo || return $?
    _run_build "$pr_incremental" || return $?
    return 0
}

# Usage: _require_distinct_from_main_env
# 防误指主环境：--src 指向主源码树（LLAMA_CPP_SRC）时，update/build 会把
# 主环境源码切到 PR head 且绕过主环境锁（本脚本注入的是 PR 独立锁文件），
# 并发 update.sh 会与 PR 构建交错修改同一棵树。realpath 归一化（-m 允许
# 目标尚不存在）后再比较，尾随斜杠/相对路径/symlink 不绕过；realpath
# 缺失时降级为字符串比较（保守：仅拦截字面相同）。
_require_distinct_from_main_env() {
    local main_src="${LLAMA_CPP_SRC:-}"
    [[ -n "$main_src" ]] || return 0
    local pr_real="$pr_src" main_real="$main_src"
    if command -v realpath >/dev/null 2>&1; then
        pr_real=$(realpath -m -- "$pr_src" 2>/dev/null) || pr_real="$pr_src"
        main_real=$(realpath -m -- "$main_src" 2>/dev/null) || main_real="$main_src"
    fi
    if [[ "$pr_real" == "$main_real" ]]; then
        llama_err "--src 不能指向主源码树 (LLAMA_CPP_SRC): ${pr_src}"
        llama_detail "PR 隔离环境须使用独立目录（默认: $(_default_pr_src "$pr_number")）"
        return 1
    fi
    return 0
}

# --- 主逻辑 --------------------------------------------------
main() {
    local parse_rc=0
    _parse_args "$@" || parse_rc=$?
    if [[ "$parse_rc" -eq 2 ]]; then
        llama_safe_exit 0
    elif [[ "$parse_rc" -ne 0 ]]; then
        llama_safe_exit 1
    fi

    if [[ -z "$pr_src" ]]; then
        pr_src=$(_default_pr_src "$pr_number")
    fi
    _require_distinct_from_main_env || llama_safe_exit 1

    local rc=0
    case "$pr_command" in
        create) _cmd_create || rc=$? ;;
        update) _cmd_update || rc=$? ;;
        build)  _cmd_build  || rc=$? ;;
    esac
    llama_safe_exit "$rc"
}

if [[ "${_LLAMA_SOURCE_ONLY:-}" != "1" ]]; then
    main "$@"
    _main_rc=$?
    llama_return_or_exit "$_main_rc"
fi
