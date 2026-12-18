#!/usr/bin/env bats
load test_helper

@test "build.sh --help exits 0" {
    run bash "${BATS_TEST_DIRNAME}/../build.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" =~ "用法" ]]
}

@test "build.sh --version exits 0 and shows version" {
    run bash "${BATS_TEST_DIRNAME}/../build.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ "llama.cpp_helper" ]]
}

@test "build.sh -h is alias for --help" {
    run bash "${BATS_TEST_DIRNAME}/../build.sh" -h
    [ "$status" -eq 0 ]
    [[ "$output" =~ "用法" ]]
}

@test "build.sh rejects unknown flags with error" {
    run bash "${BATS_TEST_DIRNAME}/../build.sh" --bogus
    [ "$status" -ne 0 ]
    [[ "$output" =~ "未知" ]]
}

@test "build.sh --help mentions --incremental" {
    run bash "${BATS_TEST_DIRNAME}/../build.sh" --help
    [[ "$output" =~ "incremental" ]]
}

@test "build.sh --help mentions --version" {
    run bash "${BATS_TEST_DIRNAME}/../build.sh" --help
    [[ "$output" =~ "version" ]]
}

@test "_verify_linking returns 0 and warns when bin_dir is empty" {
    # 以测试提取模式 source build.sh：只加载函数定义，不执行顶层代码
    _load_build

    run _verify_linking "" "llama-cli" "libcudart" "CUDA" "not found"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "未指定二进制目录" ]]
}

@test "_detect_cuda_lib_dir returns failure when nvcc not found" {
    _load_build

    local _saved_path="$PATH"
    export PATH="/nonexistent"
    run _detect_cuda_lib_dir
    export PATH="$_saved_path"
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}


@test "_detect_cuda_lib_dir returns correct path when nvcc is in standard CUDA layout" {
    _load_build

    # 构造假的 CUDA 目录布局
    local fake_cuda="${TEST_TMPDIR}/fake_cuda"
    local nvcc_bin="${fake_cuda}/bin"
    mkdir -p "$nvcc_bin/../lib64"
    _make_stub_exec "${nvcc_bin}/nvcc"
    touch "${nvcc_bin}/../lib64/libcudart.so"
    mkdir -p "${nvcc_bin}/../targets/x86_64-linux/lib"
    touch "${nvcc_bin}/../targets/x86_64-linux/lib/libcudart.so"

    local _saved_path="$PATH"
    PATH="${nvcc_bin}:$PATH"
    run _detect_cuda_lib_dir
    PATH="$_saved_path"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
}

@test "_verify_binary_exists returns 1 and warns when binary is missing" {
    _load_build

    local empty_dir="${TEST_TMPDIR}/empty_bin"
    mkdir -p "$empty_dir"
    run _verify_binary_exists "llama-cli" "$empty_dir"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "二进制文件未生成" ]]
}

@test "_verify_linking returns 0 when binary does not exist at given path" {
    _load_build

    run _verify_linking "/nonexistent" "llama-cli" "libcudart" "CUDA" "not found"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "不存在" || "$output" =~ "跳过" ]]
}

# --- OpenBLAS 链接检查：确保匹配模式不命中 cublas ---
@test "_verify_openblas_linking does not match cublas (no false positive)" {

    local fake_bin="${TEST_TMPDIR}/fake_bin_cublas"
    mkdir -p "$fake_bin"
    local fake_binary="${fake_bin}/llama-cli"
    _make_stub_exec "$fake_binary"

    # 在 run 的子 shell 内打 ldd 桩，桩随子 shell 一起消失
    run bash -c "_LLAMA_SOURCE_ONLY=1 source \"${BATS_TEST_DIRNAME}/../build.sh\"; ldd() { echo 'libcublas.so.12 => /usr/lib/x86_64-linux-gnu/libcublas.so.12'; }; _verify_openblas_linking \"${fake_bin}\""
    [ "$status" -eq 0 ]
    [[ "$output" =~ "未找到 OpenBLAS" ]]
}

@test "_verify_openblas_linking matches libopenblas correctly" {
    local fake_bin="${TEST_TMPDIR}/fake_bin_openblas"
    mkdir -p "$fake_bin"
    local fake_binary="${fake_bin}/llama-cli"
    _make_stub_exec "$fake_binary"

    # 在 run 的子 shell 内打 ldd 桩，桩随子 shell 一起消失
    run bash -c "_LLAMA_SOURCE_ONLY=1 source \"${BATS_TEST_DIRNAME}/../build.sh\"; ldd() { echo 'libopenblas.so.0 => /usr/lib/x86_64-linux-gnu/libopenblas.so.0'; }; _verify_openblas_linking \"${fake_bin}\""
    [ "$status" -eq 0 ]
    [[ "$output" =~ "OpenBLAS 链接正常" ]]
}

