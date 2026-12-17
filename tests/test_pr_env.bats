#!/usr/bin/env bats
# ============================================================
# test_pr_env.bats — pr_env.sh 的 CLI 与纯函数契约测试
# 不触网、不执行真实构建：网络拉取与真实构建属于端到端行为，
# 由人工验证覆盖；此处只钉住参数解析、路径派生与前置拒绝逻辑。
# ============================================================

load test_helper

setup() {
    _setup_tmpdir
    _load_pr_env
}

teardown() {
    # 与 test_helper.bash 的默认 teardown 对齐：关闭可能残留的锁 fd（本文件覆盖了
    # 默认 teardown，此前只删临时目录）
    if [[ -n "${LOCK_FD:-}" ]]; then
        exec {LOCK_FD}>&-
    fi
    _teardown_tmpdir
}

@test "pr_env.sh --help lists create, update and build subcommands" {
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"create"* ]]
    [[ "$output" == *"update"* ]]
    [[ "$output" == *"build"* ]]
}

@test "pr_env.sh --version prints helper version" {
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" == *"llama.cpp_helper"* ]]
}

@test "pr_env.sh rejects missing subcommand" {
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"子命令"* ]]
}

@test "pr_env.sh rejects non-numeric PR number" {
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" build abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"PR"* ]]
}

@test "pr_env.sh rejects zero as PR number" {
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" build 0
    [ "$status" -ne 0 ]
}

@test "_default_pr_src derives sibling directory of LLAMA_CPP_SRC" {
    LLAMA_CPP_SRC="/opt/tools/llama.cpp"
    run _default_pr_src 29625
    [ "$status" -eq 0 ]
    [ "$output" = "/opt/tools/llama.cpp-pr29625" ]
}

@test "_pr_branch formats the PR head branch name" {
    run _pr_branch 29625
    [ "$status" -eq 0 ]
    [ "$output" = "pr-29625" ]
}

@test "_pr_lock_file is isolated per PR number" {
    XDG_RUNTIME_DIR="${TEST_TMPDIR}/run"
    run _pr_lock_file 29625
    [ "$status" -eq 0 ]
    [ "$output" = "${XDG_RUNTIME_DIR}/llama_cpp_helper-pr29625-${UID}.lock" ]
}

@test "_parse_args accepts build with --src and --incremental" {
    _parse_args build 29625 --src /tmp/pr-src -i
    [ "$pr_command" = "build" ]
    [ "$pr_number" = "29625" ]
    [ "$pr_src" = "/tmp/pr-src" ]
    [ "$pr_incremental" -eq 1 ]
}

@test "_parse_args rejects --incremental for create" {
    run _parse_args create 29625 --src /tmp/pr-src -i
    [ "$status" -ne 0 ]
}

@test "create refuses an existing non-empty source directory" {
    local src="${TEST_TMPDIR}/existing"
    mkdir -p "$src"
    touch "$src/file"
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" create 29625 --src "$src"
    [ "$status" -ne 0 ]
    [[ "$output" == *"已存在"* ]]
}

@test "update refuses a non-git source directory" {
    local src="${TEST_TMPDIR}/not-a-repo"
    mkdir -p "$src"
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" update 29625 --src "$src"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Git 仓库"* ]]
}

@test "update refuses a dirty git repository before fetching" {
    local src="${TEST_TMPDIR}/dirty-repo"
    mkdir -p "$src"
    _init_git_repo "$src"
    echo "tracked" > "$src/tracked.txt"
    git -C "$src" add tracked.txt
    git -C "$src" commit -q -m "add tracked"
    echo "dirty" >> "$src/tracked.txt"
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" update 29625 --src "$src"
    [ "$status" -ne 0 ]
    [[ "$output" == *"未提交"* ]]
}

@test "_require_repo accepts a git worktree checkout (.git is a file)" {
    # 回归：worktree 检出的 .git 是文件而非目录，目录判据会把合法仓库
    # 误报为"不是 Git 仓库"；rev-parse --git-dir 对两种形态都成立
    _load_pr_env
    local main_repo="${TEST_TMPDIR}/wt-main"
    local wt="${TEST_TMPDIR}/wt-checkout"
    mkdir -p "$main_repo"
    _init_git_repo "$main_repo"
    git -C "$main_repo" worktree add -q "$wt"
    [[ -f "$wt/.git" ]]  # 前置：worktree 的 .git 确为文件
    pr_src="$wt"
    run _require_repo
    [ "$status" -eq 0 ]
}

@test "update refuses --src pointing at the main source tree" {
    # 回归：--src 指向主源码树（LLAMA_CPP_SRC，测试夹具已 export）时，
    # update 会把主环境切到 PR head 且绕过主环境锁（PR 独立锁文件）——
    # 必须显式拒绝
    run bash "${BATS_TEST_DIRNAME}/../pr_env.sh" update 29625 --src "$LLAMA_CPP_SRC"
    [ "$status" -ne 0 ]
    [[ "$output" == *"不能指向主源码树"* ]]
}

