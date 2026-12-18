#!/bin/bash
# ============================================================
# build.sh — llama.cpp 构建脚本
# 目标：同时启用 OpenBLAS（CPU）+ CUDA（双 RTX 2080 Ti NVLink）
# 硬件：Intel Xeon E5-2667 v4（2 路 × 8 物理核，16 物理核 / 32 线程，AVX2+FMA，无 AVX-512）
#       256GB RAM
#       2× RTX 2080 Ti 22GB（NVLink NV2 双链路，sm_75）
# 软件：CUDA / OpenBLAS / GCC / Ninja（版本要求：见 README）
# Usage: cd /path/to/llama.cpp_helper && bash build.sh
# ============================================================

# 仅在正常执行时启用严格模式（为测试提取而 source 时不启用）
if [[ "${_LLAMA_SOURCE_ONLY:-}" != "1" ]]; then
    set -euo pipefail
fi

# 防止重复 source：与 common.sh/config.sh/run_env.sh 的 _LLAMA_*_SOURCED
# 守卫同款——同一 shell 二次 source 时 readonly SCRIPT_DIR 重复赋值会报
# "只读变量"错误（直接执行的进程每次全新，无此问题）
_LLAMA_BUILD_SOURCED=${_LLAMA_BUILD_SOURCED:-0}
if [[ "$_LLAMA_BUILD_SOURCED" -eq 1 ]]; then
    return 0 2>/dev/null || true
fi
_LLAMA_BUILD_SOURCED=1

# 注意：此处内联初始化 SCRIPT_DIR，因为 source common.sh 需要它。
# readlink -f 先解析符号链接：经符号链接调用（如 ~/.local/bin 里的包装链接、dotfiles
# 管理器做的链接）时，BASH_SOURCE[0] 是链接所在目录而非本项目目录，会找不到同目录的
# common.sh/config.sh（已实证）；非 GNU readlink（不支持 -f）时回退原始路径
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" >/dev/null && pwd)"
readonly SCRIPT_DIR
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/config.sh"

# --- 退出清理 ------------------------------------------------
# BUILD_DIR 由 config.sh 统一定义（写方 build.sh 与读方 common.sh/update.sh 的
# 共享协议）；文件锁在 main() 参数解析之后才获取，--help/--version 不受锁占用影响。
# 脚本级可变状态（供 trap handler 访问；main() 的局部变量对它不可见）：
#   incremental        是否增量构建（-i）：增量失败不删除构建目录
#   _BUILD_TOUCHED     本次运行已进入全量重建流程（旧 build 目录已删除）
#   _BUILD_COMMITTED   构建已验证通过且 stamp 已写入——事务已提交
# Usage: _cleanup_on_exit [exit_code]
_cleanup_on_exit() {
    # 信号路径由 trap 显式传入退出码（129/130/143）：信号在 builtin 间隙到达时
    # $? 可能为 0，会导致不清理并以 0 退出（update.sh 据此误判构建成功）
    local exit_code="${1:-$?}"
    [[ "${_CLEANUP_DONE:-0}" -eq 1 ]] && return 0
    _CLEANUP_DONE=1
    # 清理期间屏蔽终止信号：trap 保持武装时再次到达的信号会在当前前台命令结束后
    # 就地重入本函数（bash 5.2 实测），或打断正在进行的 rm -rf——_CLEANUP_DONE 挡住
    # 重入，屏蔽保证"停止子进程 + 删除未完成构建目录"这条安全路径完整执行
    # （向子进程转发信号经 _llama_stop_child 显式 kill，不受屏蔽影响）
    trap '' SIGINT SIGTERM SIGHUP
    if [[ -n "${_long_child_pid:-}" ]]; then
        _llama_stop_child "$_long_child_pid" "$exit_code"
        _long_child_pid=""
    fi
    # 仅当本次运行确实进入重建流程（_BUILD_TOUCHED）后才清理构建目录；
    # 否则参数错误/前置检查失败等早期退出会误删上一次成功的构建产物。
    # _BUILD_COMMITTED：构建成功后显式置位——即便 EXIT trap 因信号路径上
    # $? 偶非零而被触发，删除条件亦据此短路，保护已提交事务（不依赖 $?==0
    # 这一非结构保证，见 main() 步骤 4 写入 stamp 处的说明）。
    if [[ "${_BUILD_TOUCHED:-0}" -eq 1 && "${_BUILD_COMMITTED:-0}" -ne 1 && "${incremental:-0}" -eq 0 && "$exit_code" -ne 0 && -d "${BUILD_DIR:-}" ]]; then
        llama_warn "清理未完成的构建目录..."
        rm -rf "$BUILD_DIR"
    fi
    llama_safe_exit "$exit_code"
}
if [[ "${_LLAMA_SOURCE_ONLY:-}" != "1" ]]; then
    trap '_cleanup_on_exit 130' SIGINT   # 130 = 128 + SIGINT(2)
    trap '_cleanup_on_exit 143' SIGTERM  # 143 = 128 + SIGTERM(15)
    trap '_cleanup_on_exit 129' SIGHUP   # 129 = 128 + SIGHUP(1)：终端关闭/SSH 断线
    trap '_cleanup_on_exit' EXIT
fi

