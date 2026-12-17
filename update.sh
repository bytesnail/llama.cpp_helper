#!/bin/bash
# ============================================================
# update.sh — llama.cpp 一键更新脚本
# 功能：查询 GitHub 最新发布版本 → 拉取 → 构建
# Usage: cd /path/to/llama.cpp_helper && bash update.sh [-p|--pre-release] [tag|commit]
# ============================================================

# 仅在正常执行时启用严格模式（为测试提取而 source 时不启用）
if [[ "${_LLAMA_SOURCE_ONLY:-}" != "1" ]]; then
    set -euo pipefail
fi

# 防止重复 source：与 common.sh/config.sh/run_env.sh 的 _LLAMA_*_SOURCED
# 守卫同款——同一 shell 二次 source 时 readonly SCRIPT_DIR 重复赋值会报
# "只读变量"错误（直接执行的进程每次全新，无此问题）
_LLAMA_UPDATE_SOURCED=${_LLAMA_UPDATE_SOURCED:-0}
if [[ "$_LLAMA_UPDATE_SOURCED" -eq 1 ]]; then
    return 0 2>/dev/null || true
fi
_LLAMA_UPDATE_SOURCED=1

# readlink -f 先解析符号链接：经符号链接调用（如 ~/.local/bin 里的包装链接、dotfiles
# 管理器做的链接）时，BASH_SOURCE[0] 是链接所在目录而非本项目目录，会找不到同目录的
# common.sh/config.sh（已实证）；非 GNU readlink（不支持 -f）时回退原始路径
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" >/dev/null && pwd)"
readonly SCRIPT_DIR
# 注意：此处内联初始化 SCRIPT_DIR，因为 source common.sh 需要它。
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/config.sh"

BUILD_SCRIPT="${SCRIPT_DIR}/build.sh"
readonly BUILD_SCRIPT
# --- 会话状态（C4：写入面收窄为具名入口）-----------------------
# 7 个脚本级全局，每个只有一个具名写入入口：
#   current_commit/current_tag/current_branch — _session_capture_current
#   release_tag/release_date                 — _session_set_target
#   need_source_update/skip_update           — _resolve_target（更新决策，两态显式写）
# 其余原脚本级全局已消除：短 SHA 由 _short_sha 现算（derive-don't-store），
# release_commit/release_url/actual_commit/actual_tag 改函数局部，
# target_version 改 main 局部经参数传递；fetcher 经 seam 返回 TAB 行（C5）。
# 上述不变量由 tests/test_smoke.bats 三个契约测试钉住。
# 另有 _interrupt_handling（中断处理函数的重入守卫，见 _cleanup_on_interrupt）：
# 供 trap handler 访问的脚本级状态，不属于更新会话状态。
current_commit=""
current_tag=""
current_branch=""
release_tag=""
release_date=""
need_source_update=1
skip_update=0
_interrupt_handling=0

# --- 帮助信息 ------------------------------------------------
# Usage: _show_help
_show_help() {
    llama_show_help \
        "$(basename "$0")" \
        "将 llama.cpp 更新到指定版本或最新 release，并自动重新构建。源码目录不存在/为空时自动从 GitHub 克隆（首次使用）。" \
        "  [tag|commit]       目标版本：release 标签或 7-40 位 commit SHA（缺省=最新正式 release）
  -p, --pre-release  最新版本查询范围含 pre-release（缺省仅正式 release）
  -h, --help         显示此帮助信息
      --version      显示版本信息" \
        "  bash update.sh                    # 更新到最新正式 release
  bash update.sh -p                  # 更新到最新版本（含 pre-release）
  bash update.sh b8941              # 更新到指定标签
  bash update.sh 1a2b3c4            # 更新到指定 commit（7-40 位 SHA）
  bash update.sh --help             # 显示帮助"
}

# --- 工具函数 ------------------------------------------------

# Usage: _short_sha <full_sha>
# 输出短 SHA（前 7 位）——派生现算，替代原 current_short/release_short
# 两个存储全局（derive-don't-store）。bash 子串对短字符串天然返回整串，
# 空输入输出空串。
_short_sha() {
    printf '%s\n' "${1:0:7}"
}

# Usage: _remote_repo_slug <url>
# 把 git 远程 URL 归一化为「host/owner/repo」小写形态，供 origin 比对使用。
# https / ssh:// / scp（git@host:owner/repo）、尾随 .git 与大小写差异都是
# 同一仓库的合法形态——裸字符串比较会把合法 SSH clone 误报为 fork
# （每次更新都警告，稀释真正 fork 告警的信号价值）。保留 host 段：
# 不同托管站（gitlab 等）的同名 owner/repo 仍须判为不一致。
# 解析不出 host 的本地路径原样返回（与预期 URL 不等 → 照常警告）。
# 带 userinfo 的形态（https://user:token@host/owner/repo，或经 url.<u>.insteadOf
# 配置注入）先剥掉 user:password@：否则首个冒号被当成 scp 分隔符改写，同一仓库的
# 带凭据形态永远不相等，每次更新都误报 fork。
_remote_repo_slug() {
    local url="${1%.git}"
    if [[ "$url" == *://* ]]; then
        local scheme="${url%%://*}" rest="${url#*://}"
        # @ 位于首个 / 之前才算 userinfo（路径里的 @ 不动）
        if [[ "${rest%%/*}" == *@* ]]; then
            rest="${rest#*@}"
        fi
        url="${scheme}://${rest}"
    fi
    url="${url#https://}"
    url="${url#http://}"
    url="${url#ssh://}"
    url="${url#git://}"
    url="${url/:/\/}"  # scp 形态 host:owner/repo → host/owner/repo（首个冒号）
    url="${url#git@}"
    printf '%s\n' "${url,,}"
}

# Usage: _redact_url <url>
# 抹去 URL 中的 userinfo（scheme://user:password@host/... → scheme://host/...），
# 供打印给用户/写入日志前使用：`git remote get-url origin` 原样返回内嵌凭据，并会
# 展开 url.<带凭据的 URL>.insteadOf 重写——.git/config 看着干净，输出里也可能带
# token（已实证）。无 scheme:// 前缀的形态（scp 风格 git@host:path）原样返回。
_redact_url() {
    sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)([^/]*)@#\1#' <<< "$1"
}

# Usage: _git_net <git-args...>
# 带低速保护的网络 git 调用统一入口：GIT_HTTP_LOW_SPEED_* 由 git 从环境
# 读取，半挂起（连接建立但对端不响应）时中止传输，而非无限期持锁阻塞
# 后续 build.sh/update.sh。此前 env 前缀在 4 个调用点逐字复制（靠人肉保持
# 同步）。定义行自带 git -C "$LLAMA_CPP_SRC"，天然满足 C3 逐行契约。
_git_net() {
    env GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT}" \
        GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME}" \
        git -C "$LLAMA_CPP_SRC" "$@"
}

# Usage: _clone_repo <url> <dest>
# 完整克隆 <url> 到 <dest>（首次安装场景，由 _ensure_source_repo 调用）。
# 低速保护与 _git_net 同源（同一对 config.sh 常量）：对端半挂起时中止传输。
# 不加 --quiet：clone 是数百 MB 的首次大下载，tty 下 git 自适应显示进度。
# 失败时目录清理由调用点负责（git 自身也会清理其创建的目录）。
# 注：clone 无法带 -C（dest 尚不存在）——C3 契约测试中的登记豁免行。
_clone_repo() {
    local url="$1"
    local dest="$2"
    llama_info "正在从 ${url} 克隆 llama.cpp 源码..."
    env GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT}" \
        GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME}" \
        git clone -- "$url" "$dest"
}

# Usage: _cleanup_clone_artifacts <path>
# 删除 clone 半成品目录，恢复"未安装"状态；目录不存在时静默通过。
# 安全不变量：仅可在 _ensure_source_repo 判定目录缺失/为空之后调用
# （目录内无用户数据），trap 注册窗口本身即该标记。
_cleanup_clone_artifacts() {
    local path="$1"
    if [[ -d "$path" ]]; then
        llama_warn "清理未完成的克隆目录: ${path}"
        rm -rf -- "$path"
    fi
}

# Usage: _ensure_lock_for_rollback
# 回滚修改源码树前的持锁策略（_build_with_rollback 与 _cleanup_on_interrupt
# 共用）：本进程已持锁（LOCK_FD 非空）则跳过；否则阻塞等待重取——重取
# 场景的持锁者通常是本进程自己的 build.sh 子进程（锁在启动子进程前已释
# 放给它）：中断/构建失败路径上子进程正在退出（trap 清理构建目录后即释
# 放，删除 GB 级目录在慢盘上可达分钟级），立即放弃会与仍在写 .build-stamp
# 的子进程并发回滚，可能把混合构建盖上旧 commit 的健康戳。
# 等待超时（子进程卡死/外部进程持锁）才降级为无锁回滚——"安全路径必须
# 执行"的原则不变，只是竞争窗口从常态缩到极端场景。
_ensure_lock_for_rollback() {
    if [[ -n "${LOCK_FD:-}" ]]; then
        return 0
    fi
    if ! llama_acquire_lock_wait 300; then
        llama_warn "等待锁超时，回滚将在无锁保护下进行"
    fi
}