@test "_require_distinct_from_main_env rejects literal and trailing-slash forms" {
    _load_pr_env
    pr_src="/opt/tools/llama.cpp"
    LLAMA_CPP_SRC="/opt/tools/llama.cpp"
    run _require_distinct_from_main_env
    [ "$status" -ne 0 ]
    # 尾随斜杠/symlink 形态经 realpath 归一化后同样拦截
    pr_src="/opt/tools/llama.cpp/"
    run _require_distinct_from_main_env
    [ "$status" -ne 0 ]
    # 默认隔离目录不误伤
    pr_src="/opt/tools/llama.cpp-pr29625"
    run _require_distinct_from_main_env
    [ "$status" -eq 0 ]
}

@test "network git calls in pr_env.sh carry the low-speed guard" {
    # 契约（同 update.sh 的 C3 行级形态）：网络型 git 调用（clone/fetch）
    # 必须经 _pr_git_net 携带 config.sh 的低速保护——对端半挂起时中止传输，
    # 否则数百 MB 的 clone 会无限期挂起前台终端。已知豁免：非网络调用
    #（remote set-url / rev-parse / checkout / status / worktree 判定）。
    local violations
    violations=$(grep -vE '^[[:space:]]*#' "${BATS_TEST_DIRNAME}/../pr_env.sh" \
        | sed 's/[[:space:]]#.*$//' \
        | grep -nE 'git[[:space:]]+(clone|fetch)' \
        | grep -v '_pr_git_net' || true)
    if [ -n "$violations" ]; then
        printf '未携带低速保护的网络 git 调用:\n%s\n' "$violations"
    fi
    [ -z "$violations" ]
}

@test "_create_resume_hint prints resume and retry guidance" {
    _load_pr_env
    pr_src="/tmp/pr-env-x"
    pr_number="29625"
    run _create_resume_hint
    [ "$status" -eq 0 ]
    [[ "$output" == *"update 29625"* ]]
}

# --- 隔离注入与 PR 锁 ---
# Usage: _make_pr_fetch_stub <mock_dir> <src> <new_sha> [lock] [probe_log]
# git 桩：fetch 调用不触网，改为把本地分支 pr-7 直接指到 <new_sha>；给定 <lock> 时
# 在 fetch 期间探测 PR 锁是否被持有（flock -n 试锁）；其余子命令委托真 git
_make_pr_fetch_stub() {
    local mock_dir="$1" src="$2" new_sha="$3"
    local lock="${4:-}" probe="${5:-}"
    mkdir -p "$mock_dir"
    local real_git
    real_git=$(command -v git)
    cat > "${mock_dir}/git" <<MOCK
#!/bin/bash
for a in "\$@"; do
    if [[ "\$a" == "fetch" ]]; then
        if [[ -n "${lock}" ]]; then
            if flock -n '${lock}' true 2>/dev/null; then echo "fetch:lock=free" >> '${probe}'; else echo "fetch:lock=held" >> '${probe}'; fi
        fi
        exec '${real_git}' -C '${src}' update-ref refs/heads/pr-7 '${new_sha}'
    fi
done
exec '${real_git}' "\$@"
MOCK
    chmod +x "${mock_dir}/git"
}

@test "_run_build launches build.sh with the injected isolation paths" {
    # 回归：此前用命令前缀赋值注入 LOCK_FILE，而 config.sh 已把它声明为 readonly——
    # bash 报 "readonly variable" 并在 set -e 下中止，build.sh 从未启动，三个子命令
    # 全部无法构建（已实证）。BUILD_BIN_DIR/BUILD_STAMP 也须一并注入，否则用户为
    # 主环境 export 的同名变量会被 PR 构建继承
    _load_pr_env
    local mock_dir="${TEST_TMPDIR}/mockbin"
    local run_dir="${TEST_TMPDIR}/run"
    local log="${TEST_TMPDIR}/build_env.log"
    mkdir -p "$mock_dir" "$run_dir"
    # bash 桩：只把与本功能相关的五个变量写入日志（不导出其他环境内容）
    _make_stub_exec "${mock_dir}/bash" "env | grep -E '^(LLAMA_CPP_SRC|BUILD_DIR|BUILD_BIN_DIR|BUILD_STAMP|LOCK_FILE)=' | sort > '$log'"
    pr_number="29625"
    local pr_src="${TEST_TMPDIR}/pr-src"
    XDG_RUNTIME_DIR="$run_dir" PATH="${mock_dir}:$PATH" run _run_build 0
    [ "$status" -eq 0 ]
    grep -qx "LLAMA_CPP_SRC=${pr_src}" "$log"
    grep -qx "BUILD_DIR=${pr_src}/build" "$log"
    grep -qx "BUILD_BIN_DIR=${pr_src}/build/bin" "$log"
    grep -qx "BUILD_STAMP=${pr_src}/build/.build-stamp" "$log"
    grep -qx "LOCK_FILE=${run_dir}/llama_cpp_helper-pr29625-${UID}.lock" "$log"
}