@test "_pin_host_toolchain sets COMPILER_PATH to host toolchain bin when unset" {
    # 回归：conda 环境激活后 env bin 的交叉 binutils（sysroot_linux-64 依赖链）
    # 裸名 ld 会劫持系统 gcc 的链接（链接系统 glibc 报 GLIBC_PRIVATE 符号
    # 未定义，CMake try_compile 即失败）——gcc 子程序查找必须钉到系统目录
    _load_build
    unset COMPILER_PATH

    _pin_host_toolchain
    [[ "$COMPILER_PATH" == "$LLAMA_HOST_TOOLCHAIN_BIN" ]]
}

@test "_pin_host_toolchain preserves pre-existing COMPILER_PATH after prefix" {
    _load_build
    COMPILER_PATH="/opt/custom-tools"

    _pin_host_toolchain
    [[ "$COMPILER_PATH" == "${LLAMA_HOST_TOOLCHAIN_BIN}:/opt/custom-tools" ]]
}

@test "_resolve_host_compiler prefers LLAMA_HOST_TOOLCHAIN_BIN over PATH" {
    # 回归：新 conda env（cuda-compiler 依赖链）在 env bin 提供裸名 gcc/g++
    # 符号链接并置于 PATH 前，光靠 command -v 会选中 conda 交叉编译器，
    # 导致 CMake FindBLAS 搜库架构错位找不到系统 OpenBLAS，且 nvcc 与
    # C/C++ 编译使用不同 host 编译器。host 工具链目录存在时必须优先。
    local host_dir="${TEST_TMPDIR}/host_tc"
    local path_dir="${TEST_TMPDIR}/path_tc"
    mkdir -p "$host_dir" "$path_dir"
    _make_stub_exec "${host_dir}/gcc"
    _make_stub_exec "${host_dir}/g++"
    _make_stub_exec "${path_dir}/gcc"
    _make_stub_exec "${path_dir}/g++"

    run bash -c "
        export LLAMA_HOST_TOOLCHAIN_BIN='${host_dir}'
        export PATH='${path_dir}':\"\$PATH\"
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        _resolve_host_compiler gcc
    "
    [ "$status" -eq 0 ]
    [ "$output" = "${host_dir}/gcc" ]
}

@test "_resolve_host_compiler falls back to command -v when host toolchain lacks it" {
    local host_dir="${TEST_TMPDIR}/empty_host_tc"
    local path_dir="${TEST_TMPDIR}/fallback_path_tc"
    mkdir -p "$host_dir" "$path_dir"
    _make_stub_exec "${path_dir}/g++"

    run bash -c "
        export LLAMA_HOST_TOOLCHAIN_BIN='${host_dir}'
        export PATH='${path_dir}':/usr/bin:/bin
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        _resolve_host_compiler g++
    "
    [ "$status" -eq 0 ]
    [ "$output" = "${path_dir}/g++" ]
}

@test "_normalize_nvcc_prepend_flags rewrites conflicting conda -ccbin to host g++" {
    # conda 激活脚本注入 NVCC_PREPEND_FLAGS=-ccbin=<conda c++>，再叠加
    # CMAKE_CUDA_HOST_COMPILER 的 -ccbin 会让 nvcc 对每条 .cu 编译命令重复
    # 告警 "incompatible redefinition for option 'compiler-bindir'"
    run env NVCC_PREPEND_FLAGS="-ccbin=x86_64-conda-linux-gnu-c++ -DNDEBUG --threads 0" bash -c "
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        _normalize_nvcc_prepend_flags '/opt/host/g++'
        printf '%s\n' \"\$NVCC_PREPEND_FLAGS\"
    "
    [ "$status" -eq 0 ]
    [ "$output" = "-DNDEBUG --threads 0 -ccbin=/opt/host/g++" ]
}

@test "_normalize_nvcc_prepend_flags drops separated -ccbin and --compiler-bindir forms" {
    run env NVCC_PREPEND_FLAGS="-ccbin /conda/c++ --compiler-bindir=/conda/g++ --compiler-bindir /conda/g++ -Xptxas=-v" bash -c "
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        _normalize_nvcc_prepend_flags '/opt/host/g++'
        printf '%s\n' \"\$NVCC_PREPEND_FLAGS\"
    "
    [ "$status" -eq 0 ]
    [ "$output" = "-Xptxas=-v -ccbin=/opt/host/g++" ]
}