# 捕获更新前 git 状态用于回滚——current_commit/current_tag/current_branch
# 三全局的唯一写入入口（C4）。
# Usage: _session_capture_current
_session_capture_current() {
    # rev-parse 失败必须显式 die（fail-closed 与 _check_local_repo 的 status
    # 守卫一致）：裸赋值在 main 顶层 set -e 下会无诊断中止，回滚锚点丢失
    # 的原因不可见
    current_commit=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD) \
        || llama_die "无法读取当前 commit（Git 仓库损坏？）: ${LLAMA_CPP_SRC}"
    # 无标签/无分支（detached HEAD）时留空串——原 "(无标签)" 哨兵字符串
    # 把显示文案与逻辑判断耦合（消费点需逐个过滤哨兵）
    current_tag=$(git -C "$LLAMA_CPP_SRC" describe --tags --exact-match 2>/dev/null || true)
    current_branch=$(git -C "$LLAMA_CPP_SRC" symbolic-ref --short HEAD 2>/dev/null || true)
}

# 记录目标版本——release_tag/release_date 两全局的唯一写入入口（C4）。
# Usage: _session_set_target <tag> [date]
_session_set_target() {
    release_tag="$1"
    release_date="${2:-}"
}

# 回滚到之前的状态
# Usage: _rollback
_rollback() {
    if [[ -z "${current_commit:-}" ]]; then
        llama_err "无法回滚：未保存原始 commit"
        return 1
    fi

    llama_warn "正在回滚到之前的版本..."
    local orig_short
    orig_short=$(_short_sha "$current_commit")
    local failed=0
    if ! git -C "$LLAMA_CPP_SRC" checkout "$current_commit" --quiet 2>/dev/null; then
        llama_err "checkout 失败: 无法恢复到 ${orig_short}"
        failed=1
    fi
    # 清理回滚后可能出现的旧子模块残留
    # || true：清理失败（索引不可读）保守不删除，不阻断回滚主流程
    if [[ "$failed" -eq 0 ]]; then
        _cleanup_stale_submodules || true
    fi
    # --init 与 _update_source 对齐：回滚目标可能含从未初始化的子模块，
    # plain update 对未初始化子模块静默跳过且退出 0（已实证）——会谎报
    # "已回滚"成功。低速保护与 fetch 一致（网络克隆子模块时防半挂起）
    if ! _git_net submodule update --init --recursive --quiet 2>/dev/null; then
        llama_warn "子模块回滚不完全，可能需要手动处理"
        failed=1
    fi
    if [[ "$failed" -eq 0 ]]; then
        llama_ok "已回滚到 ${orig_short}"
    fi
    # 分支恢复独立于 checkout/子模块操作的成功与否：即使回滚部分失败，
    # 恢复原始分支名也有助于用户手动恢复
    # （detached HEAD 更难理解）。
    if [[ -n "${current_branch:-}" ]]; then
        if ! git -C "$LLAMA_CPP_SRC" checkout "$current_branch" --quiet 2>/dev/null; then
            llama_warn "无法恢复到原始分支: ${current_branch}（当前处于 detached HEAD）"
        fi
    fi
    return "$failed"
}

# 中断恢复 trap — 在 SIGINT/SIGTERM/SIGHUP 时恢复更新前状态
# 退出码由注册点按信号显式传入（130=128+2 SIGINT，143=128+15 SIGTERM，
# 129=128+1 SIGHUP），与 build.sh 的分信号 trap 形态一致——监管方（systemd/timeout/CI）
# 据 143 vs 130 区分超时终止与用户中断
# Usage: _cleanup_on_interrupt [exit_code]
_cleanup_on_interrupt() {
    local exit_code="${1:-130}"
    # 重入守卫：trap 保持武装期间再次到达的信号，会在当前前台命令结束时就地重入
    # 本函数（bash 5.2 实测）——嵌套调用直接返回，由首次调用继续完成回滚
    if [[ "${_interrupt_handling:-0}" -eq 1 ]]; then
        return 0
    fi
    _interrupt_handling=1
    llama_warn "更新被中断，正在恢复..."
    # 此处不能先 llama_cleanup_trap 解除 trap：回滚要执行 git checkout / submodule
    # update / 等锁，期间再按一次 Ctrl-C，解除后的信号按默认处置直接杀死脚本，
    # 回滚停在中途且没有任何提示（已实证）。改为屏蔽终止信号直至退出，让回滚这条
    # 安全路径完整执行（llama_safe_exit 末尾仍会重置 trap）；构建子进程的停止经
    # _llama_stop_child 显式转发信号，不受屏蔽影响
    trap '' SIGINT SIGTERM SIGHUP
    if [[ -n "${_long_child_pid:-}" ]]; then
        _llama_stop_child "$_long_child_pid" "$exit_code"
        _long_child_pid=""
    fi
    # 复用 _rollback 完整逻辑（含子模块残留清理与分支恢复）——原内联子集
    # 缺少 _cleanup_stale_submodules，与显式回滚的行为已发生漂移
    if [[ -n "${current_commit:-}" ]]; then
        # 与 _build_with_rollback 同一不变量：回滚修改源码树前须持有锁。
        # LOCK_FD 非空说明本进程仍持锁（_update_source 阶段中断）；
        # 为空说明锁已释放（构建阶段中断，build.sh 子进程可能正持有），
        # 尝试重取——取锁失败不阻塞回滚（安全路径必须执行）
        _ensure_lock_for_rollback
        _rollback || true
    fi
    llama_safe_exit "$exit_code"
}

# Usage: _cleanup_on_clone_interrupt [exit_code]
# clone 期间专用的中断清理（注册/解除均在 _ensure_source_repo 内）：
# 清理半成品目录后按信号语义退出（129/130/143，与 _cleanup_on_interrupt 同形态）。
_cleanup_on_clone_interrupt() {
    local exit_code="${1:-130}"
    llama_warn "克隆被中断，正在清理..."
    # 删除半成品目录期间屏蔽终止信号，避免 rm -rf 被再次到达的信号打断
    trap '' SIGINT SIGTERM SIGHUP
    _cleanup_clone_artifacts "$LLAMA_CPP_SRC"
    llama_safe_exit "$exit_code"
}

# Usage: _path_abs_lexical <path>
# 把路径解析为绝对词法路径：相对路径以 PWD 为基准，折叠 "." 与 ".." 段；不解析
# 符号链接、不要求路径存在（目标目录可能已被删除）。仅用于前缀归属判断。
_path_abs_lexical() {
    local path="$1" out="" comp
    if [[ "$path" != /* ]]; then
        path="${PWD}/${path}"
    fi
    while [[ -n "$path" ]]; do
        comp="${path%%/*}"
        if [[ "$path" == */* ]]; then
            path="${path#*/}"
        else
            path=""
        fi
        case "$comp" in
            ''|.) ;;
            ..) out="${out%/*}" ;;
            *) out="${out}/${comp}" ;;
        esac
    done
    printf '%s\n' "${out:-/}"
}