# trap 设计说明：
# - 信号 trap 显式传入退出码 → _cleanup_on_exit（用户中断时强制非零退出 + 清理）
# - trap EXIT 无参 → _cleanup_on_exit 使用 $?（llama_die→exit 路径也执行清理）
# - SIGHUP 与 SIGINT/SIGTERM 同列：关闭终端窗口/SSH 断线时内核向会话投递 SIGHUP，
#   按默认处置脚本直接死亡，未完成的全量构建目录既不清理、持锁也随进程消失
# - _CLEANUP_DONE 守卫防止信号与 EXIT 同时触发时的重复执行。
#
# build.sh 专用 llama_die 覆盖（须定义在 _cleanup_on_exit 之后）：失败退出必须
# "先清理、后放锁"。common.sh 的通用实现经 llama_safe_exit 先 llama_release_lock
# 再 exit，EXIT trap 里的 rm -rf "$BUILD_DIR" 就在无锁状态下删除 GB 级目录——
# 慢盘上耗时可达数十秒，期间另一 build.sh/update.sh 能取到锁并在同一 BUILD_DIR
# 开始配置，旧进程仍在进行的 rm 会删掉它新建的文件。此处直接走 _cleanup_on_exit：
# 持锁删除，其末尾的 llama_safe_exit 再放锁退出；随后的 EXIT trap 被 _CLEANUP_DONE
# 守卫短路。
# Usage: llama_die [message] [exit_code]
llama_die() {
    local msg="${1:-}"
    local code="${2:-1}"
    if [[ -n "$msg" ]]; then
        llama_err "$msg"
    fi
    _cleanup_on_exit "$code"
}
# --- 帮助信息 ------------------------------------------------
# Usage: _show_help
_show_help() {
    llama_show_help \
        "$(basename "$0")" \
        "使用 CMake + Ninja 构建 llama.cpp，启用 OpenBLAS 和 CUDA 支持。" \
        "  -i, --incremental    增量构建（不清理旧 build 目录）
  -h, --help           显示此帮助信息
      --version        显示版本信息" \
        "  bash build.sh              # 完整重新构建
  bash build.sh -i           # 增量构建
  bash build.sh --help       # 显示帮助"
}

# Usage: _detect_cuda_lib_dir
_detect_cuda_lib_dir() {
    if ! command -v nvcc &>/dev/null; then
        return 1
    fi
    local nvcc_dir nvcc_real_path
    nvcc_real_path=$(readlink -f "$(command -v nvcc)" 2>/dev/null) || return 1
    nvcc_dir=$(dirname "$(dirname "$nvcc_real_path")")
    local cuda_lib_dir
    cuda_lib_dir="${nvcc_dir}/targets/$(uname -m)-linux/lib"
    if [[ ! -d "$cuda_lib_dir" ]]; then
        local cuda_rt max_search_depth=6
        # || true 保护降级路径：find 遇遍历错误（子目录权限拒绝）会返回非零，
        # set -euo pipefail 下会在此中止整个 build.sh，使函数设计的 return 1
        # 与调用点 if/else 降级分支（见 main() 中 `if cuda_lib_dir=$(_detect_cuda_lib_dir)`
        # 的 else 分支）永远无法到达。参考反模式 8。
        cuda_rt=$(find "$nvcc_dir" -maxdepth "$max_search_depth" -name libcudart.so -not -path '*/stubs/*' -print -quit 2>/dev/null || true)
        if [[ -n "$cuda_rt" ]]; then
            # 内层 readlink 必须防护：本函数在调用点的 if 条件中执行（set -e
            # 已失效），readlink 失败（TOCTOU/异常文件系统）时 dirname 空串
            # 得到 "."——能通过下方 -d 检查被当作 CUDA 库目录，静默把
            # CMAKE_BUILD_RPATH 污染为当前目录（已实证）
            local cuda_rt_real
            cuda_rt_real=$(readlink -f "$cuda_rt" 2>/dev/null || true)
            if [[ -n "$cuda_rt_real" ]]; then
                cuda_lib_dir=$(dirname "$cuda_rt_real")
            fi
        fi
    fi
    if [[ -n "$cuda_lib_dir" && -d "$cuda_lib_dir" ]]; then
        echo "$cuda_lib_dir"
        return 0
    fi
    return 1
}

# --- 验证辅助函数 --------------------------------------------

# Usage: _verify_binary_exists <binary_name> <bin_dir>
# 返回：0=存在, 1=缺失
_verify_binary_exists() {
    local binary="$1"
    local bin_dir="$2"
    local bin_path="${bin_dir}/${binary}"

    if [[ -x "$bin_path" ]]; then
        local size_bytes
        size_bytes=$(llama_file_size "$bin_path")
        local bin_size
        if [[ -n "$size_bytes" ]]; then
            bin_size=$(llama_human_size "$size_bytes")
        else
            bin_size="未知"
        fi
        llama_ok "二进制文件: ${binary} (${bin_size})"
        return 0
    else
        llama_err "二进制文件未生成: ${binary}"
        return 1
    fi
}
# Usage: _verify_linking <bin_dir> [binary] [grep_pattern] [label] [not_found_msg] [ldd_output]
_verify_linking() {
    local bin_dir="$1"
    if [[ -z "$bin_dir" ]]; then
        llama_warn "链接检查跳过：未指定二进制目录"
        return 0
    fi
    local binary="${2:-${REQUIRED_BINARIES[0]}}"
    local pattern="$3"
    local label="$4"
    local not_found_msg="$5"
    # 可选第 6 参：调用方缓存的 ldd 输出（避免对同一二进制重复 ldd）
    local ldd_output="${6:-}"

    llama_info "${label} 链接检查:"
    local bin_path="${bin_dir}/${binary}"

    if [[ ! -x "$bin_path" ]]; then
        llama_warn "${binary} 不存在，跳过 ${label} 链接检查"
        return 0
    fi
    if [[ -z "$ldd_output" ]]; then
        ldd_output=$(ldd "$bin_path" 2>/dev/null) || true
    fi
    # 单次 grep 捕获匹配行（原实现先 grep -q 判断、再用相同模式 grep 第二遍
    # 打印，同一正则扫描两遍且判断与输出可能漂移）
    local matches
    matches=$(grep -iE "$pattern" <<< "$ldd_output" || true)
    if [[ -n "$matches" ]]; then
        while IFS= read -r line; do
            llama_detail "$line"
        done <<< "$matches"
        llama_ok "${label} 链接正常"
    else
        llama_warn "${not_found_msg}"
    fi
}