@test "_normalize_nvcc_prepend_flags leaves unset NVCC_PREPEND_FLAGS unset" {
    run env -u NVCC_PREPEND_FLAGS bash -c "
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        _normalize_nvcc_prepend_flags '/opt/host/g++'
        if [[ -n \"\${NVCC_PREPEND_FLAGS+x}\" ]]; then echo SET; else echo UNSET; fi
    "
    [ "$status" -eq 0 ]
    [ "$output" = "UNSET" ]
}

@test "_sanitize_compiler_flags_env strips conda arch/tune/O/stack-protector but keeps includes" {
    # 回归：conda 激活脚本向 CFLAGS/CXXFLAGS 注入 conda-forge 通用标志，
    # -mtune=haswell 会压过 GGML_NATIVE 的 -march=native 调优，
    # -O2/-fstack-protector-strong 也会干扰 Release 优化与 CPU 热路径
    run env \
        CFLAGS="-march=nocona -mtune=haswell -ftree-vectorize -fPIC -O2 -fstack-protector-strong -isystem /opt/conda/include -I/opt/cuda/include" \
        CXXFLAGS="-fvisibility-inlines-hidden -march=nocona -mtune=haswell -O2 -fstack-protector-strong -fno-plt" \
        bash -c "
            _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
            llama_detail() { :; }
            _sanitize_compiler_flags_env
            printf 'C=%s\nX=%s\n' \"\$CFLAGS\" \"\$CXXFLAGS\"
        "
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "C=-ftree-vectorize -fPIC -isystem /opt/conda/include -I/opt/cuda/include" ]
    [ "${lines[1]}" = "X=-fvisibility-inlines-hidden -fno-plt" ]
}

@test "_sanitize_compiler_flags_env leaves unset CFLAGS/CXXFLAGS unset" {
    run env -u CFLAGS -u CXXFLAGS bash -c "
        _LLAMA_SOURCE_ONLY=1 source '${BATS_TEST_DIRNAME}/../build.sh'
        _sanitize_compiler_flags_env
        if [[ -n \"\${CFLAGS+x}\" || -n \"\${CXXFLAGS+x}\" ]]; then echo SET; else echo UNSET; fi
    "
    [ "$status" -eq 0 ]
    [ "$output" = "UNSET" ]
}

# --- UI 资产目录探测 --------------------------------------------
@test "_ui_asset_rel_dir detects v1.2.0 ui/apps/chat layout" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"

    run _ui_asset_rel_dir
    [ "$status" -eq 0 ]
    [ "$output" = "ui/apps/chat" ]
}

@test "_ui_asset_rel_dir detects legacy tools/ui layout" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/tools/ui"
    touch "${LLAMA_CPP_SRC}/tools/ui/CMakeLists.txt"

    run _ui_asset_rel_dir
    [ "$status" -eq 0 ]
    [ "$output" = "tools/ui" ]
}

@test "_ui_asset_rel_dir fails when no UI build system present" {
    _load_build

    run _ui_asset_rel_dir
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

# --- UI 资产缓存 ------------------------------------------------
# 契约：provisioning 成功（.ui-stamp 存在）后把 ${BUILD_DIR}/<ui_rel_dir>
# 三项产物快照进 LLAMA_UI_ASSET_CACHE_DIR/<HEAD>/；全量清理后预放置回去，
# 使 provisioning 走 stamp 匹配的离线快路径。v1.2.0 起 <ui_rel_dir> 为
# ui/apps/chat，旧版本为 tools/ui——由源码树实际布局探测。

@test "_ui_asset_cache_save snapshots stamped ui/apps/chat keyed by HEAD" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"
    local head
    head=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD)
    mkdir -p "${BUILD_DIR}/ui/apps/chat/dist"
    echo "fake-archive" > "${BUILD_DIR}/ui/apps/chat/dist.tar.gz"
    printf 'ggml-org/llama-ui|b0000' > "${BUILD_DIR}/ui/apps/chat/.ui-stamp"
    echo '<html>' > "${BUILD_DIR}/ui/apps/chat/dist/index.html"

    _ui_asset_cache_save
    [[ -f "${LLAMA_UI_ASSET_CACHE_DIR}/${head}/dist.tar.gz" ]]
    [[ -f "${LLAMA_UI_ASSET_CACHE_DIR}/${head}/.ui-stamp" ]]
    [[ -f "${LLAMA_UI_ASSET_CACHE_DIR}/${head}/dist/index.html" ]]
}