# Usage: _cleanup_stale_submodules
# 清理"旧版本遗留"的子模块目录。安全契约（任一不满足即跳过，保守不删除）：
#   1. 白名单必须成功构建——git ls-files 失败时 return 1，绝不按空白名单删除
#   2. gitdir 指针必须指向本仓库自己的 .git/modules/ 之下——worktree 的 .git 文件
#      指向 .git/worktrees/，未跟踪的用户 worktree 不是子模块残留；树内未跟踪的
#      嵌套仓库（用户克隆进来的另一个项目）的子模块指向那个仓库自己的 .git/modules/，
#      同样不是本仓库的残留（未跟踪文件经 _check_local_repo 的
#      --untracked-files=no 显式放行，清理不得删除）
_cleanup_stale_submodules() {
    local -A expected_paths
    local path
    # ls-files --stage 的路径段以 TAB 分隔：必须用 TAB 切分提取完整路径。
    # 原 awk '{print $NF}' 按空白分词，含空格的子模块路径被截断后
    # 查不到 expected_paths，合法子模块会被误判为残留并 rm -rf（已实证）
    # core.quotePath=false：非 ASCII 路径默认被 C 引用转义（如 "vendor/中文"），
    # 与 find 输出的原始路径永不匹配，同样会把合法子模块误判为残留（已实证）
    # 先落变量再查退出码：进程替换的失败不传播（set -e/pipefail 均不可见），
    # 静默空表会把全部子模块误判为残留（已实证）
    local ls_files_out
    if ! ls_files_out=$(git -C "$LLAMA_CPP_SRC" -c core.quotePath=false ls-files --stage 2>/dev/null); then
        llama_warn "无法读取 Git 索引（ls-files 失败），跳过子模块残留清理（保守不删除）"
        return 1
    fi
    while IFS= read -r path; do
        expected_paths["$path"]=1
    done < <(sed -n 's/^160000 [0-9a-fA-F]\{40\} [0-9]\t//p' <<< "$ls_files_out")

    local stale_count=0
    local gitlink mod_dir
    # 不深入当前子模块内部：顶层 gitlinks 之外的嵌套子模块 .git 会被误判为残留
    # ${expected_paths[@]+...} 防护：无 160000 条目（无子模块仓库的常态）时
    # expected_paths 为空，"${!expected_paths[@]}" 裸展开在 Bash ≤4.3 + set -u
    # 下报 unbound variable（4.4 才修复，common.sh 空数组防护同款）——函数中止
    # 被调用点 || true 吞掉，残留清理静默整体跳过。注意防护须以值展开判定
    # （${arr[@]+...}），"${!arr[@]+...}" 会被 bash 当作间接展开二次求值
    local -a find_prune_args=()
    for path in ${expected_paths[@]+"${!expected_paths[@]}"}; do
        find_prune_args+=(-path "${LLAMA_CPP_SRC}/${path}" -prune -o)
    done
    while IFS= read -r gitlink; do
        gitlink="${gitlink#"${LLAMA_CPP_SRC}"/}"
        mod_dir="$(dirname "$gitlink")"
        # 使用 ${arr[k]+x} 而非 [[ -v arr[k] ]]：后者对关联数组元素的支持
        # 需要 Bash 4.3+，而本项目声明支持 Bash 4.2（4.2 上 -v 恒为假，
        # 会导致 continue 被跳过、误删合法子模块）。
        if [[ -n "${expected_paths[$mod_dir]+x}" ]]; then
            continue
        fi
        local gitdir_target gitdir_abs
        gitdir_target=$(sed -n 's/^gitdir: //p' "${LLAMA_CPP_SRC}/${gitlink}" 2>/dev/null || true)
        case "$gitdir_target" in
            */.git/modules/*) ;;
            *) continue ;;  # 非子模块 gitdir（worktree/空文件等）——不删除
        esac
        # 指针必须落在本仓库自己的 .git/modules/ 之内：上面的模式对任何仓库的子模块
        # 都成立——嵌套仓库里已初始化的子模块同样写着 gitdir: ../.git/modules/<name>，
        # 仅凭模式会把它的子模块工作树（含本地修改）当作残留 rm -rf。相对指针以该
        # .git 文件所在目录为基准解析；绝对指针（旧版 git 写入的形态）原样规范化
        if [[ "$gitdir_target" == /* ]]; then
            gitdir_abs=$(_path_abs_lexical "$gitdir_target")
        else
            gitdir_abs=$(_path_abs_lexical "${LLAMA_CPP_SRC}/${mod_dir}/${gitdir_target}")
        fi
        case "$gitdir_abs" in
            "${LLAMA_CPP_SRC}/.git/modules/"*) ;;
            *) continue ;;  # 指向其他仓库的 .git/modules——不是本仓库的残留
        esac
        llama_info "清理旧子模块残留: ${mod_dir}"
        # shellcheck disable=SC2115
        rm -rf "${LLAMA_CPP_SRC}/${gitlink}" "${LLAMA_CPP_SRC}/${mod_dir}"
        local git_modules_dir="${LLAMA_CPP_SRC}/.git/modules/${mod_dir}"
        if [[ -d "$git_modules_dir" ]]; then
            rm -rf "$git_modules_dir"
            llama_detail "清理 .git/modules: ${mod_dir}"
        fi
        ((stale_count++)) || true  # || true：set -e 下 ((0)) 退出码为 1
    done < <(find "$LLAMA_CPP_SRC" -path "${LLAMA_CPP_SRC}/build" -prune -o \
                -path "${LLAMA_CPP_SRC}/.git" -prune -o \
                ${find_prune_args[@]+"${find_prune_args[@]}"} \
                -type f -name '.git' -print)

    if [[ "$stale_count" -gt 0 ]]; then
        llama_ok "旧子模块清理完成 (${stale_count} 个)"
    fi
}

# Usage: _parse_release_json <field1> [field2] ...
# 单次 python3 调用提取多个 JSON 字段，TAB 分隔输出到一行。
# 供两个 fetcher 复用：原实现每字段起一个 python3 进程（共 4 次 fork）。
# release 字段值（tag/SHA/ISO 日期/URL）不含 TAB 与换行，TAB 分隔安全。
_parse_release_json() {
    python3 -c 'import json,sys
d = json.load(sys.stdin)
print("\t".join(str(d[k]) for k in sys.argv[1:]))' "$@"
}

# Usage: _pick_latest_release <draft_key> <date_key> <field_key>...
# 通用选择器：stdin 为 release 对象数组 JSON，滤除 draft 后按发布时间取
# 最新（同格式 ISO8601 字典序=时间序，不依赖服务端排序），输出该对象中
# <field_key>... 各字段值（TAB 分隔）。无可选 release（全 draft/空数组）时
# 返回 1，由 adapter 转为失败回退。
# gh 路径（camelCase 字段）与 REST 路径（snake_case 字段）共用同一选择
# 核心，字段名差异经参数映射——滤 draft/取最新的逻辑单点维护，防止两条
# 路径的行为漂移。值为 dict 时取其 "sha" 成员：仅 REST 的 target_commitish
# 存在此形态（实测为字符串 SHA，2026-09 实证；保留兼容以防 API 回归），
# 对字符串字段该归一化是无操作。
_pick_latest_release() {
    python3 -c 'import json,sys
draft_key, date_key = sys.argv[1], sys.argv[2]
fields = sys.argv[3:]
rs = [r for r in json.load(sys.stdin) if not r.get(draft_key)]
if not rs:
    sys.exit(1)
r = max(rs, key=lambda x: x.get(date_key) or "")
def val(f):
    v = r.get(f) or ""
    return v.get("sha", "") if isinstance(v, dict) else str(v)
print("\t".join(val(f) for f in fields))' "$@"
}

# Usage: _pick_latest_release_tag
# gh 列表路径的选择器（_pick_latest_release 的 camelCase 映射）：输出
# 选中 release 的 tagName。
# 字段名 tagName/isDraft/publishedAt 是 gh --json 的契约常量。
_pick_latest_release_tag() {
    _pick_latest_release isDraft publishedAt tagName
}

# Usage: _pick_latest_release_rest
# REST 列表路径的选择器+格式器（_pick_latest_release 的 snake_case 映射）：
# 输出与 _parse_release_json 相同形态的 TAB 行（tag/commit/date/url）。
_pick_latest_release_rest() {
    _pick_latest_release draft published_at tag_name target_commitish published_at html_url
}

# Usage: _print_success_summary <source_updated> <current_ver> <target_ver> <release_date>
_print_success_summary() {
    local source_updated="$1"
    local current_ver="$2"
    local target_ver="$3"
    local release_date="$4"

    echo
    echo "=========================================="
    if [[ "$source_updated" -eq 1 ]]; then
        echo "  llama.cpp 更新并构建完成！"
    else
        echo "  构建完成！"
    fi
    echo "=========================================="
    echo
    if [[ "$source_updated" -eq 1 ]]; then
        echo "  更新: ${current_ver} → ${target_ver}"
        echo "  版本: ${target_ver}"
        if [[ -n "$release_date" ]]; then
            echo "  发布: ${release_date}"
        fi
    else
        echo "  版本: ${current_ver}"
        echo "  状态: 重新构建完成"
        # 回滚重建路径会把失败目标版本经此参数传入，不应静默丢弃
        if [[ -n "$target_ver" ]]; then
            echo "  备注: ${target_ver}"
        fi
    fi
    echo
    # BUILD_BIN_DIR 由 config.sh 无条件定义（本脚本顶部恒 source），无回退
    llama_print_run_examples "$BUILD_BIN_DIR"
}

# --- GitHub API 查询 -----------------------------------------
# C5：_fetch_latest_release 是 release 查询的唯一显式 seam——gh/curl 选择
# 逻辑收在其内部，adapter 退到幕后。seam 与 adapter 的 stdout 契约：成功时
# 仅输出一行 TAB 分隔的 tag/commit/date/url（_parse_release_json 形态），
# 失败时返回非零且 stdout 无输出；一切日志走 stderr（>&2），调用点用
# parsed=$(_fetch_latest_release) 捕获时不会混入日志。

# Usage: _fetch_latest_release [include_prerelease] [curl_tmp_file]
# 显式 seam：gh 可用时先走 gh adapter（失败回退 curl），否则直接 curl adapter。
# [curl_tmp_file]：调用方（_resolve_target）在父 shell 创建并登记给退出漏斗的临时
# 文件，原样转给 curl adapter——本 seam 在命令替换的子 shell 里运行，子 shell 内的
# 任何登记对父 shell 的 llama_safe_exit 都不可见。
# include_prerelease=1 时目标为最新版本含 pre-release（列表端点滤 draft 后
# 自选最新）；缺省/0 为最新正式 release（GitHub "Latest" 语义：排除
# pre-release 与 draft），两条路径均不改缺省行为。
# 不预检 gh auth status：未登录时 gh release view 同样失败并落入回退路径，
# 预检不改变结果却多付一次完整 API RTT（实测约 0.8s）。
_fetch_latest_release() {
    local include_prerelease="${1:-0}"
    if command -v gh &>/dev/null; then
        if _fetch_latest_release_gh "$include_prerelease"; then
            return 0
        fi
        llama_warn "gh 查询失败（未登录或网络问题），回退到 curl" >&2
    else
        llama_warn "gh 未安装，使用 curl 直接访问 API" >&2
    fi
    _fetch_latest_release_curl "$include_prerelease" "${2:-}"
}

# Usage: _fetch_latest_release_gh [include_prerelease]
# gh adapter：成功输出 TAB 行，失败返回 1（不写任何全局）。
# include_prerelease=1 走两步：gh release list --json 不提供 targetCommitish
# 字段，先经 _pick_latest_release_tag 选出 tag，再 view 取完整四字段——
# 输出契约与缺省模式一致；选择失败（含全 draft）即整体失败。
# 缺省单次 view（GitHub "Latest" 排除 pre-release/draft）。
_fetch_latest_release_gh() {
    local include_prerelease="${1:-0}"
    local json
    if [[ "$include_prerelease" == "1" ]]; then
        # limit 20：覆盖近期发布节奏下的 draft 噪音即可
        if ! json=$(gh release list --repo "$REPO" --limit 20 --json tagName,isDraft,publishedAt 2>/dev/null); then
            return 1
        fi
        local pre_tag
        if ! pre_tag=$(printf '%s' "$json" | _pick_latest_release_tag); then
            return 1
        fi
        if [[ -z "$pre_tag" ]]; then
            return 1
        fi
        if ! json=$(gh release view "$pre_tag" --repo "$REPO" --json tagName,targetCommitish,publishedAt,url 2>/dev/null); then
            return 1
        fi
    else
        if ! json=$(gh release view --repo "$REPO" --json tagName,targetCommitish,publishedAt,url 2>/dev/null); then
            return 1
        fi
    fi
    printf '%s' "$json" | _parse_release_json tagName targetCommitish publishedAt url
}

# Usage: _fetch_latest_release_curl [include_prerelease] [tmp_file]
# curl adapter：成功输出 TAB 行，失败返回 1（不写任何全局）。
# [tmp_file] 给定时直接使用且不删除（由调用方在命令替换返回后清理，查询期间被
# 中断则由父 shell 的退出漏斗清理）；没给（直接调用/测试）时自建自清。
_fetch_latest_release_curl() {
    local include_prerelease="${1:-0}"
    local tmp="${2:-}"
    local owns_tmp=0
    if ! command -v curl &>/dev/null; then
        llama_err "需要 curl 命令，请先安装"
        return 1
    fi

    # include_prerelease=1 用列表端点自选（latest 端点恒排除 pre-release）；
    # per_page=20 与 gh 侧 --limit 20 对齐
    local api_url
    if [[ "$include_prerelease" == "1" ]]; then
        api_url="https://api.github.com/repos/${REPO}/releases?per_page=20"
    else
        api_url="https://api.github.com/repos/${REPO}/releases/latest"
    fi
    if [[ -z "$tmp" ]]; then
        # mktemp 失败必须显式诊断：本函数经 if 条件调用（_fetch_latest_release →
        # _resolve_target），函数体内 set -e 失效——裸赋值失败后空 tmp 会让后续
        # curl 写空路径失败，把临时文件故障误诊为网络问题（与 common.sh 的
        # mktemp || var="" 防护契约对齐；此处无临时文件无法工作，直接返回失败）
        tmp=$(mktemp "${TMPDIR:-/tmp}/llama_release.XXXXXX.json" 2>/dev/null) || {
            llama_err "无法创建临时文件（${TMPDIR:-/tmp} 不可写或空间不足？）"
            return 1
        }
        owns_tmp=1
    fi
    # 注意：此处不使用 RETURN trap 清理 $tmp —— bash 的 RETURN trap 不限定于
    # 当前函数，设置后会持续到脚本结束并在其后每个函数返回时触发（全局泄漏，
    # 还会覆盖其它 RETURN trap）。自建的临时文件在每条退出路径显式删除；调用方
    # 提供的由调用方负责（父 shell 的 _LLAMA_RUN_SILENT_TMP 登记）。

    local http_code
    http_code=$(curl -sL --connect-timeout "${CURL_CONNECT_TIMEOUT}" --max-time "${CURL_MAX_TIME}" \
        -o "$tmp" -w "%{http_code}" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "$api_url") || { _release_tmp_cleanup "$tmp" "$owns_tmp"; return 1; }

    if [[ "$http_code" != "200" ]]; then
        llama_err "GitHub API 请求失败 (HTTP ${http_code})"
        if [[ -s "$tmp" ]]; then
            cat "$tmp" >&2 || true
        fi
        _release_tmp_cleanup "$tmp" "$owns_tmp"
        return 1
    fi

    # 单次 python3 提取全部字段（原每字段一个进程，共 4 次 fork）；
    # 使用 stdin 重定向，避免路径注入到 Python 字符串中。
    # pre-release 模式由选择器从数组中选行并格式化，输出形态一致
    local parsed
    if [[ "$include_prerelease" == "1" ]]; then
        parsed=$(_pick_latest_release_rest < "$tmp") || { _release_tmp_cleanup "$tmp" "$owns_tmp"; return 1; }
    else
        parsed=$(_parse_release_json tag_name target_commitish published_at html_url < "$tmp") || { _release_tmp_cleanup "$tmp" "$owns_tmp"; return 1; }
    fi
    _release_tmp_cleanup "$tmp" "$owns_tmp"
    printf '%s\n' "$parsed"
}

# Usage: _release_tmp_cleanup <tmp> <owns_tmp 0|1>
# 删除 curl adapter 自建的临时文件；调用方提供的（<owns_tmp>=0）不动
_release_tmp_cleanup() {
    if [[ "$2" -eq 1 ]]; then
        rm -f -- "$1"
    fi
}

# Usage: _arm_readonly_traps
# 只读阶段（前置检查/release 查询，以及首装 clone 之后）的中断处置：干净退出——
# 源码尚未被触碰，无需回滚；但须经 llama_safe_exit 走统一退出漏斗（放锁 + 清理
# 已登记的临时文件），而不是被信号按默认处置直接杀死（release 查询期间中断曾把
# llama_release.*.json 遗留在 $TMPDIR，已实证）。_update_source 随后以
# _cleanup_on_interrupt 覆盖；不注册 _cleanup_on_interrupt 是刻意的——只读阶段
# 中断不应触发对未修改树的回滚
_arm_readonly_traps() {
    trap 'llama_safe_exit 130' SIGINT
    trap 'llama_safe_exit 143' SIGTERM
    trap 'llama_safe_exit 129' SIGHUP
}

# --- 子函数 --------------------------------------------------

# Usage: _parse_args <target_var> <pre_var> [args...]
# 解析命令行参数；目标版本（若有）经 printf -v 写入 <target_var>，
# pre-release 标志（-p/--pre-release）写入 <pre_var>（0/1）——均 C1
# out-param 模式，不写脚本级全局（C4）。选项与位置参数可任意顺序组合；
# 指定 tag/commit 时 pre-release 标志不影响结果（tag 直达，不走最新查询）。
# --help/--version 直接退出。
# 误用（缺失/非法变量名、保留前缀 _pa_）返回 2 大声失败。
# 内部局部变量一律 _pa_ 前缀：动态作用域下同名的函数内 local 会遮蔽
# 调用者变量，printf -v 曾会写到函数自己的 local 上（同 C1 的 _lrs_ 教训）
_parse_args() {
    local _pa_target_var="${1:-}"
    local _pa_pre_var="${2:-}"
    if ! _llama_validate_out_var "$_pa_target_var" "_pa_"; then
        llama_err "_parse_args: 非法或保留的结果变量名: ${_pa_target_var:-<缺失>}"
        return 2
    fi
    if ! _llama_validate_out_var "$_pa_pre_var" "_pa_"; then
        llama_err "_parse_args: 非法或保留的结果变量名: ${_pa_pre_var:-<缺失>}"
        return 2
    fi
    shift 2

    local _pa_target="" _pa_pre=0
    while (($# > 0)); do
        case "$1" in
            -h|--help)
                _show_help
                llama_safe_exit 0
                ;;
            --version)
                llama_show_version
                llama_safe_exit 0
                ;;
            -p|--pre-release)
                _pa_pre=1
                ;;
            -*)
                llama_die "未知选项: $1"
                ;;
            *)
                if [[ -n "$_pa_target" ]]; then
                    llama_warn "忽略额外参数: $1"
                else
                    _pa_target="$1"
                fi
                ;;
        esac
        shift
    done
    printf -v "$_pa_target_var" '%s' "$_pa_target"
    printf -v "$_pa_pre_var" '%s' "$_pa_pre"
}

# Usage: _ensure_source_repo [url]
# 首次安装场景：LLAMA_CPP_SRC 不存在或为空目录时自动克隆源码；
# 非空目录 no-op（后续 _check_local_repo 的 fail-closed 检查不变）。
# [url] 缺省 REPO_URL；参数主要为测试 seam（file:// 本地仓离线测试）。
_ensure_source_repo() {
    local url="${1:-$REPO_URL}"

    if [[ -d "$LLAMA_CPP_SRC" ]]; then
        # ls -A：空目录（无 . .. 以外条目）输出空；2>/dev/null 防 TOCTOU 竞态
        if [[ -n "$(ls -A "$LLAMA_CPP_SRC" 2>/dev/null)" ]]; then
            return 0  # 非空目录：no-op
        fi
        llama_info "源码目录为空: ${LLAMA_CPP_SRC}"
    else
        llama_info "源码目录不存在: ${LLAMA_CPP_SRC}"
    fi
    llama_info "首次使用，将自动克隆 llama.cpp 源码"

    # clone 最小依赖；完整工具检查在 _check_local_repo（幂等重复无害）
    llama_check_commands "git" "git" || llama_die "缺少 git，无法克隆源码"

    # 父目录必须存在：不自动 mkdir -p，防止在错误挂载点静默创建目录树
    local parent_dir
    parent_dir=$(dirname -- "$LLAMA_CPP_SRC")
    if [[ ! -d "$parent_dir" ]]; then
        llama_err "父目录不存在: ${parent_dir}"
        llama_die "请检查 LLAMA_CPP_SRC 路径拼写或挂载状态"
    fi
    llama_check_disk_space "$parent_dir" || llama_die

    # clone 期间的中断清理 trap：注册窗口即"目录内无用户数据"的安全标记，
    # clone 成功后立即解除（后续由 _update_source 注册 _cleanup_on_interrupt 接管）
    trap '_cleanup_on_clone_interrupt 130' SIGINT
    trap '_cleanup_on_clone_interrupt 143' SIGTERM
    trap '_cleanup_on_clone_interrupt 129' SIGHUP  # 终端关闭/SSH 断线

    local clone_rc=0
    llama_with_network_context "克隆 llama.cpp 源码" \
        _clone_repo "$url" "$LLAMA_CPP_SRC" || clone_rc=$?

    # clone 结束：回到只读阶段的中断处置（release 查询尚未开始）
    _arm_readonly_traps

    if [[ "$clone_rc" -ne 0 ]]; then
        _cleanup_clone_artifacts "$LLAMA_CPP_SRC"
        llama_die "克隆失败，已恢复到未安装状态"
    fi
    llama_ok "源码克隆完成"
}

# Usage: _normalize_src_path
# 入口初始化：把 LLAMA_CPP_SRC 统一解析为绝对路径（子 shell 内 cd，本进程
# cwd 不变），保证后续 git -C、find、build.sh 子进程看到一致的路径。
# 从 _check_local_repo 提出——检查函数不应带"就地改写配置全局"的隐性副作用。
_normalize_src_path() {
    local abs_src
    if ! abs_src="$(cd "$LLAMA_CPP_SRC" >/dev/null 2>&1 && pwd)"; then
        llama_die "无法解析 llama.cpp 仓库路径: ${LLAMA_CPP_SRC}"
    fi
    LLAMA_CPP_SRC="$abs_src"
}

# Usage: _check_local_repo
_check_local_repo() {
    llama_info "检查前置条件..."

    # if/else 而非 A && B || C：llama_ok 的 printf 失败会被 || 分支误判为检查失败
    if llama_check_commands \
        "git" "git" \
        python3 "python3" \
        flock "util-linux"; then
        llama_ok "基础工具检查通过"
    else
        llama_die "基础工具检查失败"
    fi

    llama_check_dir "$LLAMA_CPP_SRC" "llama.cpp 仓库" || llama_die
    llama_check_file "${LLAMA_CPP_SRC}/.git/config" "Git 仓库配置" || llama_die
    llama_check_file "$BUILD_SCRIPT" "构建脚本" || llama_die

    llama_info "检查本地仓库状态..."

    # LLAMA_CPP_SRC 已在 main 中经 _normalize_src_path 解析为绝对路径。
    # 本脚本不改变工作目录：所有 git 调用显式携带 -C "$LLAMA_CPP_SRC"，
    # 与调用者 cwd 解耦——由 tests/test_smoke.bats 的契约测试钉住该不变量。
    # --untracked-files=no：未跟踪文件（补丁/笔记/core dump）不会被 checkout
    # 触碰（git 自身也会拒绝覆盖），不应以"未提交的更改"为由阻断更新
    # git 失败必须 fail-closed：2>/dev/null 吞掉错误后空输出与"工作区干净"
    # 不可区分（此前 index 损坏/权限问题会静默跳过本守卫，与
    # llama_check_build_health 的 fail-closed 策略不一致——已实证）。
    # 对称地，stderr 也不能 2>&1 并入载荷：rc=0 时 git 仍可能打警告（如
    # core.excludesFile 不可读），并入会把干净工作区误判为"存在未提交的
    # 更改"而硬阻断更新（已实证）——stderr 单独落临时文件，仅用于诊断
    local porcelain status_err_file status_stderr="/dev/null"
    if status_err_file=$(mktemp "${TMPDIR:-/tmp}/llama_git_status.XXXXXX" 2>/dev/null); then
        status_stderr="$status_err_file"
    fi
    local git_status_rc=0
    porcelain=$(git -C "$LLAMA_CPP_SRC" status --porcelain --untracked-files=no 2>"$status_stderr") || git_status_rc=$?
    if [[ "$git_status_rc" -ne 0 ]]; then
        llama_err "无法读取 Git 仓库状态（status 命令失败）:"
        if [[ -n "$status_err_file" ]]; then
            llama_detail "$(cat "$status_err_file" 2>/dev/null || true)"
            rm -f "$status_err_file"
        fi
        llama_die "仓库状态检查失败，请先修复 Git 仓库"
    fi
    if [[ -n "$status_err_file" ]]; then
        # rc=0 但 stderr 非空属 git 警告：不阻断更新，但告知用户。
        # 注意措辞用 "Git status"（大写）：smoke 的 C3 契约测试按行匹配
        # 小写 "git " 裸调用，消息文本里的小写形态会被误判为违规
        if [[ -s "$status_err_file" ]]; then
            llama_warn "Git status 输出了警告: $(cat "$status_err_file" 2>/dev/null || true)"
        fi
        rm -f "$status_err_file"
    fi
    if [[ -n "$porcelain" ]]; then
        llama_err "检测到未提交的更改，请先处理后再更新:"
        # 复用上方已捕获的 $porcelain（--porcelain 与 --short 输出等价），
        # 避免对同一状态再 fork 一次 git status
        printf '%s\n' "$porcelain"
        llama_die "存在未提交的更改，请先处理后再更新"
    fi

    # 检查子模块中的未提交更改
    # 先完整收集输出再 grep：直接 foreach | grep -q 时，grep -q 提前退出
    # 会让 foreach 收到 SIGPIPE(141)，pipefail 下管线返回 141 → if 条件
    # 为假 → 多个子模块且靠前为脏时脏检查被静默跳过（已实证）
    # 内层区分退出码：diff --quiet 的 1（有差异）与 >1（错误，如 index
    # 损坏/dubious ownership）不可混为一谈——后者曾一律误报 DIRTY，
    # 用户按指引查 status 却看不到任何改动（已实证）。
    # 内层脚本必须是 POSIX sh：git submodule foreach 恒用 /bin/sh 执行
    # （Debian/Ubuntu 为 dash）——bashism `(( rc1 > 1 ))` 会被 dash 解析为
    # 嵌套子 shell + 重定向 `> 1`：报错被行尾 2>/dev/null 吞掉、两条件
    # 恒假、守卫静默失效，且在每个子模块根目录遗留名为 1 的垃圾文件
    # （已实证）。算术比较一律用 [ ] 测试。
    # 内层脚本保持与外层 git -C 同行：test_smoke 的 -C 契约按行检查，
    # foreach 内层裸调用（cwd 由 foreach 自身提供）靠同行放行
    local submodule_status foreach_rc=0
    # shellcheck disable=SC2016  # 单引号是刻意的：$rc1/$rc2 须在子模块的 /bin/sh 中求值，而非当前 shell
    submodule_status=$(git -C "$LLAMA_CPP_SRC" submodule foreach --quiet 'git diff --quiet 2>/dev/null; rc1=$?; git diff --cached --quiet 2>/dev/null; rc2=$?; if [ "$rc1" -gt 1 ] || [ "$rc2" -gt 1 ]; then echo ERROR; elif [ "$rc1" -ne 0 ] || [ "$rc2" -ne 0 ]; then echo DIRTY; fi' 2>/dev/null) || foreach_rc=$?
    # foreach 自身失败（子模块 gitdir 损坏等）同样按检查失败处理——
    # 外层 || true 曾把该失败整体吞掉，脏检查静默通过（已实证）
    if [[ "$foreach_rc" -ne 0 ]] || grep -q 'ERROR' <<< "$submodule_status"; then
        llama_err "无法读取子模块状态（Git 错误，非未提交的更改）:"
        git -C "$LLAMA_CPP_SRC" submodule foreach 'git status' 2>&1 || true
        llama_die "子模块状态检查失败，请先修复子模块仓库"
    fi
    if grep -q 'DIRTY' <<< "$submodule_status"; then
        llama_err "子模块中存在未提交的更改，请先处理后再更新:"
        git -C "$LLAMA_CPP_SRC" submodule foreach 'git status --short' 2>/dev/null || true
        llama_die "子模块中存在未提交的更改，请先处理后再更新"
    fi

    _session_capture_current

    local actual_remote
    actual_remote=$(git -C "$LLAMA_CPP_SRC" remote get-url origin 2>/dev/null || echo "")
    # 归一化后比较（_remote_repo_slug）：同一仓库的 SSH/scp/.git/大小写形态
    # 不再误报 fork；host 段保留，异站同名仓库仍照常警告
    local normalized_remote normalized_expected
    normalized_remote=$(_remote_repo_slug "$actual_remote")
    normalized_expected=$(_remote_repo_slug "$REPO_URL")
    if [[ "$normalized_remote" != "$normalized_expected" ]]; then
        llama_warn "远程 origin 与预期不一致"
        # 打印前抹去 userinfo：origin URL 可能内嵌访问令牌，或被 url.<u>.insteadOf
        # 重写注入令牌——`git remote get-url` 原样返回并展开重写，直接回显等于把
        # 令牌写进终端与重定向的日志（已实证）
        llama_detail "当前: $(_redact_url "$actual_remote")"
        llama_detail "预期: ${REPO_URL}"
        llama_warn "如果 origin 是 fork，可能无法获取上游最新 release"
    fi

    llama_ok "本地仓库状态正常"
    llama_detail "当前 Commit: $(_short_sha "$current_commit")"
    llama_detail "当前标签:    ${current_tag:-(无标签)}"
}

# Usage: _resolve_target [target_version] [include_prerelease]
# 解析目标版本（用户指定经参数传入，否则经 seam 查询最新 release——
# include_prerelease=1 时查询范围含 pre-release），
# 与当前版本对比后写入更新决策（need_source_update/skip_update——本函数
# 是两全局的唯一写入入口，两态显式写，可重入）。
_resolve_target() {
    # rel_commit/rel_url 仅本函数消费（版本对比与显示），保持局部；
    # release_tag/release_date 跨函数使用（构建摘要/恢复指引），
    # 经 _session_set_target 写入（唯一入口）
    local target_version="${1:-}"
    local include_prerelease="${2:-0}"
    local rel_commit="" rel_url="" rel_tag="" rel_date=""
    if [[ -n "$target_version" ]]; then
        rel_tag="$target_version"
        # 7-40 位 hex（短/完整 SHA）都写入 rel_commit：仅认 40 位会让
        # 下方"已是目标 commit"比较对用户指定的短 SHA 成为死代码——已在
        # 该 commit 上运行时仍全量 fetch+checkout+重建（与 _update_source
        # 的 7-40 位接受区间经 llama_is_commit_sha 保持同一规则）
        if llama_is_commit_sha "$target_version"; then
            rel_commit="$target_version"
        fi
        llama_info "使用用户指定的版本: ${rel_tag}"
    else
        if [[ "$include_prerelease" == "1" ]]; then
            llama_info "正在查询 GitHub 最新发布版本（含 pre-release）..."
        else
            llama_info "正在查询 GitHub 最新发布版本..."
        fi
        # C5：选择逻辑（gh→curl 回退）收在 seam 内部；此处只消费 TAB 行。
        # curl adapter 的临时文件必须由本 shell（父 shell）创建并登记给退出漏斗：
        # adapter 在命令替换的子 shell 里运行，在那里登记对 llama_safe_exit 不可见——
        # 查询期间被中断（只读阶段 trap → llama_safe_exit）时，
        # llama_release.*.json 仍会遗留在 $TMPDIR
        local parsed rel_tmp
        rel_tmp=$(mktemp "${TMPDIR:-/tmp}/llama_release.XXXXXX.json" 2>/dev/null) || {
            llama_err "无法创建临时文件（${TMPDIR:-/tmp} 不可写或空间不足？）"
            llama_die "无法获取最新版本信息"
        }
        _LLAMA_RUN_SILENT_TMP="$rel_tmp"
        if ! parsed=$(_fetch_latest_release "$include_prerelease" "$rel_tmp"); then
            rm -f -- "$rel_tmp"
            unset _LLAMA_RUN_SILENT_TMP
            llama_die "无法获取最新版本信息"
        fi
        rm -f -- "$rel_tmp"
        unset _LLAMA_RUN_SILENT_TMP
        IFS=$'\t' read -r rel_tag rel_commit rel_date rel_url <<< "$parsed"
        llama_ok "查询成功"
    fi
    _session_set_target "$rel_tag" "$rel_date"

    # 显示版本信息
    # bash 子串对短字符串天然返回整串；rel_commit 为空时 rel_short 亦为空，
    # 但下方两个消费点（对应 Commit 详情行、"已是最新"提示）均以 rel_commit
    # 非空为前提，空值不可达（原 :=unknown 默认值是死代码）
    local rel_short
    rel_short=$(_short_sha "$rel_commit")
    llama_detail "目标版本:    ${release_tag}"
    if [[ -n "$rel_commit" ]] && llama_is_full_commit_sha "$rel_commit"; then
        llama_detail "对应 Commit: ${rel_short} (${rel_commit})"
    fi
    if [[ -n "$rel_date" ]]; then
        llama_detail "发布时间:    ${rel_date}"
    fi
    if [[ -n "$rel_url" ]]; then
        llama_detail "发布页面:    ${rel_url}"
    fi

    # 版本对比
    llama_info "对比版本..."
    need_source_update=1
    skip_update=0
    if [[ "${current_tag}" = "${release_tag}" ]]; then
        # tag 名一致 ≠ commit 一致：上游重指标签（或本地残留同名旧标签）时，
        # 本地 refs/tags/<tag> 仍指旧 commit，名字短路会把用户钉在过期代码上
        # 并谎报"本地已在该版本"。比对本地与远端的 tag ref SHA（同一 tag 对象
        # 必然同一指向，无需解析 deref）：
        #   不等   → 保持 need_source_update=1，_update_source 的
        #            fetch --force --tags 会刷新本地标签并切到正确 commit
        #   查询失败/远端无此标签 → 降级按名字判定（用户指定 tag 的离线路径
        #            不被网络阻断），但警告——名字判定在 re-point 后不可信
        local local_tag_sha remote_tag_sha
        local_tag_sha=$(git -C "$LLAMA_CPP_SRC" rev-parse --verify --quiet "refs/tags/${release_tag}" 2>/dev/null || true)
        remote_tag_sha=$(_git_net ls-remote origin "refs/tags/${release_tag}" 2>/dev/null | awk 'NR==1 {print $1}' || true)
        if [[ -n "$remote_tag_sha" && "$local_tag_sha" != "$remote_tag_sha" ]]; then
            llama_warn "本地标签 ${release_tag} 与远端不一致（上游重指标签？），将刷新标签并更新"
        else
            if [[ -z "$remote_tag_sha" ]]; then
                llama_warn "无法比对远端标签（离线或 origin 不可达），按本地标签名判定"
            fi
            llama_ok "本地已在该版本 (${release_tag})，无需更新源码"
            need_source_update=0
        fi
    elif llama_is_commit_sha "$rel_commit" && [[ "$(git -C "$LLAMA_CPP_SRC" rev-parse --verify "${rel_commit}^{commit}" 2>/dev/null)" == "$current_commit" ]]; then
        # 一条路径同时覆盖完整 SHA 与短 SHA（7-40 位 hex，与 _update_source 同一规则）。
        # 仅限 hex：release 查询的 target_commitish 若是分支名，本地同名分支是 fetch
        # 之前的旧引用，与 HEAD 相等并不代表已是 release tag 所指的 commit——放行会
        # 误报"本地已是最新"并跳过整个更新（已实证）；分支名一律走更新路径，由
        # _update_source 按 refs/tags/<tag> 解析
        llama_ok "本地已是最新 commit (${rel_short})，无需更新源码"
        need_source_update=0
    fi

    if [[ "$need_source_update" -eq 0 ]]; then
        # 源码无需更新，检查构建是否完整
        if llama_check_build_health; then
            llama_ok "当前构建完整且与源码匹配，无需任何操作！"
            skip_update=1
            return 0
        fi
        llama_warn "当前构建缺失或与源码不匹配，需要重新构建"
    else
        llama_warn "需要更新: $(_short_sha "$current_commit") (${current_tag:-(无标签)}) → ${release_tag}"
    fi
}

# Usage: _update_source
_update_source() {
    llama_check_disk_space "$LLAMA_CPP_SRC" || llama_die

    # 中断恢复 trap 在此注册（而非 _check_local_repo）：本函数是首个修改
    # 源码库的步骤（fetch 移动 refs/tags）。此前提前武装使只读阶段——
    # GitHub API 查询（CURL_MAX_TIME 默认 30s 等待）——的 Ctrl-C 也触发对
    # 未修改树的完整回滚（checkout 同一 commit + 网络 submodule update），
    # 中断被无谓拖慢数秒到数分钟。只读窗口（_check_local_repo/
    # _resolve_target）无 trap：中断即干净退出，无需恢复。
    # 分信号显式传入退出码，与 build.sh 的 trap 形态一致（llama_setup_trap
    # 的同一处理串无法区分信号）
    trap '_cleanup_on_interrupt 130' SIGINT
    trap '_cleanup_on_interrupt 143' SIGTERM
    trap '_cleanup_on_interrupt 129' SIGHUP  # 终端关闭/SSH 断线：同样须回滚已切换的源码

    llama_info "正在从远程仓库拉取最新引用..."

    # 错误诊断由 llama_with_network_context 输出（含退出码与排查指引），
    # 不再叠加一条措辞近似的 die 消息
    # --force：git 默认不更新本地已存在的同名标签——上游重指 release 标签
    # （或本地残留同名旧标签）时，下方 refs/tags 解析会拿到过期 SHA 并
    # checkout 到错误 commit，而一致性校验比较的是同一过期 SHA，无法察觉
    # （实测：fetch --tags 后本地标签仍指旧 commit，--force 后才跟随上游）
    llama_with_network_context "从远程仓库拉取标签" \
        _git_net fetch origin --force --quiet --tags || llama_die

    # 本地解析优先：fetch --tags 已拉取全部标签，绝大多数情况下无需
    # 再做 git ls-remote 网络往返；仅本地缺失时才精确拉取该标签。
    # 解析到 SHA（refs/tags/ 全路径）而非直接使用 tag 名——本地存在同名
    # 分支时 git checkout <name> 按歧义规则优先取分支，会静默构建错误
    # commit（已实证），且 rev-parse 阶段对裸名也无法可靠消歧
    local target_sha
    if ! target_sha=$(git -C "$LLAMA_CPP_SRC" rev-parse --verify --quiet "refs/tags/${release_tag}^{commit}" 2>/dev/null); then
        llama_detail "本地未找到标签 ${release_tag}，尝试精确拉取..."
        _git_net fetch origin --quiet "refs/tags/${release_tag}:refs/tags/${release_tag}" 2>/dev/null || true
        target_sha=$(git -C "$LLAMA_CPP_SRC" rev-parse --verify --quiet "refs/tags/${release_tag}^{commit}" 2>/dev/null || true)
    fi

    # 用户指定的可能是裸 commit SHA（无对应标签）：回退按 rev 解析。
    # 接受 7-40 位 hex（短 SHA 与完整 SHA；refs/tags 解析在前，同名的
    # 纯 hex tag 优先按 tag 处理）。分支名等其他 commitish 不在此列——
    # 与 _resolve_target 版本对比共用 llama_is_commit_sha 的 7-40 位规则
    if [[ -z "$target_sha" ]] && llama_is_commit_sha "$release_tag"; then
        target_sha=$(git -C "$LLAMA_CPP_SRC" rev-parse --verify --quiet "${release_tag}^{commit}" 2>/dev/null || true)
    fi

    if [[ -z "$target_sha" ]]; then
        llama_err "本地找不到目标版本: ${release_tag}"
        llama_detail "请确认版本号正确，或检查网络连接"
        llama_die "本地找不到目标版本: ${release_tag}"
    fi

    llama_info "切换到版本 ${release_tag}..."

    if ! git -C "$LLAMA_CPP_SRC" checkout --quiet "$target_sha"; then
        llama_err "切换到版本 ${release_tag} 失败"
        _rollback || true
        llama_die "版本切换失败"
    fi

    local actual_commit actual_tag
    # 与 _session_capture_current 同一防护：checkout 后 git 失败时 set -e
    # 裸中止会跳过一致性校验且无任何诊断。事务语义与 checkout 失败路径
    # 一致：源码树已切到目标版本，此后失败必须先回滚——不能留下
    # "已切换、未构建"的半成品状态
    actual_commit=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD) || {
        _rollback || true
        llama_die "无法读取 checkout 后的 HEAD commit: ${LLAMA_CPP_SRC}"
    }
    actual_tag=$(git -C "$LLAMA_CPP_SRC" describe --tags --exact-match 2>/dev/null || true)

    # 仅在目标是标签名时比较标签一致性：用户指定 commit SHA 时 release_tag
    # 是 SHA 字符串，与 actual_tag（commit 上的真实标签）比较必然不等，
    # 会对完全正确的 checkout 误报"标签不一致"（已实证）
    if [[ -n "$actual_tag" && "$actual_tag" != "$release_tag" ]] && ! llama_is_commit_sha "$release_tag"; then
        llama_warn "checkout 后标签不一致 (期望: ${release_tag}, 实际: ${actual_tag})"
    fi

    # 一致性校验（无条件执行）：checkout 结果必须与解析的目标 SHA 一致。
    # 原实现仅在 release_commit 为 40 位 SHA 时校验，用户指定 tag 与
    # gh 查询（targetCommitish 为分支名）两条主路径下校验均不生效
    if [[ "$actual_commit" != "$target_sha" ]]; then
        llama_err "checkout commit ($(_short_sha "$actual_commit")) 与目标 ($(_short_sha "$target_sha")) 不一致"
        _rollback || true
        llama_die "版本切换校验失败"
    fi

    llama_ok "源码已更新到 ${release_tag} ($(_short_sha "$actual_commit"))"
    # 清理旧版本遗留的子模块目录
    # || true：清理失败（索引不可读）保守不删除，不阻断更新主流程
    _cleanup_stale_submodules || true

    # 同步当前版本的子模块（低速保护与 fetch 一致：网络克隆时防半挂起持锁）
    llama_info "同步子模块..."
    if [[ -f "${LLAMA_CPP_SRC}/.gitmodules" ]]; then
        if ! _git_net submodule update --init --recursive --quiet; then
            llama_err "子模块同步失败"
            # || true：_rollback 部分失败返回 1 时 set -e 会中止脚本，
            # 导致下方 die 的诊断消息无法输出（退出码由 die 保证）
            _rollback || true
            llama_die "子模块同步失败，已回滚到 $(_short_sha "$current_commit")"
        fi
        llama_ok "子模块已同步"
    else
        llama_info "当前版本无子模块，跳过"
    fi
}

# Usage: _print_recovery_steps
# 输出回滚/重建失败后的当前状态与手动恢复指引
_print_recovery_steps() {
    # 经 _short_sha 派生（固定 7 位）：git rev-parse --short 随 core.abbrev
    # 自动伸缩（大仓输出 10-12 位），与下方"原始版本"行的截断长度不一致
    local current_head
    current_head=$(_short_sha "$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD 2>/dev/null || true)")
    [[ -n "$current_head" ]] || current_head="未知"
    llama_detail "当前状态:"
    llama_detail "  当前 HEAD: ${current_head}"
    llama_detail "  原始版本: $(_short_sha "$current_commit") (${current_tag:-(无标签)})"
    llama_detail "  目标版本: ${release_tag}"
    llama_detail "恢复步骤:"
    # 路径加引号：LLAMA_CPP_SRC 含空格时指引须可直接复制执行；
    # submodule update 带 --init：与 _rollback 对齐——plain update 对
    # 从未初始化的子模块静默跳过（已实证），照抄会恢复不完全
    llama_detail "  git -C \"${LLAMA_CPP_SRC}\" status"
    llama_detail "  git -C \"${LLAMA_CPP_SRC}\" checkout ${current_commit}"
    llama_detail "  git -C \"${LLAMA_CPP_SRC}\" submodule update --init --recursive"
    llama_detail "  bash \"${BUILD_SCRIPT}\""
}

# Usage: _build_with_rollback
_build_with_rollback() {
    if [[ "$need_source_update" -eq 1 ]]; then
        llama_step "源码更新完成，开始构建..."
    else
        llama_step "开始重新构建..."
    fi

    # 在启动 build.sh 前释放锁 — build.sh 会获取自己的锁，
    # 同时持有两个锁会导致死锁（同一锁文件、同一 UID）。
    llama_release_lock
    # 直跑（不经 llama_run_silent）：build.sh 的日志与编译进度流式可见——
    # 静默包装会使 30-60 分钟的真实构建期间控制台零输出（无法区分卡死与
    # 编译中）；退出码经 wait 原样返回供分支决策，失败输出已在终端可见，无需转储
    # 后台启动 + wait（_llama_spawn_long）：前台命令期间到达的 trapped 信号要等该
    # 命令结束才执行 handler——只发给本进程 PID 的 SIGTERM/SIGINT 既到不了
    # build.sh，回滚也要等 30-60 分钟的构建自然结束才触发，而构建成功后延迟触发的
    # 回滚会留下"源码=旧版本、build/=新版本"的不一致状态（已实证）。wait 可被
    # trapped 信号即时打断，_cleanup_on_interrupt 经 _long_child_pid 停止 build.sh
    # 进程组（build.sh 自身的 trap 负责清理其编译子进程与未完成目录）后再回滚。
    # _long_child_pid 是本函数的局部变量：信号只会打断本函数执行期间的 wait，
    # trap handler 经动态作用域读得到
    local build_status=0 _long_child_pid=""
    _llama_spawn_long _long_child_pid bash "$BUILD_SCRIPT"
    wait "$_long_child_pid" || build_status=$?
    _long_child_pid=""

    # build.sh 已退出：若构建成功，事务核心（源码已切到新版本 + 构建通过）已
    # 提交，立即解除中断 trap——否则下方到 _print_success_summary 前的窗口期
    # SIGINT 会经 _cleanup_on_interrupt 回滚源码，而 build 产物/stamp 仍为新
    # 版本，造成源码 HEAD 与 stamp 不一致（下次 check_build_health 误判）。
    # 失败路径（build_status!=0）保持武装，进入下方回滚分支
    if [[ "$build_status" -eq 0 ]]; then
        llama_cleanup_trap
    elif [[ "$need_source_update" -eq 0 ]]; then
        # 纯重建（无更新事务）：源码从未被触碰——"回滚"会 checkout 同一
        # commit 并做无谓的网络 submodule update，打印"正在回滚"消息并以
        # 退出码 2（更新事务失败）退出均为语义误报（cron/CI 会把普通构建
        # 失败误判为更新失败）。按普通构建失败处理；未完成构建目录已由
        # build.sh 自身的 trap 清理。中断 trap 亦无需解除——llama_die 经
        # llama_safe_exit 统一解除
        if [[ "$build_status" -eq "$LLAMA_EXIT_LOCK_BUSY" ]]; then
            llama_die "另一进程正在构建（文件锁被占用），本次未重新构建，源码未改动" "$LLAMA_EXIT_LOCK_BUSY"
        fi
        llama_die "重新构建失败 (退出码: ${build_status})，源码未改动"
    elif [[ "$build_status" -eq "$LLAMA_EXIT_LOCK_BUSY" ]]; then
        # 锁被占用 ≠ 构建失败：本进程在上方释放锁与子进程 build.sh 取锁之间交接，
        # 窗口内抢到锁的是另一个 build.sh/update.sh，它要跑 30-60 分钟——等到
        # 300 秒超时后无锁回滚，会把源码树从它脚下切回旧 commit（已实证）。
        # 源码已切到目标版本且正被持锁进程使用：不回滚，以锁被占用的专属退出码退出
        llama_err "build.sh 无法获取文件锁：另一进程正在构建，本次更新未完成"
        llama_warn "不回滚：持锁进程正在当前（已切换到目标版本的）源码树上工作"
        llama_detail "源码保持在 ${release_tag}；待持锁进程结束后重新运行: bash update.sh"
        llama_safe_exit "$build_status"
    fi

    # 更新前的版本优先使用 tag，获取不到时回退到 commit id
    local before_ver="${current_tag:-$(_short_sha "$current_commit")}"

    if [[ "$build_status" -ne 0 ]]; then
        # 回滚修改源码树：重新取锁防止与并发 build/update 交错
        # （锁已在上方释放）；取锁失败不阻塞回滚（安全路径必须执行）
        _ensure_lock_for_rollback
        if ! _rollback; then
            # 回滚失败时绝不能继续在此源码上重建——重建侥幸成功会
            # 谎报"已回滚"并显示旧版本号（实际 HEAD 仍是新版本）
            llama_err "回滚失败，当前 HEAD 仍停留在 ${release_tag}"
            _print_recovery_steps
            llama_die "回滚失败，请手动恢复到 $(_short_sha "$current_commit") 后重试"
        fi
        llama_release_lock
        llama_warn "新版本构建失败，尝试在回滚版本上重新构建..."
        llama_step "回滚后重新构建..."
        # 直跑：与首次构建同理，回滚后重建的进度同样需要流式可见；后台启动 + wait
        # 的理由同上（中断须能及时停止构建再回滚）
        local rollback_build_status=0
        _llama_spawn_long _long_child_pid bash "$BUILD_SCRIPT"
        wait "$_long_child_pid" || rollback_build_status=$?
        _long_child_pid=""
        if [[ "$rollback_build_status" -ne 0 ]]; then
            llama_err "回滚后构建也失败"
            _print_recovery_steps
            llama_die "回滚后构建也失败，请手动恢复到 $(_short_sha "$current_commit") 后重试"
        fi
        # 已回滚并重建成功——环境恢复可用，视同成功事务：解除信号 trap，
        # 避免摘要打印期间 SIGINT 触发 _cleanup_on_interrupt 再次回滚（与上方成功分支对称）
        llama_cleanup_trap
        llama_ok "更新失败但已回滚并重新构建成功"
        _print_success_summary 0 "${before_ver}" "${release_tag} (构建失败，已回滚)" ""
        # 退出码 2（区别于通用失败 1）：更新事务失败、旧版已恢复可用——
        # 摘要面向人，退出码面向自动化。exit 0 会让 cron/CI 误判更新成功
        # 并继续部署（实际运行旧版本）；exit 1 又会掩盖"环境已恢复可用"
        llama_safe_exit 2
    fi
    # 成功路径的中断 trap 已在上方 build_status==0 分支解除；失败
    # 路径经上方 die/safe_exit 退出，均不可达此处，故无需重复解除
    _print_success_summary "${need_source_update}" "${before_ver}" "${release_tag}" "${release_date:-}"

    return 0
}

# --- 主逻辑 --------------------------------------------------
main() {
    llama_step "llama.cpp 一键更新脚本"
    # target_version/include_prerelease 是 main 局部变量，经 out-param/
    # 参数传递（C4）
    local target_version="" include_prerelease=0
    _parse_args target_version include_prerelease "$@"
    # 文件锁在参数解析之后获取（--help/--version 不受锁占用影响）
    llama_acquire_lock || llama_die "无法获取文件锁"
    # 持锁之后即注册只读阶段的中断处置：此后任何阶段的退出都经统一退出漏斗
    _arm_readonly_traps
    llama_activate_conda  # 激活 conda 环境（确保 python3/git 等可用）
    _ensure_source_repo "$REPO_URL"   # 首次使用：目录缺失/为空时自动克隆（持锁状态下）
    _normalize_src_path
    _check_local_repo
    _resolve_target "$target_version" "$include_prerelease"
    if [[ "${skip_update:-0}" -eq 1 ]]; then
        llama_safe_exit 0
    fi
    if [[ "${need_source_update:-1}" -eq 1 ]]; then
        _update_source
    fi
    _build_with_rollback
    return 0
}

if [[ "${_LLAMA_SOURCE_ONLY:-}" != "1" ]]; then
    main "$@"
    _main_rc=$?
    llama_return_or_exit "$_main_rc"
fi