# Usage: _verify_cuda_linking <bin_dir> [binary] [ldd_output]
_verify_cuda_linking() {
    _verify_linking "${1:-}" "${2:-${REQUIRED_BINARIES[0]}}" "libcudart|libcublas|libcuda" "CUDA" "未找到 CUDA 动态库链接（可能是静态链接）" "${3:-}"
}

# Usage: _verify_openblas_linking <bin_dir> [binary] [ldd_output]
_verify_openblas_linking() {
    _verify_linking "${1:-}" "${2:-${REQUIRED_BINARIES[0]}}" "libopenblas|libblas" "OpenBLAS" "未找到 OpenBLAS 动态库链接（可能是静态链接或未启用）" "${3:-}"
}

# Usage: _verify_openblas_runtime <bin_dir> [binary] [ldd_output]
_verify_openblas_runtime() {
    local bin_dir="$1"
    local binary="${2:-${REQUIRED_BINARIES[0]}}"
    local ldd_output="${3:-}"
    local bin_path="${bin_dir}/${binary}"

    llama_info "OpenBLAS 运行时验证："
    if [[ -z "$ldd_output" ]]; then
        ldd_output=$(ldd "$bin_path" 2>/dev/null || true)
    fi
    local openblas_lib
    # || true：grep 无匹配（如 GGML_BLAS=OFF 构建）管线在 pipefail 下返回
    # 非零，会在到达降级分支前中止脚本（反模式 8：函数设计了优雅降级，
    # 管线赋值必须防护，不能依赖调用点的 || true）
    openblas_lib=$(grep -oE '/[^ ]+libopenblas[^ ]*' <<< "$ldd_output" | head -1 || true)
    if [[ -n "$openblas_lib" ]]; then
        if _LLAMA_OPENBLAS_LIB="$openblas_lib" python3 -c 'import ctypes, os; ctypes.CDLL(os.environ["_LLAMA_OPENBLAS_LIB"])' 2>/dev/null; then
            llama_ok "OpenBLAS 可正常加载"
        else
            llama_warn "OpenBLAS 动态加载失败"
        fi
    else
        llama_warn "未检测到 OpenBLAS 动态库路径"
    fi
}

# Usage: _verify_build
_verify_build() {
    local errors=0
    # BUILD_BIN_DIR 由 config.sh 无条件定义（本脚本顶部恒 source，含
    # _LLAMA_SOURCE_ONLY 提取模式）——无回退，直接引用
    local bin_dir="$BUILD_BIN_DIR"
    local verify_binary="${REQUIRED_BINARIES[0]}"

    # 对同一二进制只执行一次 ldd，缓存供全部链接/运行时检查复用
    # （ldd 需解析全部动态依赖，对 llama-cli 每次约 10-50ms）
    local ldd_cache=""
    if [[ -x "${bin_dir}/${verify_binary}" ]]; then
        ldd_cache=$(ldd "${bin_dir}/${verify_binary}" 2>/dev/null || true)
    fi

    # 检查关键二进制文件
    local binary
    for binary in "${REQUIRED_BINARIES[@]}"; do
        _verify_binary_exists "$binary" "$bin_dir" || errors=$((errors + 1))
    done

    # 链接检查（非致命）
    _verify_cuda_linking "$bin_dir" "$verify_binary" "$ldd_cache"
    _verify_openblas_linking "$bin_dir" "$verify_binary" "$ldd_cache"

    # 验证二进制文件可执行性
    llama_info "验证二进制文件可执行性："
    if "${bin_dir}/${verify_binary}" --version &>/dev/null; then
        llama_ok "${verify_binary} 可正常启动"
    else
        # 二进制无法运行（如缺少运行时依赖/RPATH 错误）属真正的构建失败：
        # 计入 errors 以阻止写入 .build-stamp，否则 llama_check_build_health
        # 会将损坏的构建误判为健康，update.sh 据此跳过重建。
        llama_err "${verify_binary} 启动验证失败（二进制无法运行，可能缺少运行时依赖）"
        errors=$((errors + 1))
    fi

    # 运行时验证（非致命）：函数三分支均以 llama_ok/llama_warn 结束、
    # 恒返回 0——不加防御性 || true（一旦未来函数产生失败路径，它会静默
    # 吞掉返回码，读者也会误以为此处存在可失败分支）
    _verify_openblas_runtime "$bin_dir" "$verify_binary" "$ldd_cache"
    return "$errors"
}