@test "_ui_asset_cache_save skips when provisioning stamp missing" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"
    local head
    head=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD)
    mkdir -p "${BUILD_DIR}/ui/apps/chat"
    echo "partial" > "${BUILD_DIR}/ui/apps/chat/dist.tar.gz"

    _ui_asset_cache_save
    [[ ! -e "${LLAMA_UI_ASSET_CACHE_DIR}/${head}" ]]
}

@test "_ui_asset_cache_save skips when dist/index.html missing (incomplete snapshot poison guard)" {
    # 回归：stamp 存在但 dist 缺 index.html 时不得入缓存——上游 stamp 快路径
    # 只要求 stamp + dist/index.html，半份 dist 入缓存会让下次构建以"完整"
    # 假象跳过下载并静默嵌入缺资产的 UI。判据与上游 ui-assets.cmake 一致。
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"
    local head
    head=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD)
    mkdir -p "${BUILD_DIR}/ui/apps/chat/dist"
    echo "fake-archive" > "${BUILD_DIR}/ui/apps/chat/dist.tar.gz"
    printf 'ggml-org/llama-ui|b0000' > "${BUILD_DIR}/ui/apps/chat/.ui-stamp"
    # dist 存在但没有 index.html

    _ui_asset_cache_save
    [[ ! -e "${LLAMA_UI_ASSET_CACHE_DIR}/${head}" ]]
}

@test "_ui_asset_cache_save leaves no temp dir behind when cp fails (atomic replace)" {
    # 契约：快照先写 <cache>.tmp.$$，成功后整目录换名——不存在"半份快照"
    # 直接落进正式缓存目录的窗口；cp 失败时临时目录必须被清理。
    # 回归：本用例此前从未制造 cp 失败（走的是成功路径），copy_failed 分支无任何用例触达
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"
    local head
    head=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD)
    mkdir -p "${BUILD_DIR}/ui/apps/chat/dist"
    echo "fake-archive" > "${BUILD_DIR}/ui/apps/chat/dist.tar.gz"
    printf 'ggml-org/llama-ui|b0000' > "${BUILD_DIR}/ui/apps/chat/.ui-stamp"
    echo '<html>' > "${BUILD_DIR}/ui/apps/chat/dist/index.html"

    # PATH 前置必然失败的 cp 桩（函数内的 cp 经 PATH 解析）
    local mock_dir="${TEST_TMPDIR}/mockbin"
    mkdir -p "$mock_dir"
    _make_stub_exec "${mock_dir}/cp" "exit 1"
    PATH="${mock_dir}:$PATH" run _ui_asset_cache_save
    [ "$status" -eq 0 ]
    [[ "$output" =~ "UI 资产快照复制失败" ]]
    [[ ! -e "${LLAMA_UI_ASSET_CACHE_DIR}/${head}" ]]
    local leftovers
    leftovers=$(find "${LLAMA_UI_ASSET_CACHE_DIR}" -maxdepth 1 -name '*.tmp.*' | wc -l)
    [ "$leftovers" -eq 0 ]
}

@test "_ui_asset_cache_prune keeps only the newest snapshots and ignores non-snapshots" {
    # 回归：快照按源码 HEAD 一份一份累积（每份约 12MB）且从无人清理
    _load_build
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"
    mkdir -p "${LLAMA_UI_ASSET_CACHE_DIR}"
    local i d
    for i in 1 2 3 4 5 6 7; do
        d="${LLAMA_UI_ASSET_CACHE_DIR}/$(printf '%040d' "$i")"
        mkdir -p "$d"
        touch -d "2026-01-0${i} 00:00:00" "$d"
    done
    mkdir -p "${LLAMA_UI_ASSET_CACHE_DIR}/deadbeef.tmp.123" "${LLAMA_UI_ASSET_CACHE_DIR}/not-a-snapshot"
    run _ui_asset_cache_prune
    [ "$status" -eq 0 ]
    for i in 1 2; do
        [[ ! -e "${LLAMA_UI_ASSET_CACHE_DIR}/$(printf '%040d' "$i")" ]]
    done
    for i in 3 4 5 6 7; do
        [[ -d "${LLAMA_UI_ASSET_CACHE_DIR}/$(printf '%040d' "$i")" ]]
    done
    [[ -d "${LLAMA_UI_ASSET_CACHE_DIR}/deadbeef.tmp.123" ]]
    [[ -d "${LLAMA_UI_ASSET_CACHE_DIR}/not-a-snapshot" ]]
}

