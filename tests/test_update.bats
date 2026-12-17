#!/usr/bin/env bats
load test_helper

@test "update.sh --help exits 0" {
    run bash "${BATS_TEST_DIRNAME}/../update.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" =~ "用法" ]]
}

@test "update.sh --version exits 0" {
    run bash "${BATS_TEST_DIRNAME}/../update.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ "llama.cpp_helper" ]]
}

@test "update.sh --help mentions tag/commit" {
    run bash "${BATS_TEST_DIRNAME}/../update.sh" --help
    [[ "$output" =~ "标签" ]]
    [[ "$output" =~ "commit" ]]
}

@test "update.sh rejects unknown flags with error" {
    run bash "${BATS_TEST_DIRNAME}/../update.sh" --bogus
    [ "$status" -ne 0 ]
    [[ "$output" =~ "未知" ]]
}

@test "update.sh rejects single-dash unknown flags with error" {
    run bash "${BATS_TEST_DIRNAME}/../update.sh" -x
    [ "$status" -ne 0 ]
    [[ "$output" =~ "未知" ]]
}

@test "update.sh warns about extra arguments" {
    run bash "${BATS_TEST_DIRNAME}/../update.sh" b3631 extra_arg
    [[ "$output" =~ "忽略额外参数" ]]
    # _check_local_repo 失败后脚本以非零退出，但“忽略额外参数”的警告在那之前就已
    # 输出——足以覆盖该路径
    [ "$status" -ne 0 ]
}

@test "update.sh reports version switch failure on non-existent target" {
    # test_helper 已在 LLAMA_CPP_SRC 建好最小 git 仓库（含 identity 与初始 commit）
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    # origin 必须是存在的 bare 仓：此前指向不存在的 file:// 路径，update.sh 在
    # _update_source 的 fetch 就失败退出，从未走到目标解析——下面断言的消息子串
    # 一个都不会出现，用例仅靠 `|| "$status" -ne 0` 通过（假绿）
    git init -q --bare "${TEST_TMPDIR}/origin.git"
    git -C "${fake_repo}" remote add origin "${TEST_TMPDIR}/origin.git"

    # 指定远端不存在的标签：fetch 成功，目标解析失败后 die
    LLAMA_CPP_SRC="${fake_repo}" run timeout 20 bash "${BATS_TEST_DIRNAME}/../update.sh" nonexistent_tag_xyz 2>&1
    [ "$status" -ne 0 ]
    [[ "$output" =~ "本地找不到目标版本: nonexistent_tag_xyz" ]]
}

@test "_session_capture_current sets current_branch after sourcing" {
    # test_helper 已在 LLAMA_CPP_SRC 建好最小 git 仓库
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    git -C "${fake_repo}" checkout -q -b test-branch

    # 以测试提取模式 source update.sh，加载 _session_capture_current
    _load_update
    LLAMA_CPP_SRC="${fake_repo}"
    _session_capture_current
    [ "$current_branch" = "test-branch" ]
}

@test "_print_success_summary outputs expected format" {
    _load_update

    # SCRIPT_DIR 已由 update.sh 顶层设置（readonly），llama_print_run_examples 直接使用

    run _print_success_summary 1 "旧版" "b4000" "2026-01-01"
    [ "$status" -eq 0 ]
    [[ "$output" == *"旧版"* ]]
    [[ "$output" == *"b4000"* ]]
}

@test "_cleanup_stale_submodules handles no stale entries cleanly" {
    _load_update

    # 创建带 .gitmodules 的最小 git 仓库（无残留条目）
    local fake_repo="${TEST_TMPDIR}/clean_repo"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    # 创建一个合法的子模块条目，使 find 不会把全部路径剪枝
    mkdir -p "${fake_repo}/sub"
    touch "${fake_repo}/sub/.git"  # 普通文件而非 gitdir 指针——不会被 sed 匹配
    git -C "$fake_repo" add sub/.git 2>/dev/null || true

    LLAMA_CPP_SRC="$fake_repo" run _cleanup_stale_submodules
    [ "$status" -eq 0 ]
    # 无残留条目时不应出现清理输出
    [[ "$output" != *"清理旧子模块"* ]]
}


@test "_cleanup_stale_submodules removes stale submodule with gitdir ref" {
    _load_update

    local fake_repo="${TEST_TMPDIR}/stale_repo"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"

    # 在子目录创建残留的 .git 文件（gitdir 指针形态）
    # gitdir 相对路径以该 .git 文件所在目录为基准（一层 .. 即仓库根）——与 git 实际
    # 写入的形态一致；此前夹具写了三级 ..，词法上落在仓库之外，只有"纯模式匹配"
    # 的旧实现才会把它当作残留
    mkdir -p "${fake_repo}/old_sub"
    echo 'gitdir: ../.git/modules/old_sub' > "${fake_repo}/old_sub/.git"

    # 同时创建对应的 .git/modules/ 条目
    mkdir -p "${fake_repo}/.git/modules/old_sub"
    touch "${fake_repo}/.git/modules/old_sub/config"

    git -C "$fake_repo" add old_sub/.git 2>/dev/null || true

    LLAMA_CPP_SRC="$fake_repo" run _cleanup_stale_submodules
    [ "$status" -eq 0 ]
    # 验证残留子模块已被清理
    [[ "$output" =~ "清理旧子模块" ]]
    [[ ! -d "${fake_repo}/old_sub" ]]
    [[ ! -d "${fake_repo}/.git/modules/old_sub" ]]
}

@test "_cleanup_stale_submodules spares untracked git worktrees" {
    _load_update

    # 树内未跟踪 worktree：.git 文件的 gitdir 指向 .git/worktrees/，
    # 不是子模块残留——预检查（--untracked-files=no）显式放行的
    # 未跟踪内容，清理不得删除（此前被误判为残留 rm -rf，已实证）
    local fake_repo="${TEST_TMPDIR}/wt_repo"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    git -C "$fake_repo" worktree add -q "${fake_repo}/user_work" 2>/dev/null
    echo "uncommitted work" > "${fake_repo}/user_work/important.txt"

    LLAMA_CPP_SRC="$fake_repo" run _cleanup_stale_submodules
    [ "$status" -eq 0 ]
    [[ "$output" != *"清理旧子模块"* ]]
    [[ -f "${fake_repo}/user_work/important.txt" ]]
}

@test "_cleanup_stale_submodules refuses to delete when git index unreadable" {
    _load_update

    # 非 git 目录 + 伪造 gitdir 子模块：ls-files 失败时白名单构建必须
    # 失败并保守不删除（此前进程替换吞错→空白名单→全部误判为残留）
    local fake_repo="${TEST_TMPDIR}/not_a_repo"
    mkdir -p "${fake_repo}/sub"
    echo 'gitdir: ../.git/modules/sub' > "${fake_repo}/sub/.git"

    LLAMA_CPP_SRC="$fake_repo" run _cleanup_stale_submodules
    [ "$status" -eq 1 ]
    [[ "$output" =~ "保守不删除" ]]
    [[ -f "${fake_repo}/sub/.git" ]]
}

# --- C3：无 cwd 环境契约（所有 git 调用显式 -C）---

@test "_check_local_repo does not change the caller's working directory" {
    _load_update

    local before_pwd="$PWD"
    LLAMA_CPP_SRC="${TEST_TMPDIR}/llama.cpp"
    _check_local_repo >/dev/null 2>&1
    [ "$PWD" = "$before_pwd" ]
}

@test "_check_local_repo rejects dirty submodule when main status ignores submodules" {
    _load_update

    # 主 status 经 diff.ignoreSubmodules=all 放行时，foreach 守卫是唯一防线。
    # 回归：git submodule foreach 恒用 /bin/sh（Debian/Ubuntu 为 dash）执行
    # 内层脚本——bashism `(( rc1 > 1 ))` 被 dash 解析为嵌套子 shell + 重定向
    # `> 1`，两条件恒假、守卫静默失效，并遗留名为 1 的垃圾文件（已实证）。
    local sub_repo="${TEST_TMPDIR}/sub_src"
    local fake_repo="${TEST_TMPDIR}/super_repo"
    mkdir -p "$sub_repo"
    _init_git_repo "$sub_repo"
    echo tracked > "$sub_repo/tracked.txt"
    git -C "$sub_repo" add tracked.txt
    git -C "$sub_repo" commit -q -m tracked
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    git -C "$fake_repo" -c protocol.file.allow=always submodule add -q "$sub_repo" sub
    git -C "$fake_repo" commit -q -m add-sub
    git -C "$fake_repo" config diff.ignoreSubmodules all
    echo modified >> "$fake_repo/sub/tracked.txt"

    LLAMA_CPP_SRC="$fake_repo" run _check_local_repo
    [ "$status" -ne 0 ]
    [[ "$output" =~ "子模块中存在未提交的更改" ]]
    # 垃圾文件断言：dash 把 `(( rc1 > 1 ...` 解析为重定向 `> 1` 的历史 bug
    [[ ! -e "$fake_repo/sub/1" ]]
}