# Usage: _resolve_host_compiler <gcc|g++>
# 优先从 host 工具链目录解析编译器。conda 环境激活后 env bin 可能带入
# 裸名 gcc/g++（cuda-compiler 依赖链），置于 PATH 前会劫持编译器选择：
# CMake FindBLAS 会按 conda 交叉编译器的库架构搜索而找不到系统 OpenBLAS，
# nvcc 的 host 编译器也会与 C/C++ 编译器不一致。host 目录无该工具时回退
# command -v，保持其他部署环境兼容。
_resolve_host_compiler() {
    local tool="$1"
    local host_path="${LLAMA_HOST_TOOLCHAIN_BIN}/${tool}"
    if [[ -x "$host_path" ]]; then
        printf '%s\n' "$host_path"
    else
        command -v "$tool"
    fi
}

# Usage: _normalize_nvcc_prepend_flags <gxx_path>
# conda 的 cuda-nvcc 激活脚本把 CXX 写入 NVCC_PREPEND_FLAGS
# （-ccbin=x86_64-conda-linux-gnu-c++）；build.sh 又通过
# CMAKE_CUDA_HOST_COMPILER 传入 host g++，两条 -ccbin 值不同时 nvcc 会在
# 每条编译命令上重复告警 "incompatible redefinition for option
# 'compiler-bindir'"，淹没真正的编译警告。把既有 -ccbin/--compiler-bindir
# 统一改写为解析出的 host g++（同值重复不触发告警），其余自定义 flags
# 保留；变量原本未设置时不做任何操作。
_normalize_nvcc_prepend_flags() {
    local gxx_path="$1"
    local flags="${NVCC_PREPEND_FLAGS:-}"
    if [[ -z "$flags" ]]; then
        return 0
    fi

    local -a tokens=()
    read -r -a tokens <<< "$flags"

    local normalized=""
    local skip_next=0 token
    for token in ${tokens[@]+"${tokens[@]}"}; do
        if ((skip_next)); then
            skip_next=0
            continue
        fi
        case "$token" in
            -ccbin|--compiler-bindir)
                skip_next=1
                ;;
            -ccbin=*|--compiler-bindir=*)
                ;;
            *)
                normalized="${normalized:+${normalized} }${token}"
                ;;
        esac
    done
    normalized="${normalized:+${normalized} }-ccbin=${gxx_path}"
    export NVCC_PREPEND_FLAGS="$normalized"
}

# Usage: _sanitize_compiler_flags_env
# conda 激活脚本（activate-gcc/gxx_linux-64.sh）向 CFLAGS/CXXFLAGS 注入
# conda-forge 通用二进制标志：-march=nocona -mtune=haswell -O2
# -fstack-protector-strong 等。这些标志与项目构建配置冲突：
# - GGML_NATIVE=ON 追加的 -march=native 虽覆盖 -march=nocona，但
#   -mtune=haswell 仍然生效（实测最终 -march=broadwell / -mtune=haswell）
# - 其余 C/C++ 目标只拿到老基线 -march=nocona
# - -O2 与 Release 的 -O3 依赖参数顺序覆盖，CMAKE_BUILD_TYPE 覆盖时也会残留
# - -fstack-protector-strong 给 CPU 热路径添加不必要的栈保护开销
# 剔除 CFLAGS/CXXFLAGS 中所有架构/调优/优化级别/栈保护标志（不区分来源：
# 构建优化由 config.sh 的 GGML_NATIVE / CMAKE_BUILD_TYPE 旋钮统一控制，
# 调用者自带的同类标志也一并移除），保留 include 路径与其他标志
# （conda CUDA 头文件路径也经 CFLAGS 注入）。
_sanitize_compiler_flags_env() {
    local var flags token normalized
    for var in CFLAGS CXXFLAGS; do
        flags="${!var:-}"
        [[ -n "$flags" ]] || continue
        local -a tokens=()
        read -r -a tokens <<< "$flags"
        normalized=""
        for token in ${tokens[@]+"${tokens[@]}"}; do
            case "$token" in
                -march=*|-mtune=*|-O0|-O1|-O2|-O3|-Os|-Oz|-Ofast|-Og|-fstack-protector|-fstack-protector-all|-fstack-protector-strong)
                    ;;
                *)
                    normalized="${normalized:+${normalized} }${token}"
                    ;;
            esac
        done
        if [[ "$normalized" != "$flags" ]]; then
            printf -v "$var" '%s' "$normalized"
            export "${var?}"
            llama_detail "已清理 conda 注入的 ${var} 标志: ${flags} -> ${normalized}"
        fi
    done
}

# Usage: _pin_host_toolchain
# 激活 conda 后调用（调用点紧随 llama_activate_conda）：gcc 从 PATH 查找
# ld/as 等子程序，conda 环境带入的交叉 binutils 裸名工具位于 env bin 最前，
# 会劫持链接（见 config.sh 的 LLAMA_HOST_TOOLCHAIN_BIN 注释）。COMPILER_PATH
# 是 gcc 子程序搜索的官方机制且优先于 PATH，钉到系统 binutils 目录恢复匹配；
# 已有值保留在前缀之后，不破坏调用者的自定义配置。
_pin_host_toolchain() {
    export COMPILER_PATH="${LLAMA_HOST_TOOLCHAIN_BIN}${COMPILER_PATH:+:${COMPILER_PATH}}"
    llama_detail "host 工具链查找路径 (COMPILER_PATH): ${COMPILER_PATH}"
}