@test "_ui_asset_cache_restore pre-places cached snapshot into build tree" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"
    local head
    head=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD)
    local cached="${LLAMA_UI_ASSET_CACHE_DIR}/${head}"
    mkdir -p "${cached}/dist"
    echo "fake-archive" > "${cached}/dist.tar.gz"
    printf 'ggml-org/llama-ui|b0000' > "${cached}/.ui-stamp"
    echo '<html>' > "${cached}/dist/index.html"

    run _ui_asset_cache_restore
    [ "$status" -eq 0 ]
    [[ "$output" =~ "缓存命中" ]]
    [[ -f "${BUILD_DIR}/ui/apps/chat/dist.tar.gz" ]]
    [[ -f "${BUILD_DIR}/ui/apps/chat/.ui-stamp" ]]
    [[ -f "${BUILD_DIR}/ui/apps/chat/dist/index.html" ]]
}

@test "_ui_asset_cache_restore is a no-op on cache miss" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"

    run _ui_asset_cache_restore
    [ "$status" -eq 0 ]
    [[ "$output" != *"缓存命中"* ]]
    # 未命中不得产生副作用（不创建 build/ui/apps/chat）
    [[ ! -e "${BUILD_DIR}/ui/apps/chat" ]]
}

@test "UI asset cache round-trip survives build dir wipe" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"
    export LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache"
    mkdir -p "${BUILD_DIR}/ui/apps/chat/dist"
    echo "fake-archive" > "${BUILD_DIR}/ui/apps/chat/dist.tar.gz"
    printf 'ggml-org/llama-ui|b0000' > "${BUILD_DIR}/ui/apps/chat/.ui-stamp"
    echo '<html>' > "${BUILD_DIR}/ui/apps/chat/dist/index.html"

    _ui_asset_cache_save
    rm -rf "${BUILD_DIR}"
    _ui_asset_cache_restore

    [[ -f "${BUILD_DIR}/ui/apps/chat/dist.tar.gz" ]]
    [[ -f "${BUILD_DIR}/ui/apps/chat/.ui-stamp" ]]
    [[ -f "${BUILD_DIR}/ui/apps/chat/dist/index.html" ]]
}

@test "_warn_ui_not_embedded warns when UI build system exists but stamp missing" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/tools/ui" "${BUILD_DIR}/tools/ui"
    touch "${LLAMA_CPP_SRC}/tools/ui/CMakeLists.txt"

    run _warn_ui_not_embedded
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Web UI 未嵌入" ]]
}

@test "_warn_ui_not_embedded silent when stamp present or UI system absent" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/tools/ui" "${BUILD_DIR}/tools/ui"
    touch "${LLAMA_CPP_SRC}/tools/ui/CMakeLists.txt" "${BUILD_DIR}/tools/ui/.ui-stamp"

    run _warn_ui_not_embedded
    [ "$status" -eq 0 ]
    [[ -z "$output" ]]

    rm -rf "${LLAMA_CPP_SRC}/tools/ui"
    run _warn_ui_not_embedded
    [ "$status" -eq 0 ]
    [[ -z "$output" ]]
}

@test "_warn_ui_not_embedded silent for upstream Priority 1 prebuilt source dist" {
    # 回归：源码树带预构建 tools/ui/dist（上游 Priority 1，不写 .ui-stamp）
    # 时 UI 已嵌入——不得误报"Web UI 未嵌入"
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/tools/ui/dist" "${BUILD_DIR}/tools/ui"
    touch "${LLAMA_CPP_SRC}/tools/ui/CMakeLists.txt" \
        "${LLAMA_CPP_SRC}/tools/ui/dist/index.html"

    run _warn_ui_not_embedded
    [ "$status" -eq 0 ]
    [[ -z "$output" ]]
}

@test "_warn_ui_not_embedded warns on v1.2.0 ui/apps/chat layout when stamp missing" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat" "${BUILD_DIR}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt"

    run _warn_ui_not_embedded
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Web UI 未嵌入" ]]
}