@test "_check_local_repo tolerates git status warning on stderr with clean tree" {
    _load_update

    # 回归：git 退出码 0 但向 stderr 打警告（如 core.excludesFile 不可读）
    # 时，脏检查载荷经 2>&1 并入 stderr——干净工作区曾被误判为"存在未
    # 提交的更改"而硬阻断更新（已实证）。stderr 须单独捕获，仅作警告展示
    local fake_repo="${TEST_TMPDIR}/clean_repo"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"

    # mock git：委托真 git，仅在 status --porcelain 时向 stderr 注入警告
    local mock_dir="${TEST_TMPDIR}/mockbin"
    mkdir -p "$mock_dir"
    local real_git
    real_git=$(command -v git)
    cat > "${mock_dir}/git" <<MOCK_GIT_EOF
#!/bin/bash
if [[ "\$*" == *"status --porcelain"* ]]; then
    echo "warning: unable to access '/nonexistent/.config/git/ignore': Permission denied" >&2
fi
exec ${real_git} "\$@"
MOCK_GIT_EOF
    chmod +x "${mock_dir}/git"

    LLAMA_CPP_SRC="$fake_repo" PATH="${mock_dir}:$PATH" run _check_local_repo
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Git status 输出了警告" ]]
    [[ "$output" =~ "本地仓库状态正常" ]]
}

@test "_update_source works from an unrelated cwd (git -C everywhere)" {
    _load_update

    # 源仓库：含本地标签 b4000；origin 指向本地 bare 克隆（离线可 fetch）
    local fake_repo="${TEST_TMPDIR}/src_repo"
    local origin_repo="${TEST_TMPDIR}/origin.git"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    git -C "$fake_repo" tag b4000
    git clone -q --bare "$fake_repo" "$origin_repo"
    git -C "$fake_repo" remote add origin "$origin_repo"

    # 关键：在「非 git 仓库」目录中调用——若实现依赖 cwd 解析仓库，
    # git fetch 会立即以 not a git repository 失败
    cd "${TEST_TMPDIR}"
    LLAMA_CPP_SRC="$fake_repo"
    # 经具名入口设置会话状态（C4），不再直接戳全局
    _session_capture_current
    _session_set_target "b4000" ""

    run _update_source
    [ "$status" -eq 0 ]
    [[ "$output" =~ "源码已更新到 b4000" ]]
}

@test "_check_local_repo leaves interrupt trap unarmed (read-only phase)" {
    # 中断恢复 trap 曾在 _check_local_repo（只读检查）注册：GitHub API 查询
    # 等待期间的 Ctrl-C 会触发对未修改树的完整回滚（checkout 同一 commit +
    # 网络 submodule update），中断被无谓拖慢——trap 移至 _update_source
    # （首个修改源码库的步骤）后，只读阶段应保持无 trap
    _load_update

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    LLAMA_CPP_SRC="$fake_repo"

    _check_local_repo > /dev/null 2>&1
    # bats 框架自身会注册信号 trap，断言只能针对"未武装 _cleanup_on_interrupt"
    # （独立 shell 中已验证 _check_local_repo 后 SIGINT 无任何 trap）
    local handler
    handler=$(trap -p SIGINT 2>&1 || true)
    [[ "$handler" != *"_cleanup_on_interrupt"* ]]
}

@test "_update_source arms interrupt trap before mutating the repo" {
    _load_update

    local fake_repo="${TEST_TMPDIR}/src_repo"
    local origin_repo="${TEST_TMPDIR}/origin.git"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    git -C "$fake_repo" tag b4000
    git clone -q --bare "$fake_repo" "$origin_repo"
    git -C "$fake_repo" remote add origin "$origin_repo"
    LLAMA_CPP_SRC="$fake_repo"

    _session_capture_current
    _session_set_target "b4000" ""

    _update_source > /dev/null 2>&1
    # 修改源码库的窗口内 trap 必须武装（fetch/checkout 期间中断 → 回滚）
    local handler
    handler=$(trap -p SIGINT 2>&1 || true)
    [[ "$handler" =~ "_cleanup_on_interrupt" ]]
    llama_cleanup_trap
}

@test "_update_source with full-SHA target at tagged commit does not warn tag mismatch" {
    # 回归：release_tag 为 commit SHA 时与 actual_tag（commit 上的真实标签）
    # 比较必然不等，曾对完全正确的 checkout 误报「标签不一致」
    _load_update

    local fake_repo="${TEST_TMPDIR}/src_repo"
    local origin_repo="${TEST_TMPDIR}/origin.git"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    git -C "$fake_repo" tag b4000
    local full_sha
    full_sha=$(git -C "$fake_repo" rev-parse HEAD)
    git clone -q --bare "$fake_repo" "$origin_repo"
    git -C "$fake_repo" remote add origin "$origin_repo"
    # 离开该 commit，制造真实切换
    git -C "$fake_repo" checkout -q -b work
    git -C "$fake_repo" commit --allow-empty -q -m "other"

    LLAMA_CPP_SRC="$fake_repo"
    _session_capture_current
    _session_set_target "$full_sha" ""

    run _update_source
    [ "$status" -eq 0 ]
    [[ "$output" =~ "源码已更新到" ]]
    [[ "$output" != *"标签不一致"* ]]
}

@test "_update_source accepts a short commit SHA (7-40 hex)" {
    _load_update

    # 短 SHA（非 tag、非 40 位）此前被 llama_is_full_commit_sha 挡在
    # 通用 rev 解析之外，die"本地找不到目标版本"——与 help 文案
    # "更新到指定 commit"不符
    local fake_repo="${TEST_TMPDIR}/src_repo"
    local origin_repo="${TEST_TMPDIR}/origin.git"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    git -C "$fake_repo" commit --allow-empty -q -m "second"
    local short_sha target_sha
    short_sha=$(git -C "$fake_repo" rev-parse --short=7 HEAD)
    target_sha=$(git -C "$fake_repo" rev-parse HEAD)
    git clone -q --bare "$fake_repo" "$origin_repo"
    git -C "$fake_repo" remote add origin "$origin_repo"
    # 回到首个 commit，使短 SHA 目标确实需要切换
    git -C "$fake_repo" checkout -q HEAD~1

    LLAMA_CPP_SRC="$fake_repo"
    _session_capture_current
    _session_set_target "$short_sha" ""

    run _update_source
    [ "$status" -eq 0 ]
    [[ "$output" =~ "源码已更新到 ${short_sha}" ]]
    [ "$(git -C "$fake_repo" rev-parse HEAD)" = "$target_sha" ]
}

@test "_update_source rolls back when post-checkout rev-parse fails" {
    _load_update

    # 回归：checkout 成功后 rev-parse HEAD 失败曾直接 die 不回滚——留下
    # "已切换、未构建"的半成品状态，与相邻失败路径（checkout 失败/
    # 子模块失败均先 _rollback）的事务语义不一致
    local fake_repo="${TEST_TMPDIR}/src_repo"
    local origin_repo="${TEST_TMPDIR}/origin.git"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    local original_head
    original_head=$(git -C "$fake_repo" rev-parse HEAD)
    git -C "$fake_repo" commit --allow-empty -q -m "second"
    git -C "$fake_repo" tag b4000
    git clone -q --bare "$fake_repo" "$origin_repo"
    git -C "$fake_repo" remote add origin "$origin_repo"
    # 回到原始 commit（detached），使 checkout b4000 确实发生切换
    git -C "$fake_repo" checkout -q "$original_head"

    # stateful mock git：fetch/标签解析等委托真 git；checkout 后（标记文件
    # 存在）的 rev-parse HEAD 模拟仓库损坏（exit 128）
    local mock_dir="${TEST_TMPDIR}/mockbin"
    local marker="${TEST_TMPDIR}/checked_out_marker"
    mkdir -p "$mock_dir"
    local real_git
    real_git=$(command -v git)
    cat > "${mock_dir}/git" <<MOCK_GIT_EOF
#!/bin/bash
for _a in "\$@"; do
    if [[ "\$_a" == "checkout" ]]; then : > "${marker}"; fi
done
if [[ -f "${marker}" && "\$*" == *"rev-parse HEAD"* ]]; then
    echo "fatal: simulated post-checkout corruption" >&2
    exit 128
fi
exec ${real_git} "\$@"
MOCK_GIT_EOF
    chmod +x "${mock_dir}/git"

    # 会话捕获在 mock 介入前的 test shell 中进行（marker 不存在，git 正常）
    LLAMA_CPP_SRC="$fake_repo"
    _session_capture_current
    _session_set_target "b4000" ""

    PATH="${mock_dir}:$PATH" run _update_source
    [ "$status" -ne 0 ]
    [[ "$output" =~ "无法读取 checkout 后的 HEAD commit" ]]
    # 事务语义核心断言：失败后源码树已回滚到更新前 commit
    [ "$(git -C "$fake_repo" rev-parse HEAD)" = "$original_head" ]
}

@test "_session_capture_current captures empty branch when detached HEAD" {
    _load_update

    local fake_repo="${TEST_TMPDIR}/detached_repo"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    # 检出 detached HEAD
    local commit_sha
    commit_sha=$(git -C "$fake_repo" rev-parse HEAD)
    git -C "$fake_repo" checkout -q "$commit_sha" 2>/dev/null

    LLAMA_CPP_SRC="$fake_repo"
    _session_capture_current
    [ -n "$current_commit" ]
    [ -z "$current_branch" ]
}

@test "_print_success_summary with source_updated=0 shows rebuild message" {
    _load_update
    # SCRIPT_DIR 已由 update.sh 顶层设置（readonly）

    run _print_success_summary 0 "abc1234" "b4000" ""
    [ "$status" -eq 0 ]
    [[ "$output" =~ "重新构建完成" || "$output" =~ "构建完成" ]]
}