# --- UI 资产缓存 ----------------------------------------------
# Usage: _ui_asset_rel_dir
# 探测当前上游源码树的 UI 资产目录（相对 LLAMA_CPP_SRC）：llama.cpp
# v1.2.0 起为 ui/apps/chat，旧版本为 tools/ui。无 UI 构建系统时返回 1。
# 新旧布局均需支持：update.sh 可回滚/切换任意 release tag，PR 环境也可能
# 检出旧版本。
_ui_asset_rel_dir() {
    if [[ -f "${LLAMA_CPP_SRC}/ui/apps/chat/CMakeLists.txt" ]]; then
        printf '%s\n' 'ui/apps/chat'
    elif [[ -f "${LLAMA_CPP_SRC}/tools/ui/CMakeLists.txt" ]]; then
        printf '%s\n' 'tools/ui'
    else
        return 1
    fi
}

# 背景：llama.cpp 构建期的 "Provisioning UI assets"（ui/apps/chat 或旧版
# tools/ui 的 custom target，每次构建重跑）从 HF 下载 dist.tar.gz 嵌入
# llama-server 的 Web UI；us.aws.cdn.hf.co（xet CDN）直连劣化是链路常态，
# 单流下载易超时/截断 → llama-server 静默缺失内嵌 UI。缓存按源码 HEAD
# 键控快照 provisioning 的三项产物，全量清理后预放置回去——provisioning
# 读到匹配的 .ui-stamp 即完全跳过网络（ui-assets.cmake 的 stamp_ok 快路径）。
# 路径由 _ui_asset_rel_dir 按源码布局探测；上游若变更路径，探测失败时
# save/restore 静默跳过（无操作），不影响构建本身。

# Usage: _ui_asset_cache_save
# 构建成功后调用（步骤 4）：stamp 存在（provisioning 成功过）才快照。
# 恒返回 0——缓存失败绝不阻断构建。
# 完整性双判据与上游 stamp 快路径一致（stamp + dist/index.html）：半份快照
# 被恢复后，provisioning 会以"完整"假象跳过下载并静默嵌入缺资产（cp 中途
# 失败曾被 || true 吞掉、坏快照照样入缓存）。先写临时目录、cp 成功后原子
# 换名：并发 save（生产/PR 各持独立锁可并发）只会整份互相覆盖，不会留半份。
_ui_asset_cache_save() {
    local ui_rel
    ui_rel=$(_ui_asset_rel_dir) || return 0
    local key
    key=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD 2>/dev/null || true)
    [[ -n "$key" ]] || return 0
    local ui_dir="${BUILD_DIR}/${ui_rel}"
    [[ -f "${ui_dir}/.ui-stamp" && -f "${ui_dir}/dist/index.html" ]] || return 0
    local cache_dir="${LLAMA_UI_ASSET_CACHE_DIR}/${key}"
    local tmp_dir="${cache_dir}.tmp.$$"
    if ! mkdir -p "$tmp_dir" 2>/dev/null; then
        llama_warn "UI 资产缓存目录不可创建，跳过缓存"
        return 0
    fi
    local item copy_failed=0
    for item in dist.tar.gz .ui-stamp dist; do
        [[ -e "${ui_dir}/${item}" ]] || continue
        cp -a "${ui_dir}/${item}" "$tmp_dir/" 2>/dev/null || copy_failed=1
    done
    if [[ "$copy_failed" -ne 0 ]]; then
        rm -rf -- "$tmp_dir" 2>/dev/null || true
        llama_warn "UI 资产快照复制失败，已丢弃本次缓存（不影响构建）"
        return 0
    fi
    rm -rf -- "$cache_dir" 2>/dev/null || true
    if ! mv -- "$tmp_dir" "$cache_dir" 2>/dev/null; then
        rm -rf -- "$tmp_dir" 2>/dev/null || true
        llama_warn "UI 资产快照换名失败，已丢弃本次缓存（不影响构建）"
        return 0
    fi
    llama_detail "UI 资产已快照到持久缓存 (${key:0:7})"
    _ui_asset_cache_prune
}