@test "_warn_ui_not_embedded silent on v1.2.0 layout for stamp or source dist" {
    _load_build
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat" "${BUILD_DIR}/ui/apps/chat"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt" "${BUILD_DIR}/ui/apps/chat/.ui-stamp"

    run _warn_ui_not_embedded
    [ "$status" -eq 0 ]
    [[ -z "$output" ]]

    rm -f "${BUILD_DIR}/ui/apps/chat/.ui-stamp"
    mkdir -p "${LLAMA_CPP_SRC}/ui/apps/chat/dist"
    touch "${LLAMA_CPP_SRC}/ui/apps/chat/dist/index.html"
    run _warn_ui_not_embedded
    [ "$status" -eq 0 ]
    [[ -z "$output" ]]
}

@test "config.sh derives default UI cache dir inside the helper repo" {
    unset LLAMA_UI_ASSET_CACHE_DIR
    _load_build
    local helper_root
    helper_root="$(cd "${BATS_TEST_DIRNAME}/.." >/dev/null && pwd)"
    [[ "$LLAMA_UI_ASSET_CACHE_DIR" == "${helper_root}/.cache/ui-assets" ]]
}

@test "config.sh UI cache default anchors to helper repo, ignoring LLAMA_CPP_SRC" {
    # 迁移回归：默认目录锚定本项目根，不随 LLAMA_CPP_SRC（指向别处、含
    # 尾随斜杠）变化——PR 环境注入隔离源码路径仍共用同一份缓存
    run bash -c "
        LLAMA_CPP_SRC='/opt/tools/llama.cpp/'
        source '${BATS_TEST_DIRNAME}/../config.sh' 2>/dev/null
        printf '%s' \"\$LLAMA_UI_ASSET_CACHE_DIR\"
    "
    [ "$status" -eq 0 ]
    local expected
    expected="$(cd "${BATS_TEST_DIRNAME}/.." >/dev/null && pwd)/.cache/ui-assets"
    [ "$output" = "$expected" ]
}

# --- 退出清理：锁与清理顺序 ---
@test "build.sh exits with LLAMA_EXIT_LOCK_BUSY when the lock is held" {
    # 回归：取锁失败曾与真实构建失败同用退出码 1，update.sh 无法区分而误回滚
    _load_build
    llama_acquire_lock   # 测试 shell 持有夹具 export 的 LOCK_FILE（teardown 关闭 LOCK_FD）
    run bash "${BATS_TEST_DIRNAME}/../build.sh"
    [ "$status" -eq 3 ]
    [[ "$output" == *"无法获取文件锁"* ]]
}

@test "llama_die keeps the lock while the unfinished build dir is removed" {
    # 回归：通用 llama_die → llama_safe_exit 先放锁再 exit，EXIT trap 的 rm -rf 在
    # 无锁状态下删除构建目录——另一 build.sh/update.sh 此时能在同一 BUILD_DIR 里开工
    local build_dir="${TEST_TMPDIR}/build"
    mkdir -p "$build_dir"
    run env LLAMA_CPP_SRC="${TEST_TMPDIR}/llama.cpp" BUILD_DIR="$build_dir" \
        BUILD_BIN_DIR="$build_dir/bin" BUILD_STAMP="$build_dir/.build-stamp" \
        LOCK_FILE="${TEST_TMPDIR}/probe.lock" bash -c '
            _LLAMA_SOURCE_ONLY=1 source "$1"
            llama_acquire_lock || exit 9
            incremental=0; _BUILD_TOUCHED=1
            rm() { echo "RM-CALLED lock-held=$(flock -n "$LOCK_FILE" true 2>/dev/null && echo no || echo yes)"; }
            llama_die "simulated failure" 1
        ' _ "${BATS_TEST_DIRNAME}/../build.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"simulated failure"* ]]
    [[ "$output" == *"RM-CALLED lock-held=yes"* ]]
}

@test "build.sh main invalidates the old stamp before an incremental build mutates build/" {
    # 回归：增量构建失败后旧 .build-stamp 仍在，llama_check_build_health 把半重建的
    # 树判为健康，update.sh 据此打印"无需任何操作"并跳过重建
    local body
    body=$(sed -n '/^main()/,/^}/p' "${BATS_TEST_DIRNAME}/../build.sh")
    local inc_line stamp_line cfg_line
    inc_line=$(grep -n '步骤 1/4：增量构建' <<< "$body" | head -n 1 | cut -d: -f1)
    stamp_line=$(grep -n 'rm -f -- "\$BUILD_STAMP"' <<< "$body" | head -n 1 | cut -d: -f1)
    cfg_line=$(grep -n '步骤 2/4：CMake 配置' <<< "$body" | head -n 1 | cut -d: -f1)
    [ -n "$inc_line" ] && [ -n "$stamp_line" ] && [ -n "$cfg_line" ]
    [ "$inc_line" -lt "$stamp_line" ]
    [ "$stamp_line" -lt "$cfg_line" ]
}