@test "_rollback restores previous commit with fake repo" {
    _load_update

    local fake_repo="${TEST_TMPDIR}/rollback_test"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    local first_commit
    first_commit=$(git -C "$fake_repo" rev-parse HEAD)
    git -C "$fake_repo" commit --allow-empty -q -m "second"
    local second_commit
    second_commit=$(git -C "$fake_repo" rev-parse HEAD)

    LLAMA_CPP_SRC="$fake_repo"
    # 直接赋值 current_commit 模拟「已捕获」状态（HEAD 已在第二 commit，
    # 不能调 _session_capture_current——它会把 HEAD 捕获成新版本）
    current_commit="$first_commit"

    run _rollback
    [ "$status" -eq 0 ]
    [[ "$output" =~ "已回滚到" ]]

    # 验证 HEAD 已恢复到首个 commit
    local restored_head
    restored_head=$(git -C "$fake_repo" rev-parse HEAD)
    [ "$restored_head" = "$first_commit" ]
}

# --- 无参数行为 ---
@test "update.sh without args shows error when repo missing (not just banner)" {
    # 验证脚本不会在横幅之后静默退出（conda 激活触发 set -u 崩溃的回归测试）
    # mock 网络层（gh/curl 必失败），避免真实访问 GitHub API：
    # 在线时消耗 API 限额，离线时按 CURL_MAX_TIME 阻塞最长 30 秒
    local mock_dir="${TEST_TMPDIR}/net_mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH" run bash "${BATS_TEST_DIRNAME}/../update.sh"
    # 应以非零退出
    [ "$status" -ne 0 ]
    # 应显示横幅
    [[ "$output" =~ "llama.cpp 一键更新脚本" ]]
    # 横幅之后应有更多输出（错误消息或进度）
    # 若缺陷仍在，横幅之后会静默退出、别无输出
    [[ "$output" =~ "检查前置条件" || "$output" =~ "不存在" || "$output" =~ "ERROR" || "$output" =~ "失败" ]]
}

# --- _short_sha 派生函数（C4：derive-don't-store）---

@test "_short_sha prints first 7 chars of a full SHA" {
    _load_update

    run _short_sha "abc1234567890abcdef1234567890abcdef12"
    [ "$status" -eq 0 ]
    [ "$output" = "abc1234" ]
}

@test "_short_sha returns empty string for empty input" {
    _load_update

    run _short_sha ""
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "_short_sha returns short input unchanged" {
    _load_update

    run _short_sha "abc"
    [ "$status" -eq 0 ]
    [ "$output" = "abc" ]
}

# --- 具名写入口（C4）---

@test "_session_set_target writes release_tag and release_date" {
    _load_update

    _session_set_target "b4000" "2026-01-15T10:30:00Z"
    [ "$release_tag" = "b4000" ]
    [ "$release_date" = "2026-01-15T10:30:00Z" ]
    # date 可省略（用户指定版本路径无发布日期）
    _session_set_target "b4001"
    [ "$release_tag" = "b4001" ]
    [ -z "$release_date" ]
}

# --- _parse_args out-param（C4：target_version 参数化）---

@test "_parse_args writes target version via out-param" {
    _load_update

    local target="" pre=9
    _parse_args target pre "b4000"
    [ "$target" = "b4000" ]
    [ "$pre" -eq 0 ]
}

@test "_parse_args writes empty target when no args" {
    _load_update

    local target="stale" pre=9
    _parse_args target pre
    [ -z "$target" ]
    [ "$pre" -eq 0 ]
}

@test "_parse_args rejects invalid out-param names" {
    _load_update

    # 保留前缀（函数内部局部变量命名空间）与非标识符名均拒绝（C1 防呆模式）；
    # 两个 out-param 任一非法即整体拒绝
    run _parse_args "_pa_reserved" pre b4000
    [ "$status" -eq 2 ]
    run _parse_args target "1bad-name" b4000
    [ "$status" -eq 2 ]
}

@test "_parse_args sets include_prerelease flag with -p or --pre-release" {
    _load_update

    local target="stale" pre=0
    _parse_args target pre -p
    [ "$pre" -eq 1 ]
    # out-param 恒写语义：无位置参数时 target 被清空（不保留旧值）
    [ -z "$target" ]

    pre=0
    _parse_args target pre --pre-release
    [ "$pre" -eq 1 ]
}

@test "_parse_args accepts flag and positional target in either order" {
    _load_update

    local target="" pre=0
    _parse_args target pre -p b6000
    [ "$target" = "b6000" ]
    [ "$pre" -eq 1 ]

    target="" pre=0
    _parse_args target pre b6000 --pre-release
    [ "$target" = "b6000" ]
    [ "$pre" -eq 1 ]
}

@test "_parse_args rejects unknown options" {
    _load_update

    run _parse_args target pre -x
    [ "$status" -eq 1 ]
    [[ "$output" == *"未知选项"* ]]
}

# --- _resolve_target 单元测试 ---

@test "_resolve_target: user-specified target version (full commit SHA)" {
    _load_update

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    local full_sha
    full_sha=$(git -C "$fake_repo" rev-parse HEAD)

    # 网络层 stub（gh/curl 必失败）：保证任何情况下测试离线——
    # 若 _resolve_target 误走 fetch 路径（如参数被忽略），seam 双失败即 die
    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH"

    # C4：目标版本经参数传入；重定向文件替代 bats run（run 在子 shell
    # 执行，函数内全局赋值对测试体不可见）
    _resolve_target "$full_sha" > "${TEST_TMPDIR}/out.txt"
    [ "$release_tag" = "$full_sha" ]
    # rel_commit 是局部变量，其可观测面是「对应 Commit」显示行
    grep -qF "${full_sha:0:7} (${full_sha})" "${TEST_TMPDIR}/out.txt"
}

@test "_resolve_target: user-specified target version (tag name)" {
    _load_update

    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH"

    _resolve_target b4000 > /dev/null
    [ "$release_tag" = "b4000" ]
}

@test "_resolve_target: already on target tag → no source update needed" {
    _load_update

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    git -C "$fake_repo" tag b4000 HEAD

    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH"

    # 经具名入口从 git 真实捕获（current_tag=b4000），不再手填全局
    _session_capture_current
    _resolve_target b4000 > /dev/null
    [ "$need_source_update" -eq 0 ]
}

@test "_resolve_target: tag name matches but remote re-pointed → needs update" {
    # 回归：名字短路曾把"本地 tag 同名但远端已重指"判为"本地已在该版本"，
    # 用户被静默钉在过期代码上（fetch --force 只修了执行层，决策层仍信任名字）
    _load_update

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    # 本地 bare 仓作 origin（路径直连，测试全程离线）
    git init -q --bare "${TEST_TMPDIR}/origin.git"
    git -C "$fake_repo" remote add origin "${TEST_TMPDIR}/origin.git"

    # C1 打 tag b4000 并推送
    git -C "$fake_repo" tag b4000 HEAD
    git -C "$fake_repo" push -q origin "refs/tags/b4000"

    # 远端 re-point：C2 上强推同名标签，本地退回 C1 并把本地标签拉回 C1
    git -C "$fake_repo" commit --allow-empty -q -m "C2"
    git -C "$fake_repo" tag -f b4000 HEAD >/dev/null
    git -C "$fake_repo" push -q -f origin "refs/tags/b4000"
    git -C "$fake_repo" checkout -q HEAD~1
    git -C "$fake_repo" tag -f b4000 HEAD >/dev/null

    _session_capture_current
    [ "$current_tag" = "b4000" ]

    _resolve_target b4000 > "${TEST_TMPDIR}/out.txt"
    [ "$need_source_update" -eq 1 ]
    grep -q "与远端不一致" "${TEST_TMPDIR}/out.txt"
}

@test "_resolve_target: tag name matches and remote agrees → no update" {
    # 名字短路 + commit 级比对都通过（本地与 origin 的 tag ref SHA 一致）
    _load_update

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    git init -q --bare "${TEST_TMPDIR}/origin.git"
    git -C "$fake_repo" remote add origin "${TEST_TMPDIR}/origin.git"
    git -C "$fake_repo" tag b4000 HEAD
    git -C "$fake_repo" push -q origin "refs/tags/b4000"

    _session_capture_current
    _resolve_target b4000 > "${TEST_TMPDIR}/out.txt"
    [ "$need_source_update" -eq 0 ]
}

@test "_resolve_target: tag compare degrades to name match when ls-remote fails" {
    # 离线降级：origin 不可达时按本地标签名判定（不阻断用户指定 tag 的离线路径）
    _load_update

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    git -C "$fake_repo" tag b4000 HEAD
    # origin 指向不存在路径：ls-remote 失败 → 降级
    git -C "$fake_repo" remote add origin "${TEST_TMPDIR}/no-such-origin.git"

    _session_capture_current
    _resolve_target b4000 > "${TEST_TMPDIR}/out.txt"
    [ "$need_source_update" -eq 0 ]
    grep -q "按本地标签名判定" "${TEST_TMPDIR}/out.txt"
}

@test "_resolve_target: already on user-specified short SHA → no source update needed" {
    # 回归：短 SHA（7-39 位 hex）用户输入此前因 40 位门槛永不写入
    # rel_commit，「已是目标 commit」短路对该类输入是死代码——已在该
    # commit 上运行时仍全量 fetch+checkout+完整重建
    _load_update

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    local short_sha
    short_sha=$(git -C "$fake_repo" rev-parse --short=7 HEAD)

    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH"

    _session_capture_current
    _resolve_target "$short_sha" > /dev/null
    [ "$need_source_update" -eq 0 ]
}

@test "_resolve_target: different version → need update" {
    _load_update

    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH"

    _session_capture_current
    _resolve_target b4000 > /dev/null
    [ "$need_source_update" -eq 1 ]
}

@test "_resolve_target always writes both decision flags (reentrant)" {
    _load_update

    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH"

    # 预填陈旧决策：非 skip 路径必须显式重置 skip_update（旧实现只在
    # skip 路径写 1，靠顶部初始化保证 0——写入点收敛后由入口自己保证两态）
    skip_update=1
    _session_capture_current
    _resolve_target b4000 > /dev/null
    [ "$need_source_update" -eq 1 ]
    [ "$skip_update" -eq 0 ]
}

@test "_resolve_target: fetch path parses TAB line into release globals" {
    _load_update

    # stub gh（auth 成功 + release view 输出 JSON），经 PATH 前置生效
    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    cat > "${mock_dir}/gh" << 'MOCK_EOF'
#!/bin/bash
if [[ "$1" == "auth" ]]; then exit 0; fi
printf '%s' '{"tagName":"b4000","targetCommitish":"abc123def4567890abc123def4567890abc12345","publishedAt":"2026-01-15T10:30:00Z","url":"https://github.com/ggml-org/llama.cpp/releases/tag/b4000"}'
MOCK_EOF
    chmod +x "${mock_dir}/gh"
    PATH="${mock_dir}:$PATH"

    # 无参数 → 走 seam 查询路径；TAB 行分解进 release 全局
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    current_commit=$(git -C "$fake_repo" rev-parse HEAD)
    current_tag=""

    _resolve_target > "${TEST_TMPDIR}/out.txt"
    [ "$release_tag" = "b4000" ]
    [ "$release_date" = "2026-01-15T10:30:00Z" ]
    # rel_commit/rel_url 的可观测面：显示行（短 SHA 与发布页面）
    grep -qF "对应 Commit: abc123d (abc123def4567890abc123def4567890abc12345)" "${TEST_TMPDIR}/out.txt"
    grep -qF "发布页面:    https://github.com/ggml-org/llama.cpp/releases/tag/b4000" "${TEST_TMPDIR}/out.txt"
}

# --- _fetch_latest_release seam / adapter 测试（C5）---
# C5 后 adapter 经 stdout 返回 TAB 行（tag/commit/date/url），不再写全局；
# seam _fetch_latest_release 内藏 gh→curl 选择逻辑，stdout 契约只允许 TAB 行
# （选择日志走 stderr）。

@test "_fetch_latest_release_gh outputs TAB-separated release line" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    cat > "${mock_dir}/gh" << 'MOCK_EOF'
#!/bin/bash
printf '%s' '{"tagName":"b4000","targetCommitish":"abc123def4567890abc123def4567890abc12345","publishedAt":"2026-01-15T10:30:00Z","url":"https://github.com/ggml-org/llama.cpp/releases/tag/b4000"}'
MOCK_EOF
    chmod +x "${mock_dir}/gh"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release_gh'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b4000\tabc123def4567890abc123def4567890abc12345\t2026-01-15T10:30:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b4000')" ]
}

