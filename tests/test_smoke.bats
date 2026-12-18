#!/usr/bin/env bats

load test_helper

@test "shellcheck is available" {
    command -v shellcheck
}

@test "all scripts pass bash -n syntax check" {
    for script in common.sh config.sh build.sh update.sh run_env.sh pr_env.sh; do
        run bash -n "${BATS_TEST_DIRNAME}/../${script}"
        [ "$status" -eq 0 ]
    done
}

@test "all scripts have correct shebang line" {
    for script in common.sh config.sh build.sh update.sh run_env.sh pr_env.sh; do
        local first_line
        first_line=$(head -1 "${BATS_TEST_DIRNAME}/../${script}")
        [[ "$first_line" == "#!/bin/bash" ]]
    done
}

@test "config.sh exports all expected variables" {
    # 在子 shell 中 source config.sh
    run bash -c "
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        [[ -n \"\${LLAMA_CPP_SRC}\" ]]
        [[ -n \"\${REPO}\" ]]
        [[ -n \"\${LLAMA_HELPER_VERSION}\" ]]
        [[ -n \"\${MIN_FREE_DISK_GB}\" ]]
    "
    [ "$status" -eq 0 ]
}

@test "config.sh honors environment variable overrides" {
    # config.sh 用 \${VAR:-default} 模式——环境变量应优先
    run bash -c "
        LLAMA_CPP_SRC='/custom/src/path'
        CMAKE_BUILD_TYPE='Debug'
        CMAKE_CUDA_ARCHITECTURES='86'
        GGML_BLAS='OFF'
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        [[ \"\$LLAMA_CPP_SRC\" == \"/custom/src/path\" ]]
        [[ \"\$CMAKE_BUILD_TYPE\" == \"Debug\" ]]
        [[ \"\$CMAKE_CUDA_ARCHITECTURES\" == \"86\" ]]
        [[ \"\$GGML_BLAS\" == \"OFF\" ]]
    "
    [ "$status" -eq 0 ]
}

@test "config.sh default LLAMA_CPP_SRC resolves to sibling llama.cpp independent of cwd" {
    # 新默认：项目同级的 llama.cpp，基于 config.sh 自身位置派生并规范化，
    # 不依赖调用者 cwd，也不写死任何机器绝对路径
    local helper_root expected
    helper_root="$(cd "${BATS_TEST_DIRNAME}/.." >/dev/null && pwd)"
    expected="$(cd "${helper_root}/.." >/dev/null && pwd)/llama.cpp"
    run bash -c "
        unset LLAMA_CPP_SRC
        cd /tmp
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        printf '%s' \"\$LLAMA_CPP_SRC\"
    "
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ]
}

@test "LLAMA_CMAKE_KNOBS contains exactly the expected cmake knobs" {
    # 旋钮表是 cmake -D 透传的单一事实来源；新增/删除旋钮需同步更新此清单
    run bash -c "
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        expected='CMAKE_BUILD_TYPE CMAKE_CUDA_ARCHITECTURES CMAKE_CUDA_FLAGS GGML_CUDA GGML_CUDA_FA GGML_CUDA_FA_QUANTS GGML_CUDA_GRAPHS GGML_CUDA_NCCL GGML_NATIVE GGML_BLAS GGML_BLAS_VENDOR GGML_OPENMP GGML_CPU_REPACK GGML_LLAMAFILE LLAMA_BUILD_TESTS'
        [[ \"\${LLAMA_CMAKE_KNOBS[*]}\" == \"\$expected\" ]]
    "
    [ "$status" -eq 0 ]
}

@test "every knob in LLAMA_CMAKE_KNOBS has a non-empty definition" {
    # 表内名字必须对应已定义变量，否则 build.sh 的 \${!knob} 间接展开会在 set -u 下中止
    run bash -c "
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        [[ \${#LLAMA_CMAKE_KNOBS[@]} -gt 0 ]] || exit 1
        for knob in \"\${LLAMA_CMAKE_KNOBS[@]}\"; do
            [[ -n \"\${!knob}\" ]] || { echo \"knob undefined or empty: \$knob\"; exit 1; }
        done
    "
    [ "$status" -eq 0 ]
}

@test "every variable in config.sh build section is listed in LLAMA_CMAKE_KNOBS" {
    # 反向同步：构建配置节新增的 VAR=\${VAR:-...} 定义必须登记到旋钮表
    run bash -c "
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        names=\$(sed -n '/^# --- 构建配置/,/^# --- /p' '${BATS_TEST_DIRNAME}/../config.sh' \
            | grep -oP '^[A-Z_]+(?==)' | sort -u)
        [[ -n \"\$names\" ]] || exit 1
        for name in \$names; do
            printf '%s\n' \"\${LLAMA_CMAKE_KNOBS[@]}\" | grep -qx \"\$name\" \
                || { echo \"missing from LLAMA_CMAKE_KNOBS: \$name\"; exit 1; }
        done
    "
    [ "$status" -eq 0 ]
}

@test "no script mixes tabs and spaces for indentation" {
    # 所有 .sh 脚本按 .editorconfig 使用空格缩进
    # grep 退出码三态须区分：0=命中 tab（违规）、1=无匹配（通过）、
    # ≥2=grep 自身错误（文件缺失/无 PCRE）——此前 `&& exit 1 || true`
    # 把 rc≥2 吞掉，测试在什么都没检查的情况下空转常绿（已实证风险）
    run bash -c "
        for s in common.sh config.sh build.sh update.sh run_env.sh pr_env.sh; do
            out=\$(grep -nP '^\t' '${BATS_TEST_DIRNAME}/../'\$s 2>&1)
            rc=\$?
            if [ \"\$rc\" -eq 0 ]; then echo \"tab indentation in \$s: \$out\"; exit 1; fi
            if [ \"\$rc\" -ge 2 ]; then echo \"grep error on \$s: \$out\"; exit 1; fi
        done
        exit 0
    "
    [ "$status" -eq 0 ]
}

@test "config.sh rejects direct execution" {
    run bash "${BATS_TEST_DIRNAME}/../config.sh"
    [ "$status" -ne 0 ]
    [[ "$output" =~ "source" ]]
}

@test "update.sh git invocations all use explicit -C \$LLAMA_CPP_SRC" {
    # C3 契约：update.sh 不再 cd 进仓库（cwd 环境契约已拆除），每个 git 调用
    # （含 _print_recovery_steps 打印给用户的恢复指引）都必须显式携带 -C。
    # sed 先剥行尾注释；第一个 grep 找「git 后随空白」的行——.git/config 等
    # 路径组件（后随 / 或 "）与 gitdir:/"git" 等形态天然不匹配；
    # 第二个 grep 放行紧跟 -C "$LLAMA_CPP_SRC" 的调用——含恢复指引在双引号
    # 字符串内的转义形态 -C \"${LLAMA_CPP_SRC}\"（空格路径下指引可复制执行）。
    # 已知局限（行级检查）：submodule foreach 的内层 'git diff' 由 foreach 自身
    # 提供 cwd，属合法裸调用，靠同行的外层 git -C 放行；git clone 是结构性
    # 例外（目标目录尚不存在，-C 无意义），集中在 _clone_repo 一行并在此登记。
    local violations
    violations=$(grep -vE '^[[:space:]]*#' "${BATS_TEST_DIRNAME}/../update.sh" \
        | sed 's/[[:space:]]#.*$//' \
        | grep -nE 'git[[:space:]]' \
        | grep -vE 'git[[:space:]]+-C[[:space:]]+\\?"?\$\{?LLAMA_CPP_SRC\}?\\?"?|git[[:space:]]+clone' || true)
    if [ -n "$violations" ]; then
        printf '未显式携带 -C 的 git 调用:\n%s\n' "$violations"
    fi
    [ -z "$violations" ]
}

@test "cwd-restore machinery removed: no orig_dir/llama_cd_back/_die_back in scripts" {
    # C3 契约：cwd 环境契约拆除后，保存/恢复工作目录的机制不应再存在
    run bash -c "
        ! grep -nE 'llama_cd_back|_die_back|orig_dir' \
            '${BATS_TEST_DIRNAME}/../update.sh' '${BATS_TEST_DIRNAME}/../common.sh'
    "
    [ "$status" -eq 0 ]
}

@test "release fetchers do not write release_* globals" {
    # C5 契约：_fetch_latest_release（seam）与两个 adapter 经 stdout 返回
    # TAB 行；release_* 全局的写入已收敛到具名入口，fetcher 函数体内
    # 不得出现 release_* 赋值
    local fn body
    for fn in _fetch_latest_release _fetch_latest_release_gh _fetch_latest_release_curl; do
        body=$(sed -n "/^${fn}()/,/^}/p" "${BATS_TEST_DIRNAME}/../update.sh")
        [ -n "$body" ] || { echo "function missing: ${fn}"; return 1; }
        if grep -qE 'release_(tag|commit|date|url)=' <<< "$body"; then
            echo "${fn} writes release_* globals:"
            grep -nE 'release_(tag|commit|date|url)=' <<< "$body"
            return 1
        fi
    done
}

@test "_resolve_target contains no gh/curl adapter selection logic" {
    # C5 契约：gh 认证检测与 curl 回退的选择逻辑收进 _fetch_latest_release
    # seam 内部；_resolve_target 只剩版本对比本职
    local body
    body=$(sed -n '/^_resolve_target()/,/^}/p' "${BATS_TEST_DIRNAME}/../update.sh")
    [ -n "$body" ]
    ! grep -qE 'command -v gh|gh auth status|_fetch_latest_release_gh|_fetch_latest_release_curl' <<< "$body"
}

@test "update.sh session state: exactly 7 globals, each initialized once at script level" {
    # C4 契约：会话全局从 15 个收敛到 7 个——脚本级（顶格）赋值仅为状态节
    # 初始化，每个变量恰好一次；过程式写入全部收敛在具名入口内。
    # 逐变量钉"恰好一次"：只数总数时，某变量初始化两次+另一变量漏初始化
    # 仍得 7，会假绿
    local v count
    for v in current_commit current_tag current_branch release_tag release_date need_source_update skip_update; do
        count=$(grep -cE "^${v}=" "${BATS_TEST_DIRNAME}/../update.sh")
        [ "$count" -eq 1 ] || { echo "${v}: 脚本级初始化 ${count} 次（期望恰好 1 次）"; return 1; }
    done
}

@test "update.sh derived/localized state names no longer exist" {
    # C4 契约：current_short/release_short 已由 _short_sha 派生——全文件不得
    # 再出现（连局部变量也不应绕过派生机制）；actual_*/target_version/
    # release_commit/release_url 已局部化或参数化——不得再有脚本级顶格赋值
    # 断言须逐条显式判定：bats 的 errexit 不作用于 `!` 取反的命令，此前第一条
    # `! grep` 失败后直接被下一行覆盖，用例结果只取决于最后一条命令（假绿）。
    # 只检查非注释行：注释里提到旧名字（说明其已被替代）不构成引用
    local body
    body=$(grep -vE '^[[:space:]]*#' "${BATS_TEST_DIRNAME}/../update.sh")
    if grep -nE '\bcurrent_short\b|\brelease_short\b' <<< "$body"; then
        echo "已消除的名字仍被引用（见上方行号）"
        return 1
    fi
    if grep -nE '^(actual_commit|actual_tag|target_version|release_commit|release_url)=' <<< "$body"; then
        echo "已局部化/参数化的状态出现脚本级顶格赋值（见上方行号）"
        return 1
    fi
}

@test "scripts locate their siblings when invoked through a symlink" {
    # 回归：SCRIPT_DIR/引导目录曾直接取 BASH_SOURCE[0] 的 dirname——经符号链接调用
    # （如 ~/.local/bin 里的包装链接）时那是链接所在目录，找不到同目录的
    # common.sh/config.sh，连 --help/--version 都失败（已实证）
    local bin_dir="${TEST_TMPDIR}/bin"
    mkdir -p "$bin_dir"
    ln -s "${BATS_TEST_DIRNAME}/../run_env.sh" "${bin_dir}/llama-env"
    ln -s "${BATS_TEST_DIRNAME}/../build.sh" "${bin_dir}/llama-build"
    run env CONDA_AUTO_ACTIVATE=0 bash -c "source '${bin_dir}/llama-env' --version"
    [ "$status" -eq 0 ]
    [[ "$output" == *"llama.cpp_helper"* ]]
    run bash "${bin_dir}/llama-build" --version
    [ "$status" -eq 0 ]
    [[ "$output" == *"llama.cpp_helper"* ]]
}

@test "config.sh lets an empty CMAKE_CUDA_FLAGS override clear the default" {
    # 回归：该旋钮曾用 ${VAR:-default}，显式置空会被静默换回 --threads=0——
    # 空值是有意义的覆盖（不附加任何 nvcc 标志）
    run bash -c "
        CMAKE_CUDA_FLAGS=''
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        printf '[%s]' \"\$CMAKE_CUDA_FLAGS\"
    "
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
    # 未设置时仍是默认值
    run bash -c "
        unset CMAKE_CUDA_FLAGS
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        printf '[%s]' \"\$CMAKE_CUDA_FLAGS\"
    "
    [ "$output" = "[--threads=0]" ]
}

@test "_mock_curl_response writes the body verbatim" {
    # 回归：曾对 \ $ ` 做多层"预转义"，而变量展开结果不会再被这些字符处理——
    # 含它们的 body 落到 stub 文件里时被改写（反斜杠翻倍、$ 前多出反斜杠）
    local stub="${TEST_TMPDIR}/curl"
    local body='{"tag_name":"b1$HOME","target_commitish":"a\nb\"c","html_url":"https://x/y?a=1&b=A"}'
    _make_stub_exec "$stub" "$(_mock_curl_response 200 "$body")"
    local out="${TEST_TMPDIR}/out.json"
    "$stub" -sL -o "$out" -w '%{http_code}' https://example.invalid > "${TEST_TMPDIR}/code.txt"
    [ "$(cat "${TEST_TMPDIR}/code.txt")" = "200" ]
    [ "$(cat "$out")" = "$body" ]
}

@test "update.sh session globals are written only inside their named entry points" {
    # C4 契约：缩进（函数体内）的会话全局赋值只允许出现在各自的具名入口：
    #   release_tag/release_date      → _session_set_target
    #   current_commit/current_tag/current_branch → _session_capture_current
    #   need_source_update/skip_update → _resolve_target
    # awk 状态机：进入允许函数置标志位，行首 } 退出；函数体外的违规赋值即失败
    local violations
    violations=$(awk '
        /^_session_set_target\(\)/    { in_target=1; next }
        /^_session_capture_current\(\)/ { in_current=1; next }
        /^_resolve_target\(\)/        { in_resolve=1; next }
        /^}/                          { in_target=0; in_current=0; in_resolve=0; next }
        /^[[:space:]]+(release_tag|release_date)=/ && !in_target   { print "release_* outside _session_set_target: line " NR }
        /^[[:space:]]+current_(commit|tag|branch)=/ && !in_current { print "current_* outside _session_capture_current: line " NR }
        /^[[:space:]]+(need_source_update|skip_update)=/ && !in_resolve { print "need_source_update/skip_update outside _resolve_target: line " NR }
    ' "${BATS_TEST_DIRNAME}/../update.sh")
    [ -z "$violations" ] || { echo "$violations"; return 1; }
}

@test "update.sh main calls _ensure_source_repo before _normalize_src_path" {
    # 自动克隆必须在路径解析之前：_normalize_src_path 对缺失目录 die，
    # 顺序颠倒会使首次安装场景永远无法到达 clone
    local body ensure_line normalize_line
    body=$(sed -n '/^main()/,/^}/p' "${BATS_TEST_DIRNAME}/../update.sh")
    ensure_line=$(grep -n '^[[:space:]]*_ensure_source_repo' <<< "$body" | head -1 | cut -d: -f1)
    normalize_line=$(grep -n '^[[:space:]]*_normalize_src_path' <<< "$body" | head -1 | cut -d: -f1)
    [ -n "$ensure_line" ]
    [ -n "$normalize_line" ]
    [ "$ensure_line" -lt "$normalize_line" ]
}

@test "build.sh main calls _pin_host_toolchain after llama_activate_conda" {
    # conda 激活把 env bin（含交叉 binutils 裸名 ld/as）推到 PATH 最前，
    # 钉住 COMPILER_PATH 必须紧随其后：调用点丢失会使 CMake try_compile
    # 被 conda ld 劫持而失败（链接系统 glibc 报 GLIBC_PRIVATE 符号未定义）
    local body activate_line pin_line
    body=$(sed -n '/^main()/,/^}/p' "${BATS_TEST_DIRNAME}/../build.sh")
    activate_line=$(grep -n '^[[:space:]]*llama_activate_conda' <<< "$body" | head -1 | cut -d: -f1)
    pin_line=$(grep -n '^[[:space:]]*_pin_host_toolchain' <<< "$body" | head -1 | cut -d: -f1)
    [ -n "$activate_line" ]
    [ -n "$pin_line" ]
    [ "$activate_line" -lt "$pin_line" ]
}

@test "build.sh passes CMAKE_CUDA_HOST_COMPILER matching resolved g++" {
    # conda cuda-nvcc 激活脚本设置 NVCC_PREPEND_FLAGS=-ccbin=<conda c++>；
    # nvcc 必须与 C/C++ 使用同一 host g++，避免 host 编译器不一致
    grep -qF -- '-DCMAKE_CUDA_HOST_COMPILER="$gxx_path"' \
        "${BATS_TEST_DIRNAME}/../build.sh"
}

@test "build.sh main normalizes NVCC_PREPEND_FLAGS with resolved g++" {
    # 归一化必须在解析出 host g++ 之后：把 conda 注入的 -ccbin 改写为同一
    # g++，避免与 CMAKE_CUDA_HOST_COMPILER 的 -ccbin 冲突刷屏告警
    local body gxx_line normalize_line
    body=$(sed -n '/^main()/,/^}/p' "${BATS_TEST_DIRNAME}/../build.sh")
    gxx_line=$(grep -n '^[[:space:]]*gxx_path=\$(_resolve_host_compiler g++)' <<< "$body" | head -1 | cut -d: -f1)
    normalize_line=$(grep -n '^[[:space:]]*_normalize_nvcc_prepend_flags "\$gxx_path"' <<< "$body" | head -1 | cut -d: -f1)
    [ -n "$gxx_line" ]
    [ -n "$normalize_line" ]
    [ "$gxx_line" -lt "$normalize_line" ]
}

@test "entry scripts tolerate double source without readonly errors" {
    # 回归：build.sh/update.sh 的 readonly SCRIPT_DIR 曾无 _LLAMA_*_SOURCED
    # 守卫——同一 shell 二次 source（如测试进程内重复 _load_build）时报
    # "只读变量"错误。守卫后二次 source 应静默 no-op。
    # 注意：两个入口不放在同一 shell 混合 source——SCRIPT_DIR/BUILD_SCRIPT
    # 是跨脚本同名 readonly，先后 source build.sh 与 update.sh 的组合冲突
    # 是另一维度的既有行为（测试提取模式从不混用两个入口），不在本测试范围
    run bash -c "
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        echo BUILD_DOUBLE_OK
    "
    [ "$status" -eq 0 ]
    [[ "$output" == *"BUILD_DOUBLE_OK"* ]]
    [[ "$output" != *"只读变量"* ]]
    [[ "$output" != *"readonly variable"* ]]
    run bash -c "
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../update.sh'
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../update.sh'
        echo UPDATE_DOUBLE_OK
    "
    [ "$status" -eq 0 ]
    [[ "$output" == *"UPDATE_DOUBLE_OK"* ]]
    [[ "$output" != *"只读变量"* ]]
    [[ "$output" != *"readonly variable"* ]]
    run bash -c "
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../pr_env.sh'
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../pr_env.sh'
        echo PR_ENV_DOUBLE_OK
    "
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR_ENV_DOUBLE_OK"* ]]
    [[ "$output" != *"只读变量"* ]]
    [[ "$output" != *"readonly variable"* ]]
}