@test "_cmd_update holds the PR lock across fetch/checkout and releases it before the build" {
    # 回归：fetch/checkout 曾在 PR 锁外执行——同一 PR 的另一次 update 可以在 build.sh
    # 持锁编译期间切换共享的源码树，运行中的 ninja 产出混合版本的二进制（已实证）
    _load_pr_env
    local src="${TEST_TMPDIR}/pr-repo"
    local run_dir="${TEST_TMPDIR}/run"
    mkdir -p "$src" "$run_dir"
    _init_git_repo "$src"
    git -C "$src" commit --allow-empty -q -m c2
    local new_sha
    new_sha=$(git -C "$src" rev-parse HEAD)
    git -C "$src" checkout -q HEAD~1
    local lock="${run_dir}/llama_cpp_helper-pr7-${UID}.lock"
    local mock_dir="${TEST_TMPDIR}/mockbin"
    local probe="${TEST_TMPDIR}/probe.log"
    _make_pr_fetch_stub "$mock_dir" "$src" "$new_sha" "$lock" "$probe"
    _make_stub_exec "${mock_dir}/bash" "if flock -n '${lock}' true 2>/dev/null; then echo 'build:lock=free'; else echo 'build:lock=held'; fi"
    pr_number="7"
    pr_src="$src"
    XDG_RUNTIME_DIR="$run_dir" PATH="${mock_dir}:$PATH" run _cmd_update
    [ "$status" -eq 0 ]
    grep -qx "fetch:lock=held" "$probe"
    [[ "$output" == *"build:lock=free"* ]]
    [ "$(git -C "$src" rev-parse HEAD)" = "$new_sha" ]
    [[ -z "$(git -C "$src" symbolic-ref -q HEAD)" ]]   # detached HEAD
}

@test "_cmd_update refuses to run while another process holds the PR lock" {
    _load_pr_env
    local src="${TEST_TMPDIR}/pr-repo"
    local run_dir="${TEST_TMPDIR}/run"
    mkdir -p "$src" "$run_dir"
    _init_git_repo "$src"
    local mock_dir="${TEST_TMPDIR}/mockbin"
    _make_pr_fetch_stub "$mock_dir" "$src" "$(git -C "$src" rev-parse HEAD)"
    _make_stub_exec "${mock_dir}/bash" "echo BUILD-RAN"
    pr_number="7"
    pr_src="$src"
    XDG_RUNTIME_DIR="$run_dir"
    llama_acquire_lock "$(_pr_lock_file "$pr_number")"   # 测试 shell 充当持锁进程
    PATH="${mock_dir}:$PATH" run _cmd_update
    llama_release_lock
    [ "$status" -ne 0 ]
    [[ "$output" == *"另一个进程正在运行"* ]]
    [[ "$output" != *"BUILD-RAN"* ]]
}

@test "_cmd_update detaches HEAD when it sits on the script-created PR branch" {
    # 回归：用户切到 pr-<N> 分支调试后，git 拒绝 fetch 更新已检出分支，报错文案却
    # 指向网络/PR 号是否存在（已实证）
    _load_pr_env
    local src="${TEST_TMPDIR}/pr-repo"
    local run_dir="${TEST_TMPDIR}/run"
    mkdir -p "$src" "$run_dir"
    _init_git_repo "$src"
    git -C "$src" commit --allow-empty -q -m c2
    local new_sha
    new_sha=$(git -C "$src" rev-parse HEAD)
    git -C "$src" checkout -q -b pr-7 HEAD~1
    local mock_dir="${TEST_TMPDIR}/mockbin"
    _make_pr_fetch_stub "$mock_dir" "$src" "$new_sha"
    _make_stub_exec "${mock_dir}/bash" "echo BUILD-RAN"
    pr_number="7"
    pr_src="$src"
    XDG_RUNTIME_DIR="$run_dir" PATH="${mock_dir}:$PATH" run _cmd_update
    [ "$status" -eq 0 ]
    [[ "$output" == *"先脱离为 detached HEAD"* ]]
    [[ "$output" != *"拉取 PR head 失败"* ]]
    [[ "$output" == *"BUILD-RAN"* ]]
    [ "$(git -C "$src" rev-parse HEAD)" = "$new_sha" ]
    [[ -z "$(git -C "$src" symbolic-ref -q HEAD)" ]]
}