@test "_fetch_latest_release_gh writes no release_* globals" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    cat > "${mock_dir}/gh" << 'MOCK_EOF'
#!/bin/bash
printf '%s' '{"tagName":"b4000","targetCommitish":"abc123def4567890abc123def4567890abc12345","publishedAt":"2026-01-15T10:30:00Z","url":"https://github.com/ggml-org/llama.cpp/releases/tag/b4000"}'
MOCK_EOF
    chmod +x "${mock_dir}/gh"

    _run_fetch_with_path "$mock_dir" 'release_tag=""; release_commit=""; release_date=""; release_url=""
_fetch_latest_release_gh >/dev/null
echo "tag=[${release_tag}]"
echo "commit=[${release_commit}]"
echo "date=[${release_date}]"
echo "url=[${release_url}]"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"tag=[]"* ]]
    [[ "$output" == *"commit=[]"* ]]
    [[ "$output" == *"date=[]"* ]]
    [[ "$output" == *"url=[]"* ]]
}

@test "_fetch_latest_release_curl outputs TAB-separated release line" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    # mock curl：解析 -o 参数写入 mock JSON，输出 HTTP 200
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 200 '{"tag_name":"b4001","target_commitish":"def9876543210abcdef9876543210abcdef98","published_at":"2026-02-20T08:00:00Z","html_url":"https://github.com/ggml-org/llama.cpp/releases/tag/b4001"}')"

    # 隔离 TMPDIR 再运行：下方「临时文件已清理」断言的 glob 扫全局 /tmp 时，
    # 并发测试套件或用户真实 update.sh 运行遗留的 llama_release.*.json 会
    # 造成假失败（flake）
    local isolated_tmp="${TEST_TMPDIR}/isolated_tmp"
    mkdir -p "$isolated_tmp"
    export TMPDIR="$isolated_tmp"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release_curl'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b4001\tdef9876543210abcdef9876543210abcdef98\t2026-02-20T08:00:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b4001')" ]

    # 验证临时文件已清理（实现为每条退出路径显式 rm -f，非 RETURN trap——
    # bash RETURN trap 会全局泄漏，见 update.sh 中该决策的注释）
    ! ls "$isolated_tmp"/llama_release.*.json 2>/dev/null
}

@test "_fetch_latest_release_curl returns 1 on HTTP failure" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    # mock curl：输出 HTTP 403
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 403 '{"message":"Forbidden"}')"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release_curl 2>&1'
    [ "$status" -eq 1 ]
    [[ "$output" == *"HTTP 403"* ]]
}

@test "_fetch_latest_release_curl returns 1 on invalid JSON" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    # mock curl：HTTP 200 但返回无效 JSON
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 200 'this is not json at all')"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release_curl 2>&1'
    [ "$status" -eq 1 ]
}

# --- _fetch_latest_release seam 选择逻辑测试（C5）---

# Usage: _run_fetch_with_path <mock_dir> <call>
# 在子进程中 source update.sh（提取模式）、前置 mock_dir 到 PATH、执行 <call>，
# 结果经 bats run 捕获（$status/$output 由动态作用域回到调用者）。
_run_fetch_with_path() {
    local mock_dir="$1"
    local call="$2"
    local inner="${mock_dir}/test_inner.sh"
    {
        echo "#!/bin/bash"
        echo "_LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../update.sh'"
        echo "PATH='${mock_dir}':\"\$PATH\""
        printf '%s\n' "$call"
    } > "$inner"
    run bash "$inner"
}

@test "_fetch_latest_release prefers gh adapter when authenticated" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    # gh stub：release view 输出 JSON（seam 不再预检 gh auth status——
    # 未认证时 release view 本身即失败并回退，预检是白付的一次 RTT）
    cat > "${mock_dir}/gh" << 'MOCK_EOF'
#!/bin/bash
printf '%s' '{"tagName":"b4000","targetCommitish":"abc123def4567890abc123def4567890abc12345","publishedAt":"2026-01-15T10:30:00Z","url":"https://github.com/ggml-org/llama.cpp/releases/tag/b4000"}'
MOCK_EOF
    chmod +x "${mock_dir}/gh"
    # curl stub 输出不同 tag——若其内容出现在 stdout 说明选择逻辑错误
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 200 '{"tag_name":"b9999","target_commitish":"x","published_at":"y","html_url":"z"}')"

    # stderr 丢弃：精确等值断言同时钉住「选择日志不污染 stdout」的 seam 契约
    _run_fetch_with_path "$mock_dir" '_fetch_latest_release 2>/dev/null'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b4000\tabc123def4567890abc123def4567890abc12345\t2026-01-15T10:30:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b4000')" ]
}

@test "_fetch_latest_release falls back to curl when gh query fails" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    # gh stub：release view 失败
    cat > "${mock_dir}/gh" << 'MOCK_EOF'
#!/bin/bash
exit 1
MOCK_EOF
    chmod +x "${mock_dir}/gh"
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 200 '{"tag_name":"b4001","target_commitish":"def9876543210abcdef9876543210abcdef98","published_at":"2026-02-20T08:00:00Z","html_url":"https://github.com/ggml-org/llama.cpp/releases/tag/b4001"}')"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release 2>/dev/null'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b4001\tdef9876543210abcdef9876543210abcdef98\t2026-02-20T08:00:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b4001')" ]
}

@test "_fetch_latest_release falls back to curl when gh is not authenticated" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    # gh stub：一切调用失败（未认证时 release view 即失败 → seam 回退 curl）
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 200 '{"tag_name":"b4001","target_commitish":"def9876543210abcdef9876543210abcdef98","published_at":"2026-02-20T08:00:00Z","html_url":"https://github.com/ggml-org/llama.cpp/releases/tag/b4001"}')"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release 2>/dev/null'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b4001\tdef9876543210abcdef9876543210abcdef98\t2026-02-20T08:00:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b4001')" ]
}

@test "_fetch_latest_release returns 1 when both adapters fail" {
    local mock_dir
    mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "exit 1"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release 2>/dev/null'
    [ "$status" -eq 1 ]
}

# --- pre-release 模式（include_prerelease=1）测试 ---
# mock 数据语义（与真实 API 实测形态对齐，2026-09）：
#   - 上游近期以 bXXXX pre-release 高频发布，正式版低频（v0.X.0）
#   - REST 的 target_commitish 为字符串 SHA（非对象）
#   - 列表故意乱序 + draft 时间最新：钉住"滤 draft、按 publishedAt 取最新、
#     不依赖服务端排序"