@test "build.sh main commits the build before the UI cache snapshot" {
    # 回归：_BUILD_COMMITTED=1 曾在 _ui_asset_cache_save 之后才置位——快照复制期间
    # （HDD 上以秒计）的 Ctrl-C 会把刚构建完成并已验证的 build 目录整个删掉
    local body
    body=$(sed -n '/^main()/,/^}/p' "${BATS_TEST_DIRNAME}/../build.sh")
    local stamp_line commit_line save_line
    stamp_line=$(grep -n 'head_sha=\$(git -C "\$LLAMA_CPP_SRC" rev-parse HEAD' <<< "$body" | head -n 1 | cut -d: -f1)
    commit_line=$(grep -n '^[[:space:]]*_BUILD_COMMITTED=1$' <<< "$body" | head -n 1 | cut -d: -f1)
    save_line=$(grep -n '^[[:space:]]*_ui_asset_cache_save$' <<< "$body" | head -n 1 | cut -d: -f1)
    [ -n "$stamp_line" ] && [ -n "$commit_line" ] && [ -n "$save_line" ]
    [ "$stamp_line" -lt "$commit_line" ]
    [ "$commit_line" -lt "$save_line" ]
}

# --- 端到端（桩工具链）：正常路径与"仅发给脚本 PID 的信号" ---
# Usage: _make_stub_toolchain <dir>
# 桩 cmake：配置阶段直接成功；--build 按 CMAKE_STUB_MODE 行为——ok=生成假二进制；
# hang=派生长驻子进程并等待（模拟 ninja 编译）；fail=失败
_make_stub_toolchain() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "${dir}/cmake" <<'STUB'
#!/bin/bash
echo "STUB-CMAKE $1" >> "${CMAKE_STUB_LOG:?}"
if [[ "$1" == "--build" ]]; then
    case "${CMAKE_STUB_MODE:-ok}" in
        ok)
            mkdir -p "$2/bin"
            printf '#!/bin/bash\necho "stub binary ok"\n' > "$2/bin/llama-cli"
            cp "$2/bin/llama-cli" "$2/bin/llama-server"
            chmod +x "$2/bin/llama-cli" "$2/bin/llama-server"
            ;;
        hang)
            # 先造出"未完成的构建目录"内容：清理路径有东西可删，断言才有意义
            mkdir -p "$2/bin"
            touch "$2/bin/partial.o"
            sleep 600 &
            worker=$!
            echo "STUB-WORKER ${worker}" >> "$CMAKE_STUB_LOG"
            wait "$worker"
            ;;
        fail)
            exit 1
            ;;
    esac
fi
exit 0
STUB
    chmod +x "${dir}/cmake"
}

# Usage: _launch_stubbed_build <stub_bin> <mode>
# 以桩工具链后台启动真实 build.sh，全部路径指向夹具临时目录；pid 存入 _stub_pid
_launch_stubbed_build() {
    local stub_bin="$1"
    local mode="$2"
    touch "${LLAMA_CPP_SRC}/CMakeLists.txt"
    env PATH="${stub_bin}:/usr/bin:/bin" HOME="${TEST_TMPDIR}" TMPDIR="${TEST_TMPDIR}" \
        LANG=C.UTF-8 CONDA_AUTO_ACTIVATE=0 \
        CMAKE_STUB_LOG="${TEST_TMPDIR}/cmake.log" CMAKE_STUB_MODE="$mode" \
        LLAMA_CPP_SRC="${LLAMA_CPP_SRC}" BUILD_DIR="${TEST_TMPDIR}/build" \
        BUILD_BIN_DIR="${TEST_TMPDIR}/build/bin" BUILD_STAMP="${TEST_TMPDIR}/build/.build-stamp" \
        LOCK_FILE="${TEST_TMPDIR}/stub.lock" LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache" \
        bash "${BATS_TEST_DIRNAME}/../build.sh" > "${TEST_TMPDIR}/build.out" 2>&1 &
    _stub_pid=$!
}

@test "build.sh (stub toolchain) completes and stamps the build on the normal path" {
    local stub_dir="${TEST_TMPDIR}/stubbin"
    _make_stub_toolchain "$stub_dir"
    _launch_stubbed_build "$stub_dir" ok
    local rc=0
    wait "$_stub_pid" || rc=$?
    [ "$rc" -eq 0 ]
    grep -q "构建完成" "${TEST_TMPDIR}/build.out"
    [ "$(cat "${TEST_TMPDIR}/build/.build-stamp")" = "$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD)" ]
    [ -x "${TEST_TMPDIR}/build/bin/llama-cli" ]
}