# Usage: _ui_asset_cache_prune
# 快照按源码 HEAD 一份一份累积（每份约 12MB），无人清理会随每次 update 无限增长
# （日均一次更新一年约 4GB）。保留最新的 5 份（当前 HEAD 加若干旧版本，回滚后的
# 全量重建仍能命中缓存），其余按目录 mtime 由旧到新删除。只处理名字恰为 40 位 hex
# 的快照目录：正在写入的 *.tmp.* 目录与其他内容一律不动。恒返回 0。
_ui_asset_cache_prune() {
    local keep=5
    local cache_root="${LLAMA_UI_ASSET_CACHE_DIR}"
    [[ -d "$cache_root" ]] || return 0
    local -a snaps=()
    local d
    for d in "$cache_root"/*/; do
        [[ -d "$d" ]] || continue
        local name
        name="$(basename "$d")"
        [[ "$name" =~ ^[0-9a-f]{40}$ ]] || continue
        snaps+=("$(stat -c %Y "$d" 2>/dev/null || echo 0) $d")
    done
    ((${#snaps[@]} > keep)) || return 0
    local -a ordered=()
    local line
    while IFS= read -r line; do
        ordered+=("${line#* }")
    done < <(printf '%s\n' ${snaps[@]+"${snaps[@]}"} | sort -rn)
    local idx
    for idx in "${!ordered[@]}"; do
        if (( idx >= keep )); then
            rm -rf -- "${ordered[$idx]}" 2>/dev/null || true
            llama_detail "清理旧 UI 资产快照: $(basename "${ordered[$idx]}")"
        fi
    done
    return 0
}

# Usage: _ui_asset_cache_restore
# 编译步骤前调用（CMake 配置之后）：缓存命中时把三项产物预放置回
# build/<ui_rel_dir>。恒返回 0——未命中/复制失败均为无操作，provisioning
# 退回正常网络路径。
_ui_asset_cache_restore() {
    local ui_rel
    ui_rel=$(_ui_asset_rel_dir) || return 0
    local key
    key=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD 2>/dev/null || true)
    [[ -n "$key" ]] || return 0
    local cache_dir="${LLAMA_UI_ASSET_CACHE_DIR}/${key}"
    # 以 stamp 为命中判据：只放 archive 不放 stamp 的部分快照不预放置
    #（stamp 缺失时 provisioning 仍需网络拉 .sha256 校验，半恢复无意义）
    [[ -f "${cache_dir}/.ui-stamp" ]] || return 0
    local ui_dir="${BUILD_DIR}/${ui_rel}"
    if ! mkdir -p "$ui_dir" 2>/dev/null; then
        return 0
    fi
    local item
    for item in dist.tar.gz .ui-stamp dist; do
        [[ -e "${cache_dir}/${item}" ]] || continue
        cp -a "${cache_dir}/${item}" "${ui_dir}/" 2>/dev/null || true
    done
    llama_detail "UI 资产缓存命中 (${key:0:7})，provisioning 将跳过 HF 下载"
}

# Usage: _warn_ui_not_embedded
# 验证阶段调用：源码带 UI 构建系统但产物缺 stamp（provisioning 未成功）
# 时告警——llama-server 可用但浏览器 Web UI 缺失，属"成功但有缺口"的
# 静默降级，须显式可见。注：上游 Priority 1（源码树预构建 <ui_rel>/dist，
# 不写 .ui-stamp）同样已嵌入 UI，据此豁免；Priority 2 的 npm 路径
# （LLAMA_BUILD_UI=ON）不写 stamp 且产物在构建目录——本项目旋钮表未
# 启用该路径（见 config.sh），如启用会误报。
_warn_ui_not_embedded() {
    local ui_rel
    ui_rel=$(_ui_asset_rel_dir) || return 0
    if [[ ! -f "${BUILD_DIR}/${ui_rel}/.ui-stamp" && ! -f "${LLAMA_CPP_SRC}/${ui_rel}/dist/index.html" ]]; then
        llama_warn "Web UI 未嵌入 llama-server（UI 资产下载未成功；API 调用不受影响）"
    fi
}

# --- 主逻辑 --------------------------------------------------
main() {
    # 脚本级变量（trap handler 无法访问 main() 局部变量）
    incremental=0
    local jobs
    # cuda_lib_dir 无初始化：`if cuda_lib_dir=$(_detect_cuda_lib_dir)` 的命令替换
    # 赋值是唯一写入点且必然执行（失败时赋空串并进 else），提前 ="" 是掩盖真实
    # 数据流的死代码
    local gcc_path gxx_path cuda_lib_dir
    local -a cmake_extra_args
    while (($# > 0)); do
        case "$1" in
            -i|--incremental)
                incremental=1
                shift
                ;;
            -h|--help)
                _show_help
                llama_safe_exit 0
                ;;
            --version)
                llama_show_version
                llama_safe_exit 0
                ;;
            *)
                llama_die "未知选项: $1"
                ;;
        esac
    done

    # --- 文件锁（在参数解析之后获取，--help/--version 不受锁占用影响） -------
    # 锁被占用以专属退出码退出（config.sh 的 LLAMA_EXIT_LOCK_BUSY）：update.sh 据此
    # 区分"另一进程正在构建"与真实构建失败——后者才回滚源码
    llama_acquire_lock || llama_die "无法获取文件锁" "$LLAMA_EXIT_LOCK_BUSY"

    # --- 前置检查 ------------------------------------------------
    # 激活 conda 环境（如果 CUDA 工具链通过 conda 安装）
    llama_activate_conda
    # 劫持由激活引入，钉住也须紧随其后：CMake try_compile 经环境继承，
    # nvcc 驱动 host 链接同样走 gcc 子进程——均在 CMake 配置前覆盖
    _pin_host_toolchain
    # conda 激活注入的 CFLAGS/CXXFLAGS 会压制 GGML_NATIVE 的 native 调优与
    # Release 的 -O3，并带入栈保护开销——在 CMake 配置前清理
    _sanitize_compiler_flags_env

    llama_step "前置检查"

    # if/else 而非 A && B || C：llama_ok 的 printf 失败（写端关闭/文件系统满）
    # 会被 || 分支误判为检查失败
    if llama_check_commands \
        cmake "cmake" \
        gcc "gcc" \
        g++ "g++" \
        python3 "python3" \
        flock "util-linux"; then
        llama_ok "构建工具检查通过"
    else
        llama_die "构建工具检查失败"
    fi

    # ninja 在 Debian/Ubuntu 上可能以 ninja-build 名称安装
    if ! command -v ninja &>/dev/null && ! command -v ninja-build &>/dev/null; then
        llama_die "缺少 ninja 或 ninja-build"
    fi

    if ! command -v nvcc &>/dev/null; then
        llama_warn "未找到 nvcc，CUDA 支持可能不可用"
    else
        llama_detail "NVCC: $(nvcc --version 2>/dev/null | tail -1)"
    fi

    llama_check_dir "$LLAMA_CPP_SRC" "llama.cpp 源码目录" || llama_die
    llama_check_file "${LLAMA_CPP_SRC}/CMakeLists.txt" "llama.cpp CMakeLists.txt" || llama_die

    llama_print_hardware_summary

    # --- 磁盘空间检查 --------------------------------------------
    llama_check_disk_space "$LLAMA_CPP_SRC" || llama_die

    # --- 动态检测 ------------------------------------------------
    jobs=$(llama_get_cpu_count)
    llama_detail "并行编译任务数: $jobs"

    # 自动检测 GCC/G++ 路径（优先 host 工具链目录，绕开 conda env bin 裸名
    # gcc/g++ 劫持）
    gcc_path=$(_resolve_host_compiler gcc)
    gxx_path=$(_resolve_host_compiler g++)
    llama_detail "C 编译器: $gcc_path"
    llama_detail "C++ 编译器: $gxx_path"
    # conda 注入的 -ccbin 与下方 CMAKE_CUDA_HOST_COMPILER 值不同会刷屏
    # nvcc 告警，改写为已解析的 host g++
    _normalize_nvcc_prepend_flags "$gxx_path"

    # CUDA RPATH 临时方案（b8940+）：llama.cpp 将 CUDA 依赖声明为 PRIVATE，
    # 导致非标准安装路径下 libcudart.so 链接失败（如 Anaconda）。
    # 通过 CMAKE_BUILD_RPATH 注入 CUDA 库路径。
    # TODO(upstream)：llama.cpp b8940+ 将 CUDA 依赖声明为 PRIVATE，导致
    # 非标准 CUDA 安装失败。上游修复可见性后，移除此代码块 + CMAKE_BUILD_RPATH。
    # 测试方法：构建时不设置 RPATH，对 llama-cli 运行 ldd —
    # 如果 libcudart 能正确解析，则此临时方案不再需要。
    if cuda_lib_dir=$(_detect_cuda_lib_dir); then
        llama_detail "CUDA 库路径: $cuda_lib_dir"
    else
        if command -v nvcc &>/dev/null; then
            llama_warn "无法自动检测 CUDA 库路径，构建可能失败"
        fi
        # 命令替换失败时 cuda_lib_dir 已被赋为空串（检测函数无输出），
        # 无需显式重置
    fi

    # --- 步骤 1：清理旧构建 --------------------------------------
    if [[ "$incremental" -eq 0 ]]; then
        _BUILD_TOUCHED=1  # 脚本级标记：已进入重建流程，EXIT trap 据此判断是否清理
        llama_step "步骤 1/4：清理旧构建"
        if [[ -d "$BUILD_DIR" ]]; then
            llama_info "移除旧 build 目录..."
            rm -rf "$BUILD_DIR"
        fi
        llama_ok "清理完成"
    else
        llama_step "步骤 1/4：增量构建（跳过清理）"
        # 立即使旧构建标记失效：增量构建会就地改动 build/（CMake 配置与编译都
        # 重写其中文件），失败或中断时若旧 .build-stamp 仍在，llama_check_build_health
        # 会凭"stamp == HEAD 且二进制可执行"把半重建的树判为健康，update.sh 随即
        # 打印"无需任何操作"并跳过重建（已实证）。标记只在验证通过后重写（步骤 4），
        # 删除失败按致命处理——否则又会回到"失败构建看起来健康"的状态
        rm -f -- "$BUILD_STAMP" || llama_die "无法使旧构建标记失效: ${BUILD_STAMP}"
    fi

    # --- 步骤 2：CMake 配置 ---------------------------------------
    llama_step "步骤 2/4：CMake 配置"

    llama_info "运行 CMake 配置..."

    # 仅在 cuda_lib_dir 非空时添加 CUDA 库 RPATH
    if [[ -n "$cuda_lib_dir" ]]; then
        cmake_extra_args=("-DCMAKE_BUILD_RPATH=$cuda_lib_dir")
    else
        cmake_extra_args=()
    fi

    # 由 config.sh 的 LLAMA_CMAKE_KNOBS 旋钮表生成 -D 透传参数：
    # 新增/调整构建旋钮只需改 config.sh，此处无需同步修改；
    # ${!knob} 间接展开在旋钮未定义时由 set -u 大声失败（而非静默漏传）
    local cmake_knob_args=() knob
    for knob in "${LLAMA_CMAKE_KNOBS[@]}"; do
        cmake_knob_args+=("-D${knob}=${!knob}")
    done

    # llama_run_silent 恒返回 0，退出码写入 cmake_exit（先 local 声明，
    # 动态作用域下的 printf -v 才会写入此局部变量）
    local cmake_exit
    llama_run_silent cmake_exit cmake -S "$LLAMA_CPP_SRC" -B "$BUILD_DIR" -G Ninja \
        -DCMAKE_C_COMPILER="$gcc_path" \
        -DCMAKE_CXX_COMPILER="$gxx_path" \
        -DCMAKE_CUDA_HOST_COMPILER="$gxx_path" \
        ${cmake_knob_args[@]+"${cmake_knob_args[@]}"} \
        ${cmake_extra_args[@]+"${cmake_extra_args[@]}"}

    if [[ "$cmake_exit" -ne 0 ]]; then
        llama_die "CMake 配置失败 (退出码: $cmake_exit)"
    fi

    llama_ok "CMake 配置完成"

    # UI 资产缓存恢复：在编译（provisioning 随 ninja 重跑）之前预放置，
    # 使 stamp 匹配时完全离线；未命中为无操作
    _ui_asset_cache_restore

    # --- 步骤 3：编译 --------------------------------------------
    llama_step "步骤 3/4：编译（${jobs} 核并行）"

    # 直跑（不经 llama_run_silent）：完整编译要 30-60 分钟，ninja 进度须
    # 流式可见——静默包装期间控制台零输出，无法区分卡死与编译中。
    # 步骤 2 的 CMake 配置保留 llama_run_silent：秒级命令，失败时转储完整
    # 输出、成功时保持安静。|| 捕获退出码（set -e 下失败不中止，由下方 die 报告）
    # 后台启动 + wait（_llama_spawn_long）：前台命令期间到达的 trapped 信号要等该
    # 命令结束才执行 handler——只发给本进程 PID 的 SIGTERM/SIGINT 会让 30-60 分钟的
    # 编译照常跑完，再被延迟触发的 _cleanup_on_exit 删掉这份已完成的构建（已实证）。
    # wait 可被 trapped 信号即时打断，_cleanup_on_exit 经 _long_child_pid 停止整棵
    # 编译进程树（cmake → ninja → 编译器）。输出仍直连调用者终端，退出码经 wait
    # 原样返回。_long_child_pid 是 main() 的局部变量：信号只会打断 main 执行期间的
    # wait，trap handler 经动态作用域读得到
    local build_exit=0 _long_child_pid=""
    _llama_spawn_long _long_child_pid cmake --build "$BUILD_DIR" -j "$jobs"
    wait "$_long_child_pid" || build_exit=$?
    _long_child_pid=""

    if [[ "$build_exit" -ne 0 ]]; then
        llama_die "编译失败 (退出码: $build_exit)"
    fi

    llama_ok "编译完成"

    # --- 步骤 4：验证构建 ----------------------------------------
    llama_step "步骤 4/4：验证构建"

    # _verify_build 以返回码报告错误数；|| 捕获防止 set -e 提前中止
    local verify_exit=0
    _verify_build || verify_exit=$?
    if [[ "$verify_exit" -gt 0 ]]; then
        llama_die "构建验证失败，${verify_exit} 个错误"
    fi
    # 先取 HEAD 成功后再写 stamp：重定向先于 git 执行，
    # git 失败时直接写会留下空 stamp（llama_check_build_health 曾因此误判健康）
    local head_sha
    if head_sha=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD 2>/dev/null); then
        printf '%s\n' "$head_sha" > "$BUILD_STAMP" || llama_warn "无法写入构建标记"
    else
        llama_warn "无法读取源码 commit，跳过构建标记"
    fi
    # 构建已验证通过且 stamp 写入——事务已提交。双保险防止此后（缓存快照、摘要打印
    # 期间）SIGINT/SIGTERM/SIGHUP 撤销已提交事务（与 update.sh "成功事务不可被信号
    # 撤销"对齐）：
    #   - _BUILD_COMMITTED=1：使 _cleanup_on_exit 的删除条件结构性短路，不依赖
    #     EXIT trap 上 $? 偶为 0 这一非保证（信号路径 $? 因 bash 版本/上下文而异）
    #   - llama_cleanup_trap：解除信号 trap，阻止 _cleanup_on_exit 被显式传入
    #     129/130/143（否则即便不删目录也会以非零退出码谎报失败）
    # 必须紧随 stamp 写入、先于下方的 _ui_asset_cache_save：快照要把约 12MB/300 个
    # 文件复制进缓存目录，HDD 上耗时以秒计——此前标志在快照之后才置位，该窗口内的
    # Ctrl-C 会把刚构建完成并已验证的 build 目录整个删掉（已实证）。快照被信号
    # 打断只影响缓存本身（cp 失败即丢弃本次快照），不再波及已提交的构建
    _BUILD_COMMITTED=1
    llama_cleanup_trap
    # UI 嵌入检查（非致命告警）+ 缓存快照：provisioning 成功则留档，
    # 供下次全量清理后离线恢复（两者均恒返回 0，不影响本构建的成败判定）
    _warn_ui_not_embedded
    _ui_asset_cache_save
    echo
    llama_ok "构建完成！"
    echo
    # BUILD_BIN_DIR（config.sh 单一定义的共享协议，可独立覆盖）——
    # 与 _verify_build 及 update.sh 的成功摘要保持同一视角
    llama_print_run_examples "$BUILD_BIN_DIR"
    return 0
}

if [[ "${_LLAMA_SOURCE_ONLY:-}" != "1" ]]; then
    main "$@"
    _main_rc=$?
    llama_return_or_exit "$_main_rc"
fi