# Usage: _make_gh_dispatch_mock <mock_dir>
# 构造按子命令分发的 gh stub（argv 形态：gh release <list|view> [tag] --repo ...）：
#   list → 输出乱序数组（含时间最新的 draft 与 pre-release/正式版）
#   view <tag> → 仅接受 b10799（收错 tag 即失败——钉住 list 选出的 tag 被
#               正确转发给 view）
#   view（无 tag，默认模式，$3 == --repo）→ 输出正式版 v0.3.0
# 每次调用的子命令（$2）追加到 <mock_dir>/gh_calls.log，供调用序列断言。
_make_gh_dispatch_mock() {
    local mock_dir="$1"
    mkdir -p "$mock_dir"
    cat > "${mock_dir}/gh" << 'MOCK_EOF'
#!/bin/bash
echo "$2" >> "$(dirname "$0")/gh_calls.log"
if [[ "$2" == "list" ]]; then
    printf '%s' '[{"tagName":"v0.3.0","isDraft":false,"publishedAt":"2026-08-25T10:22:58Z"},{"tagName":"b10800","isDraft":true,"publishedAt":"2026-09-04T10:00:00Z"},{"tagName":"b10799","isDraft":false,"publishedAt":"2026-09-04T09:00:00Z"}]'
    exit 0
fi
if [[ "$2" == "view" ]]; then
    if [[ "${3:-}" == "--repo" ]]; then
        printf '%s' '{"tagName":"v0.3.0","targetCommitish":"fedcba0987654321fedcba0987654321fedcba09","publishedAt":"2026-08-25T10:22:58Z","url":"https://github.com/ggml-org/llama.cpp/releases/tag/v0.3.0"}'
        exit 0
    fi
    if [[ "${3:-}" != "b10799" ]]; then
        exit 1
    fi
    printf '%s' '{"tagName":"b10799","targetCommitish":"abc123def4567890abc123def4567890abc12345","publishedAt":"2026-09-04T09:00:00Z","url":"https://github.com/ggml-org/llama.cpp/releases/tag/b10799"}'
    exit 0
fi
exit 1
MOCK_EOF
    chmod +x "${mock_dir}/gh"
}

# REST 列表 mock 载荷（_mock_curl_response 的 body 参数）：乱序数组，
# draft 时间最新（必须被滤除），次新为 pre-release b10799（应被选中）
_prerelease_rest_list='[{"tag_name":"b10800","target_commitish":"1111111111111111111111111111111111111111","draft":true,"prerelease":true,"published_at":"2026-09-04T10:00:00Z","html_url":"https://github.com/ggml-org/llama.cpp/releases/tag/b10800"},{"tag_name":"b10799","target_commitish":"abc123def4567890abc123def4567890abc12345","draft":false,"prerelease":true,"published_at":"2026-09-04T09:00:00Z","html_url":"https://github.com/ggml-org/llama.cpp/releases/tag/b10799"},{"tag_name":"v0.3.0","target_commitish":"fedcba0987654321fedcba0987654321fedcba09","draft":false,"prerelease":false,"published_at":"2026-08-25T10:22:58Z","html_url":"https://github.com/ggml-org/llama.cpp/releases/tag/v0.3.0"}]'

@test "_fetch_latest_release_gh pre-release mode: list → pick non-draft latest → view" {
    local mock_dir="${TEST_TMPDIR}/mock"
    _make_gh_dispatch_mock "$mock_dir"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release_gh 1'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b10799\tabc123def4567890abc123def4567890abc12345\t2026-09-04T09:00:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b10799')" ]
    # 调用序列：先 list 选 tag，再 view 取详情（两步契约）
    [ "$(cat "${mock_dir}/gh_calls.log")" = "$(printf 'list\nview')" ]
}

@test "_fetch_latest_release_gh pre-release mode: all-draft list yields failure" {
    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    cat > "${mock_dir}/gh" << 'MOCK_EOF'
#!/bin/bash
echo "$2" >> "$(dirname "$0")/gh_calls.log"
if [[ "$2" == "list" ]]; then
    printf '%s' '[{"tagName":"d1","isDraft":true,"publishedAt":"2026-09-04T10:00:00Z"}]'
    exit 0
fi
exit 1
MOCK_EOF
    chmod +x "${mock_dir}/gh"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release_gh 1 2>/dev/null'
    [ "$status" -eq 1 ]
    # 全 draft：选择器失败后不发起 view
    [ "$(cat "${mock_dir}/gh_calls.log")" = "list" ]
}

@test "_fetch_latest_release_curl pre-release mode: picks latest non-draft from list endpoint" {
    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 200 "$_prerelease_rest_list")"

    local isolated_tmp="${TEST_TMPDIR}/isolated_tmp"
    mkdir -p "$isolated_tmp"

    _run_fetch_with_path "$mock_dir" "TMPDIR='$isolated_tmp' _fetch_latest_release_curl 1"
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b10799\tabc123def4567890abc123def4567890abc12345\t2026-09-04T09:00:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b10799')" ]
    ! ls "$isolated_tmp"/llama_release.*.json 2>/dev/null
}

@test "_fetch_latest_release_curl pre-release mode returns 1 on invalid JSON" {
    local mock_dir="${TEST_TMPDIR}/mock"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/curl" \
        "$(_mock_curl_response 200 'not json')"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release_curl 1 2>&1'
    [ "$status" -eq 1 ]
}

@test "_fetch_latest_release forwards pre-release mode to gh adapter" {
    local mock_dir="${TEST_TMPDIR}/mock"
    _make_gh_dispatch_mock "$mock_dir"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release 1 2>/dev/null'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'b10799\tabc123def4567890abc123def4567890abc12345\t2026-09-04T09:00:00Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/b10799')" ]
    [ "$(cat "${mock_dir}/gh_calls.log")" = "$(printf 'list\nview')" ]
}

@test "_fetch_latest_release default mode still queries formal latest only" {
    # 目标契约的直接钉子：不带 include_prerelease 时不得触碰 list 路径
    #（/releases/latest 语义排除 pre-release），仍走单次 view
    local mock_dir="${TEST_TMPDIR}/mock"
    _make_gh_dispatch_mock "$mock_dir"

    _run_fetch_with_path "$mock_dir" '_fetch_latest_release 2>/dev/null'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'v0.3.0\tfedcba0987654321fedcba0987654321fedcba09\t2026-08-25T10:22:58Z\thttps://github.com/ggml-org/llama.cpp/releases/tag/v0.3.0')" ]
    [ "$(cat "${mock_dir}/gh_calls.log")" = "view" ]
}

@test "_resolve_target passes include_prerelease through seam" {
    _load_update

    local mock_dir="${TEST_TMPDIR}/mock"
    _make_gh_dispatch_mock "$mock_dir"
    # curl 一并 stub 掉：gh 万一失败也不得触网（离线测试纪律）
    _make_stub_exec "${mock_dir}/curl" "exit 1"
    PATH="${mock_dir}:$PATH"

    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    current_commit=$(git -C "$fake_repo" rev-parse HEAD)
    current_tag=""

    _resolve_target "" 1 > "${TEST_TMPDIR}/out.txt"
    [ "$release_tag" = "b10799" ]
    [ "$release_date" = "2026-09-04T09:00:00Z" ]
    grep -qF "对应 Commit: abc123d (abc123def4567890abc123def4567890abc12345)" "${TEST_TMPDIR}/out.txt"
}

@test "_clone_repo clones a local file:// repo with tags" {
    _load_update

    # 本地仓作 file:// origin:离线真实 clone(tags 随 clone 就位)
    local origin="${TEST_TMPDIR}/origin"
    mkdir -p "$origin"
    _init_git_repo "$origin"
    git -C "$origin" tag b7000

    local dest="${TEST_TMPDIR}/clone_dest"
    run _clone_repo "file://${origin}" "$dest"
    [ "$status" -eq 0 ]
    [ -f "${dest}/.git/config" ]
    [ "$(git -C "$dest" tag)" = "b7000" ]
}

@test "_clone_repo fails for non-existent url" {
    _load_update

    run _clone_repo "file://${TEST_TMPDIR}/no-such-repo" "${TEST_TMPDIR}/clone_dest_fail"
    [ "$status" -ne 0 ]
}

@test "_cleanup_clone_artifacts removes directory" {
    _load_update

    local dest="${TEST_TMPDIR}/half_cloned"
    mkdir -p "${dest}/.git"
    run _cleanup_clone_artifacts "$dest"
    [ "$status" -eq 0 ]
    [[ ! -d "$dest" ]]
}

@test "_cleanup_clone_artifacts tolerates missing directory" {
    _load_update

    run _cleanup_clone_artifacts "${TEST_TMPDIR}/never_existed"
    [ "$status" -eq 0 ]
}

@test "_ensure_source_repo no-op on non-empty directory" {
    _load_update

    # test_helper 已建好最小 git 仓库（非空）：url 不应被使用
    local before
    before=$(ls -A "$LLAMA_CPP_SRC")
    run _ensure_source_repo "file:///unused"
    [ "$status" -eq 0 ]
    [ "$(ls -A "$LLAMA_CPP_SRC")" = "$before" ]
}