# Usage: _assert_signal_cleanup <signal> <expected_rc>
_assert_signal_cleanup() {
    local sig="$1"
    local want_rc="$2"
    local stub_dir="${TEST_TMPDIR}/stubbin"
    _make_stub_toolchain "$stub_dir"
    _launch_stubbed_build "$stub_dir" hang
    local worker="" i
    for i in $(seq 1 100); do
        worker=$(sed -n 's/^STUB-WORKER //p' "${TEST_TMPDIR}/cmake.log" 2>/dev/null | head -n 1)
        [[ -n "$worker" ]] && break
        sleep 0.1
    done
    if [[ -z "$worker" ]]; then
        kill -KILL "$_stub_pid" 2>/dev/null
        cat "${TEST_TMPDIR}/build.out"
        false
    fi
    kill -s "$sig" "$_stub_pid"    # 仅发给 build.sh 的 bash 进程（子进程树收不到终端信号）
    local rc=0
    wait "$_stub_pid" || rc=$?
    if kill -0 "$worker" 2>/dev/null; then
        kill -KILL "$worker" 2>/dev/null
        false
    fi
    if [ "$rc" -ne "$want_rc" ] || [[ -d "${TEST_TMPDIR}/build" ]] \
        || ! grep -q "清理未完成的构建目录" "${TEST_TMPDIR}/build.out"; then
        echo "rc=$rc (want $want_rc); build dir exists: $([[ -d "${TEST_TMPDIR}/build" ]] && echo yes || echo no)"
        cat "${TEST_TMPDIR}/build.out"
        return 1
    fi
}

@test "build.sh (stub toolchain): SIGTERM sent only to the script stops the build tree and cleans up" {
    # 回归：编译曾是前台子命令——只发给本进程 PID 的 SIGTERM 要等 30-60 分钟的编译
    # 自然结束才触发 trap，且清理的是已完成的构建
    _assert_signal_cleanup TERM 143
}

@test "build.sh (stub toolchain): SIGHUP from a closing terminal stops the build tree and cleans up" {
    # 回归：SIGHUP 此前不在 trap 列表里，终端关闭/SSH 断线时脚本直接死亡，
    # 未完成的全量构建目录既不清理也不释放
    _assert_signal_cleanup HUP 129
}

@test "build.sh (stub toolchain): failed incremental build no longer looks healthy" {
    # 回归：增量构建失败后旧 .build-stamp 仍在，llama_check_build_health 判为健康
    local stub_dir="${TEST_TMPDIR}/stubbin"
    _make_stub_toolchain "$stub_dir"
    local build_dir="${TEST_TMPDIR}/build"
    local head
    head=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD)
    mkdir -p "${build_dir}/bin"
    _make_stub_exec "${build_dir}/bin/llama-cli" 'echo old'
    cp "${build_dir}/bin/llama-cli" "${build_dir}/bin/llama-server"
    printf '%s\n' "$head" > "${build_dir}/.build-stamp"
    touch "${LLAMA_CPP_SRC}/CMakeLists.txt"
    local rc=0

    env PATH="${stub_dir}:/usr/bin:/bin" HOME="${TEST_TMPDIR}" TMPDIR="${TEST_TMPDIR}" \
        LANG=C.UTF-8 CONDA_AUTO_ACTIVATE=0 \
        CMAKE_STUB_LOG="${TEST_TMPDIR}/cmake.log" CMAKE_STUB_MODE=fail \
        LLAMA_CPP_SRC="${LLAMA_CPP_SRC}" BUILD_DIR="$build_dir" \
        BUILD_BIN_DIR="${build_dir}/bin" BUILD_STAMP="${build_dir}/.build-stamp" \
        LOCK_FILE="${TEST_TMPDIR}/stub.lock" LLAMA_UI_ASSET_CACHE_DIR="${TEST_TMPDIR}/ui-cache" \
        bash "${BATS_TEST_DIRNAME}/../build.sh" -i > "${TEST_TMPDIR}/build.out" 2>&1 || rc=$?
    [ "$rc" -ne 0 ]
    [ ! -e "${build_dir}/.build-stamp" ]
    [[ -d "$build_dir" ]]    # 增量失败不删除构建目录
}