@test "_ensure_source_repo clones when directory missing" {
    _load_update

    local origin="${TEST_TMPDIR}/origin"
    mkdir -p "$origin"
    _init_git_repo "$origin"
    git -C "$origin" tag b7000

    LLAMA_CPP_SRC="${TEST_TMPDIR}/fresh_src" run _ensure_source_repo "file://${origin}"
    [ "$status" -eq 0 ]
    [ -f "${TEST_TMPDIR}/fresh_src/.git/config" ]
    [ "$(git -C "${TEST_TMPDIR}/fresh_src" tag)" = "b7000" ]
}

@test "_ensure_source_repo clones into empty directory" {
    _load_update

    local origin="${TEST_TMPDIR}/origin"
    mkdir -p "$origin"
    _init_git_repo "$origin"
    mkdir -p "${TEST_TMPDIR}/empty_src"

    LLAMA_CPP_SRC="${TEST_TMPDIR}/empty_src" run _ensure_source_repo "file://${origin}"
    [ "$status" -eq 0 ]
    [ -f "${TEST_TMPDIR}/empty_src/.git/config" ]
}

@test "_ensure_source_repo fails when parent directory missing" {
    _load_update

    LLAMA_CPP_SRC="${TEST_TMPDIR}/no_such_parent/src" run _ensure_source_repo "file:///unused"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "父目录不存在" ]]
    [[ ! -e "${TEST_TMPDIR}/no_such_parent/src" ]]
}

@test "_ensure_source_repo cleans up after failed clone (missing dir start)" {
    _load_update

    LLAMA_CPP_SRC="${TEST_TMPDIR}/fail_src" run _ensure_source_repo "file://${TEST_TMPDIR}/no-such-repo"
    [ "$status" -ne 0 ]
    [[ ! -e "${TEST_TMPDIR}/fail_src" ]]
}

@test "_ensure_source_repo cleans up after failed clone (empty dir start)" {
    _load_update

    mkdir -p "${TEST_TMPDIR}/fail_empty"
    LLAMA_CPP_SRC="${TEST_TMPDIR}/fail_empty" run _ensure_source_repo "file://${TEST_TMPDIR}/no-such-repo"
    [ "$status" -ne 0 ]
    [[ ! -e "${TEST_TMPDIR}/fail_empty" ]]
}

@test "update.sh --help mentions auto-clone on missing source" {
    run bash "${BATS_TEST_DIRNAME}/../update.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" =~ "克隆" ]]
}

@test "_remote_repo_slug normalizes the same repo across URL forms" {
    # 回归：origin 比对曾按裸字符串进行——合法 SSH/scp clone 每次更新都被
    # 误报为"远程 origin 与预期不一致（可能是 fork）"
    _load_update
    run _remote_repo_slug "https://github.com/GGML-Org/llama.cpp.git"
    [ "$status" -eq 0 ]
    [ "$output" = "github.com/ggml-org/llama.cpp" ]
    run _remote_repo_slug "git@github.com:ggml-org/llama.cpp.git"
    [ "$output" = "github.com/ggml-org/llama.cpp" ]
    run _remote_repo_slug "ssh://git@github.com/ggml-org/llama.cpp"
    [ "$output" = "github.com/ggml-org/llama.cpp" ]
    run _remote_repo_slug "git://github.com/ggml-org/llama.cpp"
    [ "$output" = "github.com/ggml-org/llama.cpp" ]
}

@test "_remote_repo_slug keeps host segment (foreign-host same name still differs)" {
    _load_update
    run _remote_repo_slug "https://gitlab.com/ggml-org/llama.cpp"
    [ "$output" = "gitlab.com/ggml-org/llama.cpp" ]
    [ "$output" != "$(_remote_repo_slug "${REPO_URL}")" ]
}

@test "_check_local_repo does not warn fork for SSH origin of the same repo" {
    _load_update

    LLAMA_CPP_SRC="${TEST_TMPDIR}/llama.cpp"
    git -C "$LLAMA_CPP_SRC" remote add origin "git@github.com:ggml-org/llama.cpp.git"
    run _check_local_repo
    [ "$status" -eq 0 ]
    [[ "$output" != *"远程 origin 与预期不一致"* ]]

    # 真正的 fork 仍须告警
    git -C "$LLAMA_CPP_SRC" remote set-url origin "git@github.com:someone-else/llama.cpp.git"
    run _check_local_repo
    [[ "$output" =~ "远程 origin 与预期不一致" ]]
}

# --- 凭据脱敏与带 userinfo 的 origin 归一化 ---

@test "_remote_repo_slug strips userinfo so a credentialed origin is the same repo" {
    # 回归：user:token@ 里的冒号曾被当作 scp 形态的分隔符改写，同一仓库的
    # 带凭据形态永远不相等，每次更新都误报 fork
    _load_update
    local expected
    expected=$(_remote_repo_slug "https://github.com/ggml-org/llama.cpp")
    [ "$(_remote_repo_slug "https://user:token@github.com/ggml-org/llama.cpp.git")" = "$expected" ]
    [ "$(_remote_repo_slug "https://x-access-token:token@github.com/ggml-org/llama.cpp")" = "$expected" ]
    # 路径里的 @ 不是 userinfo，不受影响
    [ "$(_remote_repo_slug "https://github.com/ggml-org/llama.cpp@odd")" = "github.com/ggml-org/llama.cpp@odd" ]
}

@test "_redact_url removes userinfo before printing" {
    _load_update
    [ "$(_redact_url "https://user:token@github.com/o/r.git")" = "https://github.com/o/r.git" ]
    [ "$(_redact_url "https://x-access-token:token@github.com/o/r")" = "https://github.com/o/r" ]
    # 无 userinfo 的 URL 原样返回
    [ "$(_redact_url "https://github.com/ggml-org/llama.cpp")" = "https://github.com/ggml-org/llama.cpp" ]
    # scp 形态（无 scheme://）原样返回
    [ "$(_redact_url "git@github.com:ggml-org/llama.cpp.git")" = "git@github.com:ggml-org/llama.cpp.git" ]
}

@test "_check_local_repo never prints credentials embedded in the origin URL" {
    # 回归：`git remote get-url origin` 原样返回内嵌凭据，此前被直接回显到 stdout
    # （进而落入重定向的日志）。dummy-secret 只是字面量，不是真实凭据
    _load_update
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    local secret='dummy-secret-123'
    git -C "$fake_repo" remote add origin "https://user:${secret}@github.com/example/repo.git"
    LLAMA_CPP_SRC="$fake_repo" run _check_local_repo
    [ "$status" -eq 0 ]
    [[ "$output" != *"${secret}"* ]]
    [[ "$output" == *"当前: https://github.com/example/repo.git"* ]]
}

# --- 子模块残留清理的归属判断 ---

@test "_cleanup_stale_submodules spares submodules of an untracked nested repo" {
    # 回归：gitdir 模式 */.git/modules/* 对任何仓库的子模块都成立——用户克隆进源码树
    # 的另一个项目（未跟踪目录）里已初始化的子模块同样写着 gitdir: ../.git/modules/x，
    # 仅凭模式会把它的子模块工作树（含本地修改）当作残留 rm -rf。指针必须落在本仓库
    # 自己的 .git/modules/ 之内才删除
    _load_update
    local fake_repo="${TEST_TMPDIR}/host_repo"
    local outer="${TEST_TMPDIR}/outer"
    local lib="${TEST_TMPDIR}/outer_lib"
    mkdir -p "$fake_repo" "$outer" "$lib"
    _init_git_repo "$fake_repo"
    _init_git_repo "$outer"
    _init_git_repo "$lib"
    echo tracked > "$lib/tracked.txt"
    git -C "$lib" add tracked.txt
    git -C "$lib" commit -q -m tracked
    git -C "$outer" -c protocol.file.allow=always submodule add -q "$lib" lib
    git -C "$outer" commit -q -m add-lib

    # 未跟踪的嵌套仓库：外层项目连同其子模块一起克隆进源码树
    git -c protocol.file.allow=always clone -q --recurse-submodules "file://$outer" "${fake_repo}/extra"
    [[ -f "${fake_repo}/extra/lib/.git" ]]
    grep -q 'gitdir: .*\.git/modules/lib' "${fake_repo}/extra/lib/.git"
    echo "local work" > "${fake_repo}/extra/lib/local.txt"
    [[ -z "$(git -C "$fake_repo" ls-files extra)" ]]  # 前置：extra 未被跟踪

    LLAMA_CPP_SRC="$fake_repo" run _cleanup_stale_submodules
    [ "$status" -eq 0 ]
    [[ "$output" != *"清理旧子模块"* ]]
    [[ -f "${fake_repo}/extra/lib/tracked.txt" ]]
    [[ -f "${fake_repo}/extra/lib/local.txt" ]]
}

@test "_cleanup_stale_submodules removes a stale submodule with an absolute gitdir pointer" {
    # 回归：归属判断曾对绝对指针也无条件拼接仓库路径，被误判为仓库之外而永不清理
    _load_update
    local fake_repo="${TEST_TMPDIR}/stale_abs_repo"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    mkdir -p "${fake_repo}/old_sub" "${fake_repo}/.git/modules/old_sub"
    echo "gitdir: ${fake_repo}/.git/modules/old_sub" > "${fake_repo}/old_sub/.git"
    touch "${fake_repo}/.git/modules/old_sub/config"
    LLAMA_CPP_SRC="$fake_repo" run _cleanup_stale_submodules
    [ "$status" -eq 0 ]
    [[ "$output" =~ "清理旧子模块" ]]
    [[ ! -d "${fake_repo}/old_sub" ]]
    [[ ! -d "${fake_repo}/.git/modules/old_sub" ]]
}

@test "_cleanup_stale_submodules spares an absolute gitdir pointer into another repository" {
    _load_update
    local fake_repo="${TEST_TMPDIR}/host_abs_repo"
    mkdir -p "$fake_repo" "${TEST_TMPDIR}/other/.git/modules/x"
    _init_git_repo "$fake_repo"
    mkdir -p "${fake_repo}/extra"
    echo "gitdir: ${TEST_TMPDIR}/other/.git/modules/x" > "${fake_repo}/extra/.git"
    echo "user data" > "${fake_repo}/extra/notes.txt"
    LLAMA_CPP_SRC="$fake_repo" run _cleanup_stale_submodules
    [ "$status" -eq 0 ]
    [[ "$output" != *"清理旧子模块"* ]]
    [[ -f "${fake_repo}/extra/notes.txt" ]]
}

@test "_path_abs_lexical folds dot segments without requiring existence" {
    _load_update
    [ "$(_path_abs_lexical "/a/b/../c/./d")" = "/a/c/d" ]
    [ "$(_path_abs_lexical "/a/../../x")" = "/x" ]
    [ "$(_path_abs_lexical "/")" = "/" ]
    local rel_out
    rel_out=$(cd "${TEST_TMPDIR}" && _path_abs_lexical "sub/../../sib")
    [ "$rel_out" = "$(dirname "${TEST_TMPDIR}")/sib" ]
}

# --- _resolve_target：分支形 target_commitish ---

@test "_resolve_target: branch-shaped target_commitish never short-circuits as already latest" {
    # 回归：release 查询的 target_commitish 若是分支名（≥7 字符），旧实现用本地
    # （fetch 之前的）同名分支引用与 HEAD 比较——相等即误报"本地已是最新"并跳过更新
    _load_update
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    git -C "$fake_repo" checkout -q -b develop
    _session_capture_current
    _fetch_latest_release() { printf 'b9000\tdevelop\t2026-01-01T00:00:00Z\thttps://example.invalid/x\n'; }
    llama_check_build_health() { return 0; }
    _resolve_target '' 0 > "${TEST_TMPDIR}/out.txt"
    [ "$need_source_update" -eq 1 ]
    [ "$skip_update" -eq 0 ]
    [[ "$output" != *"本地已是最新 commit"* ]]
}

# --- _build_with_rollback：锁被占用不等于构建失败 ---

@test "_build_with_rollback: lock-busy exit code from build.sh does not roll back" {
    # 回归：build.sh 取锁失败曾与真实构建失败同用退出码 1——update.sh 等锁 300 秒
    # 超时后无锁回滚，把源码树从持锁进程脚下切走。专属退出码须直接退出、不回滚
    _load_update
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    local mock_dir="${TEST_TMPDIR}/mockbin"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/bash" 'echo "STUB-BUILD lock-busy"; exit 3'
    run env PATH="${mock_dir}:$PATH" LLAMA_CPP_SRC="$fake_repo" LOCK_FILE="${TEST_TMPDIR}/test.lock" \
        /bin/bash -c '
            _LLAMA_SOURCE_ONLY=1 source "$1"
            need_source_update=1; current_commit=abc1234; release_tag=b9000
            _rollback() { echo "ROLLBACK-CALLED"; }
            _ensure_lock_for_rollback() { echo "ENSURE-LOCK-CALLED"; }
            _print_recovery_steps() { echo "RECOVERY-CALLED"; }
            _build_with_rollback
        ' _ "${BATS_TEST_DIRNAME}/../update.sh"
    [ "$status" -eq 3 ]
    [[ "$output" == *"STUB-BUILD lock-busy"* ]]
    [[ "$output" == *"另一进程正在构建"* ]]
    [[ "$output" != *"ROLLBACK-CALLED"* ]]
    [[ "$output" != *"ENSURE-LOCK-CALLED"* ]]
}

@test "_build_with_rollback: pure rebuild lock-busy reports without rollback semantics" {
    _load_update
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    local mock_dir="${TEST_TMPDIR}/mockbin"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/bash" 'exit 3'
    run env PATH="${mock_dir}:$PATH" LLAMA_CPP_SRC="$fake_repo" LOCK_FILE="${TEST_TMPDIR}/test.lock" \
        /bin/bash -c '
            _LLAMA_SOURCE_ONLY=1 source "$1"
            need_source_update=0
            _rollback() { echo "ROLLBACK-CALLED"; }
            _build_with_rollback
        ' _ "${BATS_TEST_DIRNAME}/../update.sh"
    [ "$status" -eq 3 ]
    [[ "$output" == *"文件锁被占用"* ]]
    [[ "$output" != *"ROLLBACK-CALLED"* ]]
}

@test "_build_with_rollback: real build failure still rolls back" {
    # 对照：退出码 1 仍是普通构建失败 → 回滚 → 回滚后重建
    _load_update
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    local mock_dir="${TEST_TMPDIR}/mockbin"
    mkdir -p "$mock_dir"
    # 桩 build.sh：首次调用失败（触发回滚），回滚后的重建成功
    _make_stub_exec "${mock_dir}/bash" \
        "if [[ -f '${TEST_TMPDIR}/rebuilt' ]]; then echo STUB-BUILD ok; exit 0; fi; touch '${TEST_TMPDIR}/rebuilt'; echo STUB-BUILD fail; exit 1"
    run env PATH="${mock_dir}:$PATH" LLAMA_CPP_SRC="$fake_repo" LOCK_FILE="${TEST_TMPDIR}/test.lock" \
        /bin/bash -c '
            _LLAMA_SOURCE_ONLY=1 source "$1"
            need_source_update=1; current_commit=abc1234; release_tag=b9000
            _rollback() { echo "ROLLBACK-CALLED"; return 0; }
            _ensure_lock_for_rollback() { return 0; }
            _print_success_summary() { echo "SUMMARY-CALLED"; }
            _build_with_rollback
        ' _ "${BATS_TEST_DIRNAME}/../update.sh"
    [ "$status" -eq 2 ]
    [[ "$output" == *"ROLLBACK-CALLED"* ]]
    [[ "$output" == *"SUMMARY-CALLED"* ]]
}

# --- 中断处理 ---

@test "_cleanup_on_interrupt survives a second termination signal and finishes the rollback" {
    # 回归：处理函数曾先 llama_cleanup_trap 再回滚——回滚期间再按一次 Ctrl-C，
    # 解除后的信号按默认处置直接杀死脚本，回滚停在中途且没有任何提示。
    # 用 SIGTERM 而非 SIGINT 复现：bats 的测试 shell 未开启作业控制，其后台作业
    # 启动时即忽略 SIGINT（POSIX 规定，进入 shell 时被忽略的信号无法再设 trap）；
    # "处理函数运行期间再次到达终止信号"的机制对两者相同
    local driver="${TEST_TMPDIR}/driver.sh"
    cat > "$driver" <<'DRV'
#!/bin/bash
_LLAMA_SOURCE_ONLY=1 source "$1/update.sh"
_rollback() { echo "ROLLBACK-START"; sleep 2; echo "ROLLBACK-DONE"; }
_ensure_lock_for_rollback() { return 0; }
current_commit=abc1234
trap '_cleanup_on_interrupt 143' INT TERM HUP
echo "READY"
sleep 30
DRV
    env -i HOME="${TEST_TMPDIR}" PATH=/usr/bin:/bin LLAMA_CPP_SRC="${TEST_TMPDIR}/llama.cpp" \
        LOCK_FILE="${TEST_TMPDIR}/test.lock" bash "$driver" "${BATS_TEST_DIRNAME}/.." \
        > "${TEST_TMPDIR}/out.txt" 2>&1 &
    local pid=$!
    local i
    for i in $(seq 1 50); do
        grep -q "READY" "${TEST_TMPDIR}/out.txt" 2>/dev/null && break
        sleep 0.1
    done
    local child
    local rc=0
    child=$(pgrep -P "$pid" | head -n 1)
    kill -TERM "$pid" "$child" 2>/dev/null    # 第一次终止信号：脚本与其前台子进程
    sleep 0.5
    child=$(pgrep -P "$pid" | head -n 1)
    kill -TERM "$pid" "$child" 2>/dev/null    # 第二次终止信号：落在回滚期间
    wait "$pid" || rc=$?
    if [ "$rc" -ne 143 ] || ! grep -q "ROLLBACK-DONE" "${TEST_TMPDIR}/out.txt"; then
        echo "rc=$rc"; cat "${TEST_TMPDIR}/out.txt"
        return 1
    fi
}

@test "_cleanup_on_interrupt stops a running build child before rolling back" {
    # 回归：`bash build.sh` 曾是前台子进程——只发给 update.sh 自身 PID 的 SIGTERM
    # 要等子进程结束才触发 trap。后台启动 + wait 后，trap 即时执行、停止子进程、回滚
    local driver="${TEST_TMPDIR}/driver.sh"
    cat > "$driver" <<'DRV'
#!/bin/bash
_LLAMA_SOURCE_ONLY=1 source "$1/update.sh"
llama_release_lock() { return 0; }
_rollback() { echo "ROLLBACK-CALLED"; }
_ensure_lock_for_rollback() { return 0; }
current_commit=abc1234; need_source_update=1; release_tag=b9000
# 与 _update_source 相同的 trap 注册（_build_with_rollback 自身不注册，由 main 的
# _update_source 阶段完成——这里只驱动构建阶段）
trap '_cleanup_on_interrupt 143' INT TERM HUP
_build_with_rollback
DRV
    local stub_build="${TEST_TMPDIR}/build.sh"
    cat > "$stub_build" <<'BLD'
#!/bin/bash
sleep 300 &
n=$!
echo "CHILD-UP $n"
wait "$n"
BLD
    chmod +x "$stub_build"
    # BUILD_SCRIPT 是 readonly：在 update.sh 顶层之后无法改写，故以 PATH 上的 bash 桩
    # 转发到桩 build.sh
    local mock_dir="${TEST_TMPDIR}/mockbin"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/bash" "exec /bin/bash '${stub_build}'"
    env -i HOME="${TEST_TMPDIR}" PATH="${mock_dir}:/usr/bin:/bin" LLAMA_CPP_SRC="${TEST_TMPDIR}/llama.cpp" \
        LOCK_FILE="${TEST_TMPDIR}/test.lock" /bin/bash "$driver" "${BATS_TEST_DIRNAME}/.." \
        > "${TEST_TMPDIR}/out.txt" 2>&1 &
    local pid=$!
    local i ninja_pid
    for i in $(seq 1 50); do
        ninja_pid=$(sed -n 's/^CHILD-UP //p' "${TEST_TMPDIR}/out.txt" 2>/dev/null | head -n 1)
        [[ -n "$ninja_pid" ]] && break
        sleep 0.1
    done
    [[ -n "$ninja_pid" ]]
    local rc=0
    kill -TERM "$pid"        # 仅发给 update.sh 所在的 bash 进程
    wait "$pid" || rc=$?
    if [ "$rc" -ne 143 ] || ! grep -q "ROLLBACK-CALLED" "${TEST_TMPDIR}/out.txt"; then
        echo "rc=$rc"; cat "${TEST_TMPDIR}/out.txt"
        kill -KILL "$ninja_pid" 2>/dev/null
        return 1
    fi
    # 子进程树已停止：桩 build.sh 的后代（sleep）不再存活
    if kill -0 "$ninja_pid" 2>/dev/null; then
        kill -KILL "$ninja_pid" 2>/dev/null
        false
    fi
}

@test "_update_source arms SIGHUP alongside SIGINT/SIGTERM" {
    # 终端关闭/SSH 断线投递 SIGHUP：此前不在 trap 列表里，脚本按默认处置直接死亡，
    # 已切换的源码不回滚
    _load_update
    local fake_repo="${TEST_TMPDIR}/src_repo"
    local origin_repo="${TEST_TMPDIR}/origin.git"
    mkdir -p "$fake_repo"
    _init_git_repo "$fake_repo"
    git -C "$fake_repo" tag b4000
    git clone -q --bare "$fake_repo" "$origin_repo"
    git -C "$fake_repo" remote add origin "$origin_repo"
    LLAMA_CPP_SRC="$fake_repo"
    _session_capture_current
    _session_set_target "b4000" ""
    _update_source > /dev/null 2>&1
    local handler
    handler=$(trap -p SIGHUP 2>&1 || true)
    [[ "$handler" =~ "_cleanup_on_interrupt 129" ]]
    llama_cleanup_trap
    handler=$(trap -p SIGHUP 2>&1 || true)
    [[ "$handler" == "" ]]
}

# --- release 查询期间中断：临时文件不遗留 ---
# Usage: _assert_release_tmp_removed <parent-only|group>
# 以慢速 curl 桩驱动 _resolve_target（经 seam 走 curl adapter），查询进行中发 SIGTERM：
# parent-only 只发给 update.sh 所在进程（kill <pid> / 只信号主进程的监管器），
# group 发给整个进程组（终端 Ctrl-C 的信号投递形态）。两种情形下父 shell 创建的
# llama_release.*.json 都必须被退出漏斗删除。
_assert_release_tmp_removed() {
    local mode="$1"
    local driver="${TEST_TMPDIR}/driver.sh"
    local mock_dir="${TEST_TMPDIR}/mockbin"
    local tmpdir="${TEST_TMPDIR}/tmpdir"
    mkdir -p "$mock_dir" "$tmpdir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    cat > "${mock_dir}/curl" <<'CURL'
#!/bin/bash
tmp=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) tmp="$2"; shift 2 ;;
        -w|-H) shift 2 ;;
        --*) shift ;;
        *) shift ;;
    esac
done
# 与真实 curl 一致：传输开始前就打开输出文件——之后路径被 unlink 也不会重新出现
exec 3>"$tmp"
echo "$$ $tmp" >> "$CURL_STUB_LOG"
sleep 4
printf '%s' '{"tag_name":"b9000","target_commitish":"abc123def4567890abc123def4567890abc12345","published_at":"2026-01-01T00:00:00Z","html_url":"https://example.invalid/x"}' >&3
echo 200
CURL
    chmod +x "${mock_dir}/curl"
    cat > "$driver" <<'DRV'
#!/bin/bash
# 模拟 update.sh 的只读阶段：持锁 → 只读阶段 trap → release 查询
_LLAMA_SOURCE_ONLY=1 source "$1/update.sh"
LLAMA_CPP_SRC="$2"
LOCK_FILE="$3"
export TMPDIR="$4"
CURL_STUB_LOG="$5"
export CURL_STUB_LOG
llama_acquire_lock || exit 9
_arm_readonly_traps
_session_capture_current
_fetch_latest_release_gh() { return 1; }
_resolve_target '' 0
echo "QUERY-RETURNED"
DRV
    local log="${TEST_TMPDIR}/curl.log"
    if [[ "$mode" == "group" ]]; then
        env -i HOME="${TEST_TMPDIR}" PATH="${mock_dir}:/usr/bin:/bin" \
            setsid /bin/bash "$driver" "${BATS_TEST_DIRNAME}/.." "${TEST_TMPDIR}/llama.cpp" \
            "${TEST_TMPDIR}/test.lock" "$tmpdir" "$log" > "${TEST_TMPDIR}/out.txt" 2>&1 &
    else
        env -i HOME="${TEST_TMPDIR}" PATH="${mock_dir}:/usr/bin:/bin" \
            /bin/bash "$driver" "${BATS_TEST_DIRNAME}/.." "${TEST_TMPDIR}/llama.cpp" \
            "${TEST_TMPDIR}/test.lock" "$tmpdir" "$log" > "${TEST_TMPDIR}/out.txt" 2>&1 &
    fi
    local pid=$! i stub_pid="" tmp_path=""
    for i in $(seq 1 100); do
        [[ -s "$log" ]] && break
        sleep 0.1
    done
    if ! read -r stub_pid tmp_path < "$log"; then
        kill -KILL "$pid" 2>/dev/null
        cat "${TEST_TMPDIR}/out.txt"
        false
    fi
    [[ -f "$tmp_path" ]]    # 前置：查询进行中，父 shell 创建的临时文件存在
    if [[ "$mode" == "group" ]]; then
        kill -TERM -- "-$pid"
    else
        kill -TERM "$pid"
    fi
    local rc=0
    wait "$pid" || rc=$?
    if kill -0 "$stub_pid" 2>/dev/null; then
        # parent-only 情形下 curl 桩是孤儿，仍在传输：等它结束再检查
        for i in $(seq 1 80); do
            kill -0 "$stub_pid" 2>/dev/null || break
            sleep 0.1
        done
    fi
    if kill -0 "$stub_pid" 2>/dev/null; then
        kill -KILL "$stub_pid" 2>/dev/null
        false
    fi
    if [ "$rc" -ne 143 ] || [[ -e "$tmp_path" ]] || [[ -n "$(ls "${tmpdir}"/llama_release.* 2>/dev/null)" ]]; then
        echo "rc=$rc tmp=${tmp_path} exists=$([[ -e "$tmp_path" ]] && echo yes || echo no)"
        cat "${TEST_TMPDIR}/out.txt"
        return 1
    fi
}

@test "SIGTERM to update.sh only during the release query removes its temp file" {
    # 回归：curl adapter 曾在命令替换的子 shell 里登记临时文件，父 shell 的退出漏斗
    # 看不到它——只发给父进程 PID 的 SIGTERM 会让 llama_release.*.json 遗留在 $TMPDIR
    _assert_release_tmp_removed "parent-only"
}

@test "SIGTERM to the process group during the release query removes its temp file" {
    _assert_release_tmp_removed "group"
}

@test "_resolve_target removes its temp file after a successful query" {
    _load_update
    local fake_repo="${TEST_TMPDIR}/llama.cpp"
    local mock_dir="${TEST_TMPDIR}/mockbin"
    mkdir -p "$mock_dir" "${TEST_TMPDIR}/tmpdir"
    _make_stub_exec "${mock_dir}/gh" "exit 1"
    _make_stub_exec "${mock_dir}/curl" "$(_mock_curl_response 200 '{"tag_name":"b9000","target_commitish":"abc123def4567890abc123def4567890abc12345","published_at":"2026-01-01T00:00:00Z","html_url":"https://example.invalid/x"}')"
    export TMPDIR="${TEST_TMPDIR}/tmpdir"
    PATH="${mock_dir}:$PATH" _resolve_target > "${TEST_TMPDIR}/out.txt"
    [ "$release_tag" = "b9000" ]
    [[ -z "$(ls "${TEST_TMPDIR}/tmpdir"/llama_release.* 2>/dev/null)" ]]
    [[ -z "${_LLAMA_RUN_SILENT_TMP:-}" ]]
}
