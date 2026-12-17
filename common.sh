#!/bin/bash
# ============================================================
# common.sh — 共享工具函数库
# 所有辅助脚本的共享工具
# 要求：Bash >= 4.2（项目声明的兼容下限；早期依赖的 [[ -v ]] 用法已移除，
# 现由 declare -A / local -A 关联数组与 ${var,,} 等更早引入的特性构成实际依赖）
# ============================================================

# --- 防止重复 source -----------------------------------------
_LLAMA_COMMON_SOURCED=${_LLAMA_COMMON_SOURCED:-0}
if [[ "$_LLAMA_COMMON_SOURCED" -eq 1 ]]; then
    return 0 2>/dev/null || true
fi
_LLAMA_COMMON_SOURCED=1
# --- 安全设置 ------------------------------------------------
# 仅在直接执行时启用严格模式（source 时不启用）
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
fi

# --- 颜色 ----------------------------------------------------
# 颜色变量名清单（单一来源）：驱动 llama_save_colors / llama_load_colors /
# llama_restore_colors，消除此前 common.sh 与 run_env.sh 各维护一份副本的重复。
readonly _LLAMA_COLOR_VARS=(RED GREEN YELLOW CYAN BLUE BOLD NC)

# Usage: llama_save_colors
# 保存当前颜色变量值（_LLAMA_COLOR_VARS 列表），供 llama_restore_colors 恢复。
llama_save_colors() {
    local cvar
    for cvar in "${_LLAMA_COLOR_VARS[@]}"; do
        printf -v "_LLAMA_SAVED_${cvar}" '%s' "${!cvar-}"
    done
}

# Usage: llama_restore_colors
# 恢复 llama_save_colors 保存的颜色变量。清理临时变量。
llama_restore_colors() {
    local cvar saved_var
    for cvar in "${_LLAMA_COLOR_VARS[@]}"; do
        saved_var="_LLAMA_SAVED_${cvar}"
        if [[ -n "${!saved_var+isset}" ]]; then
            printf -v "$cvar" '%s' "${!saved_var}"
        else
            unset "$cvar" 2>/dev/null || true
        fi
        unset "$saved_var"
    done
}

# Usage: llama_load_colors
# 定义颜色变量（仅 stdout 为终端时着色），并把定义前的当前值存入保存槽，供
# llama_restore_colors 恢复。
# 保存槽已有待恢复值（_LLAMA_SAVED_* 仍存在）时不覆盖：连续两次调用不得把上一轮
# 定义的颜色误存为"调用者原值"，否则 restore 会把真正的原值换成中间态。
# 调用方：
#   - common.sh 被 source 时自动调用一次（保存调用者已有的同名变量，使 run_env.sh
#     退出时的 llama_restore_colors 能恢复父 shell 原值，而不是 unset 销毁用户预设；
#     unset 与空串不做区分，恢复为空串）
#   - run_env.sh 在 source common.sh 之后无条件再调用一次：父 shell 已加载过
#     common.sh 时该 source 是 no-op（防重复守卫），颜色既未重新保存也未按当前
#     tty 重新定义；首次加载时保存槽待恢复，本次调用只重定义颜色
llama_load_colors() {
    local cvar saved_var pending=0
    for cvar in "${_LLAMA_COLOR_VARS[@]}"; do
        saved_var="_LLAMA_SAVED_${cvar}"
        if [[ -n "${!saved_var+isset}" ]]; then
            pending=1
            break
        fi
    done
    if (( ! pending )); then
        llama_save_colors
    fi
    if [[ -t 1 ]]; then
        RED='\033[0;31m'
        GREEN='\033[0;32m'
        YELLOW='\033[1;33m'
        CYAN='\033[0;36m'
        BLUE='\033[0;34m'
        BOLD='\033[1m'
        NC='\033[0m'
    else
        RED=''
        GREEN=''
        YELLOW=''
        CYAN=''
        BLUE=''
        BOLD=''
        NC=''
    fi
}

llama_load_colors

# --- 日志 ----------------------------------------------------
# Usage: llama_detail <message>
# 向 stdout 输出带有蓝色箭头前缀的详细信息。
# Usage: llama_step <header>
# 向 stdout 输出粗体节标题。
# Usage: llama_err <message>
# 向 stderr 输出红色 [ERROR] 前缀的错误消息。
# Usage: llama_warn <message>
# 向 stdout 输出黄色 [WARN] 前缀的警告消息。
# Usage: llama_ok <message>
# 向 stdout 输出绿色 [OK] 前缀的成功消息。
# Usage: llama_info <message>
# 向 stdout 输出青色 [INFO] 前缀的信息消息。
# 前缀用 %b 展开颜色转义，消息体用 %s 字面输出——防止外部文本（编译器/conda
# 报错等）中的反斜杠序列被 %b 改写，或向终端注入 ANSI 控制序列。
llama_info()  { printf '%b%s\n' "${CYAN}[INFO]${NC} " "$*"; }
llama_ok()    { printf '%b%s\n' "${GREEN}[OK]${NC} " "$*"; }
llama_warn()  { printf '%b%s\n' "${YELLOW}[WARN]${NC} " "$*"; }
llama_err()   { printf '%b%s\n' "${RED}[ERROR]${NC} " "$*" >&2; }
llama_step()  { printf '%b=== %s ===%b\n' "\n${BOLD}" "$*" "${NC}"; }
llama_detail() { printf '%b%s\n' "${BLUE}  →${NC} " "$*"; }

# --- 前置条件检查 --------------------------------------------
# Usage: llama_check_commands <cmd1> [pkg1] <cmd2> [pkg2] ...
llama_check_commands() {
    local missing=()
    while (($# >= 2)); do
        local cmd="$1"
        local pkg="$2"
        shift 2
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd ($pkg)")
        fi
    done
    if (($# > 0)); then
        llama_warn "依赖参数不完整，已忽略: $*"
    fi
    if ((${#missing[@]} > 0)); then
        llama_err "缺少以下依赖:"
        local m
        for m in "${missing[@]}"; do
            llama_detail "$m"
        done
        return 1
    fi
    return 0
}

# --- 路径验证 ------------------------------------------------
# Usage: llama_check_dir <path> [description]
llama_check_dir() {
    local path="$1"
    local desc="${2:-目录}"
    if [[ ! -d "$path" ]]; then
        llama_err "$desc 不存在: $path"
        return 1
    fi
    return 0
}

# Usage: llama_check_file <path> [description]
llama_check_file() {
    local path="$1"
    local desc="${2:-文件}"
    if [[ ! -f "$path" ]]; then
        llama_err "$desc 不存在: $path"
        return 1
    fi
    return 0
}

# --- CPU 检测 ------------------------------------------------
# Usage: llama_get_cpu_count
# 输出可用 CPU 线程数。
# nproc 前清掉 OMP_NUM_THREADS / OMP_THREAD_LIMIT（env -u）：GNU nproc 会把这两个变量
# 当作可用核数——导出过它们的 shell（OpenBLAS/数值计算环境常见）里 build.sh 的 -j
# 会被静默压到该值。清除不影响 nproc 对 CPU 亲和性/cgroup 的判断。
llama_get_cpu_count() {
    local ncpu
    ncpu=$(env -u OMP_NUM_THREADS -u OMP_THREAD_LIMIT nproc 2>/dev/null) || \
    ncpu=$(sysctl -n hw.ncpu 2>/dev/null) || \
    ncpu=$(grep -c ^processor /proc/cpuinfo 2>/dev/null) || \
    ncpu=4 # 回退 4：未知平台的保守默认值
    echo "$ncpu"
}

# --- GPU 检测 ------------------------------------------------
# Usage: llama_get_gpu_count
# 返回通过 nvidia-smi 检测到的 NVIDIA GPU 数量。
# 输出：stdout 输出 GPU 数量（无则为 0）；退出码：nvidia-smi 正常工作返回 0，
# 未安装或执行失败（驱动/NVML 异常）返回 1。
# 执行失败必须与"无 GPU"区分：nvidia-smi 非零退出时经 stderr 警告（stdout
# 是数量契约，不能混入），否则驱动故障会被谎报为"0 块 GPU"——与
# llama_print_hardware_summary 的 smi_rc 三分支处理对齐。
llama_get_gpu_count() {
    if command -v nvidia-smi &>/dev/null; then
        local smi_out smi_rc=0
        smi_out=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null) || smi_rc=$?
        if [[ "$smi_rc" -ne 0 ]]; then
            llama_warn "nvidia-smi 存在但执行失败（退出码: ${smi_rc}）——驱动异常？按 0 块 GPU 处理" >&2
            echo "0"
            return 1
        fi
        # 退出码 0 但无输出（驱动异常边缘情形）：here-string 恒附加换行，
        # 不经 -n 守卫会得到幻影计数 1
        local count=0
        [[ -n "$smi_out" ]] && count=$(wc -l <<< "$smi_out")
        echo "$count"
        return 0
    fi
    echo "0"
    return 1
}

# --- 硬件信息采集 --------------------------------------------
# 集中采集对 llama.cpp 构建与运行有意义的硬件信息。
# 设计原则：无 root 依赖；外部工具缺失时优雅降级（输出空串/0/未知）；
#           仅读取系统状态，绝不修改。复用上文 llama_get_cpu_count /
#           llama_get_gpu_count，此处补充结构化的拓扑/指令集/互联信息。

# Usage: _llama_join <separator> <element>...
# 用分隔符连接各元素，输出到 stdout；无元素时输出空串。
_llama_join() {
    local sep="$1"; shift
    local out="" e
    for e in "$@"; do
        out="${out:+${out}${sep}}${e}"
    done
    printf '%s' "$out"
}

# Usage: _llama_lscpu_field <field_regex> [lscpu_output]
# 解析 lscpu 输出中首个匹配字段（$1 为作用于首列的正则）的值，去前导空格。
# lscpu 不可用时输出空串。
# [lscpu_output] 缺省时现场调用 lscpu；批量消费方（llama_print_hardware_summary
# 经 llama_hw_cpu_* 透传）显式传入同一份输出，免去每字段一次 lscpu fork
# （原一次汇总 4 次 lscpu，各读一遍 sysfs）。空串视为未提供——调用方
# 无预取输出时回退现场调用（lscpu 缺失时的重复 ENOENT fork 开销可忽略）。
# 不设跨调用缓存：消费方经 $(...) 命令替换调用，缓存赋值发生在子 shell 中
# 随之销毁（曾经的 _LLAMA_LSCPU_CACHE 是恒未命中的死代码）。
# LC_ALL=C 固定英文输出，防止本地化字段名（如中文 "型号:"）导致匹配失败。
_llama_lscpu_field() {
    # || true：lscpu 不可用时（缺失/损坏）赋值在 pipefail 下返回非零，
    # 会中止 build.sh（经 llama_hw_cpu_* → llama_print_hardware_summary 调用链）。
    # 加 || true 后输出为空串，调用者得到空串，从而触发 /proc/cpuinfo 回退或 0 回退。
    local out="${2:-$(LC_ALL=C lscpu 2>/dev/null || true)}"
    awk -F: -v re="$1" '
        $1 ~ re { sub(/^[[:space:]]+/, "", $2); print $2; exit }
    ' <<< "$out"
}

# Usage: llama_hw_cpu_model [lscpu_output]
# 输出 CPU 型号字符串；无法获取时输出空串。
# 可选 [lscpu_output]：调用方预取的 lscpu 输出（透传给 _llama_lscpu_field
# 免重复 fork），缺省时现场调用——无参调用行为与历史版本完全一致。
llama_hw_cpu_model() {
    local model
    model=$(_llama_lscpu_field "Model name" "${1:-}")
    if [[ -z "$model" ]]; then
        # || true：/proc/cpuinfo 不可读时（容器/沙箱环境）awk 返回非零，
        # pipefail+set -e 下会中止；加 || true 后 model 为空串，符合契约。
        model=$(awk -F: '/^model name/ { sub(/^ +/, "", $2); print $2; exit }' /proc/cpuinfo 2>/dev/null || true)
    fi
    printf '%s' "$model"
}

# Usage: llama_hw_cpu_sockets [lscpu_output]
# 输出物理 CPU（socket）数量；无法获取时输出 0。
# [lscpu_output] 语义同 llama_hw_cpu_model。
llama_hw_cpu_sockets() {
    local n
    n=$(_llama_lscpu_field "^Socket" "${1:-}")
    # if/else 而非 A && B || C：printf 失败（写端关闭）会被 || 分支误判，
    # 输出 0 而非真实值（与 build.sh 前置检查的同款约定一致）
    if [[ "$n" =~ ^[0-9]+$ ]]; then
        printf '%s' "$n"
    else
        printf 0
    fi
}

# Usage: llama_hw_cpu_cores_physical [lscpu_output]
# 输出物理核总数（sockets × 每路核数）；无法获取时输出 0。
# [lscpu_output] 语义同 llama_hw_cpu_model（同时供内部的 sockets 查询复用）。
llama_hw_cpu_cores_physical() {
    local sockets per_socket
    sockets=$(llama_hw_cpu_sockets "${1:-}")
    per_socket=$(_llama_lscpu_field "^Core" "${1:-}")
    if [[ "$sockets" =~ ^[0-9]+$ && "$per_socket" =~ ^[0-9]+$ ]]; then
        printf '%s' $((sockets * per_socket))
    else
        printf 0
    fi
}

# llama.cpp CPU 后端相关的指令集映射（/proc/cpuinfo flag 名 → 显示名）。
# 与 ggml/src/CMakeLists.txt 的 CPU 后端变体对应：haswell 起 CPU 路径有意义。
# shellcheck disable=SC2034  # 数组由 llama_hw_cpu_flags 通过下标读取
readonly _LLAMA_HW_CPU_FLAGS_BASIC=(
    "sse4_2:SSE4.2" "avx:AVX" "avx2:AVX2" "fma:FMA" "f16c:F16C" "bmi2:BMI2" "avx_vnni:AVX-VNNI"
)
# shellcheck disable=SC2034
# flag 名须与 /proc/cpuinfo 严格一致（Linux 内核 cpufeatures.h）：
# vnni/bf16/fp16 带下划线（avx512_vnni 等），vbmi 无下划线——拼错会永不命中
readonly _LLAMA_HW_CPU_FLAGS_AVX512=(
    "avx512f:F" "avx512cd:CD" "avx512bw:BW" "avx512dq:DQ" "avx512vl:VL"
    "avx512vbmi:VBMI" "avx512_vnni:VNNI" "avx512_bf16:BF16" "avx512_fp16:FP16"
)

# Usage: llama_hw_cpu_flags
# 输出 llama.cpp 相关的 CPU 加速指令集（逗号分隔）；无 AVX-512 时不含其子集。
# AVX-512 各子集合并显示为 AVX-512(F,CD,BW,...)。无 /proc/cpuinfo 时输出空串。
llama_hw_cpu_flags() {
    local flags_line
    flags_line=$(awk -F: '/^flags/ { sub(/^ +/, "", $2); print $2; exit }' /proc/cpuinfo 2>/dev/null || true)
    [[ -z "$flags_line" ]] && return 0

    local padded=" $flags_line "
    local result=() pair flag name
    for pair in "${_LLAMA_HW_CPU_FLAGS_BASIC[@]}"; do
        flag="${pair%%:*}"; name="${pair##*:}"
        [[ "$padded" == *" $flag "* ]] && result+=("$name")
    done

    local avx512=()
    for pair in "${_LLAMA_HW_CPU_FLAGS_AVX512[@]}"; do
        flag="${pair%%:*}"; name="${pair##*:}"
        [[ "$padded" == *" $flag "* ]] && avx512+=("$name")
    done
    if ((${#avx512[@]} > 0)); then
        result+=("AVX-512($(_llama_join ',' "${avx512[@]}"))")
    fi

    # ${result[@]+...}：空数组在 Bash ≤4.3 + set -u 下展开 "${result[@]}"
    # 会报 unbound variable（4.4 才修复），与 build.sh 的 cmake_extra_args 同款防护。
    _llama_join ', ' ${result[@]+"${result[@]}"}
}

# Usage: llama_hw_mem_total_bytes
# 输出内存总量（字节）；无法获取时输出 0。
llama_hw_mem_total_bytes() {
    local kb
    kb=$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null || true)
    # if/else 而非 A && B || C：同 llama_hw_cpu_sockets
    if [[ "$kb" =~ ^[0-9]+$ ]]; then
        printf '%s' $((kb * 1024))
    else
        printf 0
    fi
}

# Usage: llama_hw_mem_total_human
# 输出内存总量的人类可读格式（复用 llama_human_size）；未知时输出"未知"。
llama_hw_mem_total_human() {
    local bytes
    bytes=$(llama_hw_mem_total_bytes)
    if ((bytes > 0)); then
        llama_human_size "$bytes"
    else
        printf '未知'
    fi
}

# Usage: llama_print_hardware_summary
# 打印完整硬件信息汇总（CPU 拓扑/指令集、内存、GPU、NVLink 互联）。
# 外部工具（lscpu/nvidia-smi）缺失时优雅降级，仅打印可获取的部分。
# 供 build.sh 前置检查与 run_env.sh --status 调用。
llama_print_hardware_summary() {
    llama_step "硬件信息"

    # --- CPU ---
    # 单次 lscpu 供全部字段消费（原逐字段调用，一次汇总 4 次 lscpu——
    # 每次 fork 都重读 sysfs）；空输出（lscpu 不可用）时 hw 函数回退
    # 现场调用再走 /proc/cpuinfo 回退，行为与逐次调用一致
    local lscpu_out
    lscpu_out=$(LC_ALL=C lscpu 2>/dev/null || true)
    local cpu_model sockets cores_phy cores_log flags
    cpu_model=$(llama_hw_cpu_model "$lscpu_out")
    sockets=$(llama_hw_cpu_sockets "$lscpu_out")
    cores_phy=$(llama_hw_cpu_cores_physical "$lscpu_out")
    cores_log=$(llama_get_cpu_count)
    flags=$(llama_hw_cpu_flags)

    [[ -n "$cpu_model" ]] && llama_detail "CPU:    ${cpu_model}"
    if ((sockets > 0 && cores_phy > 0)); then
        local per_socket=$((cores_phy / sockets))
        llama_detail "拓扑:   ${sockets} 路 × ${per_socket} 物理核（共 ${cores_phy} 物理核 / ${cores_log} 线程）"
    fi
    if [[ -n "$flags" ]]; then
        llama_detail "指令集: ${flags}"
        [[ "$flags" == *"AVX-512"* ]] || \
            llama_detail "        （无 AVX-512 — GGML_NATIVE 将生成 haswell 级 CPU 后端）"
    fi

    # --- 内存 ---
    llama_detail "内存:   $(llama_hw_mem_total_human)"

    # --- GPU + NVLink 互联 ---
    # 单次 nvidia-smi 查询同时得到数量与详情：nvidia-smi 每次启动需 50-150ms
    # （驱动初始化），先计数再查详情的两段式会重复付出该开销。
    # command -v 只验证二进制存在；执行失败（驱动/NVML 不匹配）必须区分于
    # "无 GPU"——进程替换的失败不可见，曾把驱动故障谎报为"未检测到 NVIDIA GPU"
    local gpu_lines=()
    if command -v nvidia-smi &>/dev/null; then
        local smi_out smi_rc=0
        smi_out=$(nvidia-smi --query-gpu=index,name,compute_cap,memory.total \
                            --format=csv,noheader,nounits 2>/dev/null) || smi_rc=$?
        if [[ "$smi_rc" -ne 0 ]]; then
            llama_warn "nvidia-smi 存在但执行失败（退出码: ${smi_rc}）——驱动异常？GPU 信息不可用"
        else
            # 参数扩展替代 sed（csv 的 ", " → 字段分隔符 "|"）
            # 仅非空才 mapfile：here-string 恒附加换行，空 smi_out 会让 mapfile
            # 得到 1 个幻影空元素（gpu_count 误为 1），打印 "GPU（1 块）" + 空字段
            # （nvidia-smi 退出码 0 但无 stdout 的驱动异常边缘情形，已实证）
            [[ -n "$smi_out" ]] && mapfile -t gpu_lines <<< "${smi_out//, /|}"
        fi
    fi
    local gpu_count=${#gpu_lines[@]}
    if ((gpu_count > 0)); then
        llama_detail "GPU（${gpu_count} 块）:"
        local idx name cc vram vram_human gpu_line
        for gpu_line in "${gpu_lines[@]}"; do
            IFS='|' read -r idx name cc vram <<< "$gpu_line"
            vram_human="?"
            [[ "$vram" =~ ^[0-9]+$ ]] && vram_human=$(llama_human_size $((vram * 1024 * 1024)))
            # compute_cap 输出形如 7.5——CUDA 惯例命名是拼接（sm_75），
            # 与 CMAKE_CUDA_ARCHITECTURES=75 / build.sh 头注释保持一致
            llama_detail "  [${idx}] ${name}（sm_${cc/./}, ${vram_human}）"
        done

        # NVLink 拓扑：topo -m 矩阵中 GPU 间互联类型，NV# 表示 # 条 NVLink 绑定
        local max_nv
        # || true：PCIe-only 多 GPU 系统中 grep 找不到 NV* 条目返回 1，
        # pipefail+set -e 下会中止 build.sh（build.sh 的 main() 在 set -euo pipefail 下调用本函数）。
        # sort -uV（版本排序）：混合拓扑中 NV12 字典序小于 NV2，
        # 字典序 sort -u | tail -1 会错取 NV2；按数值排序取最大绑定数。
        max_nv=$(nvidia-smi topo -m 2>/dev/null | grep -oE 'NV[0-9]+' | sort -uV | tail -1 || true)
        if [[ -n "$max_nv" ]]; then
            local links link_bw
            links=${max_nv#NV}
            link_bw=$(nvidia-smi nvlink --status -i 0 2>/dev/null | grep -oE '[0-9.]+ GB/s' | head -1 || true)
            if [[ -n "$link_bw" ]]; then
                local agg
                agg=$(awk -v b="${link_bw% GB/s}" -v n="$links" 'BEGIN{printf "%.1f", b*n}')
                llama_detail "NVLink: ${max_nv}（${links} 链路，单链路 ${link_bw}，聚合约 ${agg} GB/s）"
            else
                llama_detail "NVLink: ${max_nv}（${links} 链路）"
            fi
        else
            llama_detail "NVLink: 未检测到（GPU 间经 PCIe 互联）"
        fi
    else
        llama_detail "GPU:    未检测到 NVIDIA GPU"
    fi
}

# --- conda 环境 -----------------------------------------------
# Usage: llama_activate_conda
# 检测并激活 conda 环境。遵循 config.sh 中的 CONDA_AUTO_ACTIVATE
# 和 CONDA_ENV_NAME 设置。CONDA_ENV_NAME 恒为权威：当前激活的是
# 其他环境时强制切换；已定位 conda 但激活失败（环境不存在等）
# 返回 1。找不到 conda 安装 / 缺 conda.sh 时软跳过返回 0
# （conda 仅为可选工具链来源，CUDA 亦可系统级安装）。
llama_activate_conda() {
    if [[ "${CONDA_AUTO_ACTIVATE:-1}" != "1" ]]; then
        return 0
    fi

    local target_env="${CONDA_ENV_NAME:-base}"

    # 已在目标环境则短路。必须用 CONDA_DEFAULT_ENV 比较——base 环境的
    # CONDA_PREFIX 是安装根（basename 是 anaconda 而非 base）。
    # CONDA_DEFAULT_ENV 缺失但 CONDA_PREFIX 存在时无法可靠判断，
    # 按需要切换处理（conda activate 幂等，安全）。
    if [[ -n "${CONDA_DEFAULT_ENV:-}" && "$CONDA_DEFAULT_ENV" == "$target_env" ]]; then
        llama_info "conda 环境已激活: ${CONDA_PREFIX:-$target_env}"
        return 0
    fi

    local conda_root="" conda_exe_root=""

    if [[ -n "${CONDA_EXE:-}" && -x "$CONDA_EXE" ]]; then
        # readlink -f 先解析符号链接：conda 经 symlink 暴露（如
        # /usr/local/bin/conda → /opt/conda/bin/conda）时，dirname/.. 得到的
        # 是链接所在目录而非真实安装根——非空即短路下方候选清单与
        # conda info --base 回退，符号链接形态的安装永远找不到 conda.sh（已实证）
        local conda_exe_real
        conda_exe_real=$(readlink -f "$CONDA_EXE" 2>/dev/null || true)
        conda_root="$(cd "$(dirname "${conda_exe_real:-$CONDA_EXE}")/.." 2>/dev/null && pwd)" || true
    fi
    # CONDA_EXE 也可能是包装脚本/入口点（pip 安装的 conda、手写 wrapper）而非安装
    # 目录里的符号链接——其所在目录的上一级并不是安装根。推导结果里找不到 conda.sh
    # 时不直接采信：记下来供下方找不到其他安装时诊断，继续走候选目录与
    # conda info --base；此前直接采信，只警告"缺少 shell 初始化脚本"并软跳过，
    # 真实安装里的环境不会被激活（已实证）
    if [[ -n "$conda_root" && ! -f "${conda_root}/etc/profile.d/conda.sh" ]]; then
        conda_exe_root="$conda_root"
        conda_root=""
    fi

    if [[ -z "$conda_root" ]]; then
        local candidate
        for candidate in \
            "${HOME}/miniconda3" \
            "${HOME}/anaconda3" \
            "${HOME}/miniforge3" \
            "/opt/conda" \
            "/opt/miniconda3" \
            "/opt/anaconda3" \
            "/opt/miniforge3"
        do
            if [[ -f "${candidate}/etc/profile.d/conda.sh" ]]; then
                conda_root="$candidate"
                break
            fi
        done
    fi

    if [[ -z "$conda_root" ]]; then
        if command -v conda &>/dev/null; then
            conda_root="$(conda info --base 2>/dev/null || true)"
        fi
    fi

    if [[ -z "$conda_root" ]]; then
        # CONDA_EXE 推导出的目录不含 conda.sh 且没有其他可用安装：保留诊断，
        # 让"conda 在 PATH 上却无法激活"的原因可见
        if [[ -n "$conda_exe_root" ]]; then
            llama_warn "找到 conda 安装 (${conda_exe_root}) 但缺少 shell 初始化脚本（CONDA_EXE 可能是包装脚本？），且未找到其他 conda 安装"
        fi
        return 0
    fi

    local conda_sh="${conda_root}/etc/profile.d/conda.sh"
    if [[ ! -f "$conda_sh" ]]; then
        llama_warn "找到 conda 安装 (${conda_root}) 但缺少 shell 初始化脚本"
        return 0
    fi

    # 保存 shell 选项，为外部 conda 脚本放宽严格模式。
    # conda 激活脚本可能引用未设置变量，或在 set -euo pipefail
    # 下导致脚本退出（例如 conda 的 ~cuda-nvcc_activate.sh
    # 未做防护就直接引用 NVCC_PREPEND_FLAGS）。
    # 注意：不能用 prev_opts=$(set +o) 保存 errexit——bash 默认在命令替换
    # 子 shell 中重置 errexit（shopt inherit_errexit 默认 off），捕获到的
    # 恒为 "set +o errexit"，eval 恢复后会把调用者的 set -e 永久静默关闭。
    # $- 在当前 shell 读取，不受该重置影响（|| / if 等豁免上下文中仍正确）。
    local restore_e=0 restore_u=0
    if [[ $- == *e* ]]; then restore_e=1; fi
    if [[ $- == *u* ]]; then restore_u=1; fi
    set +eu

    # shellcheck source=/dev/null
    source "$conda_sh"

    # 直接执行 conda activate（不在命令替换子 shell 中执行，否则环境变更会丢失）
    local activate_rc=0
    local conda_err_file
    conda_err_file=$(mktemp "${TMPDIR:-/tmp}/conda_activate_err.XXXXXX" 2>/dev/null) || conda_err_file=""
    if [[ -n "$conda_err_file" ]]; then
        if conda activate "$target_env" 2>"$conda_err_file"; then
            llama_ok "已激活 conda 环境: ${target_env}"
        else
            activate_rc=1
            llama_err "conda 环境激活失败: ${target_env}（环境不存在？请用 conda env list 确认，或检查 CONDA_ENV_NAME 设置）"
            llama_detail "$(cat "$conda_err_file" 2>/dev/null || true)"
        fi
        rm -f "$conda_err_file"
    else
        # 无法创建临时文件，回退到静默模式（不捕获 stderr）
        if conda activate "$target_env" 2>/dev/null; then
            llama_ok "已激活 conda 环境: ${target_env}"
        else
            activate_rc=1
            llama_err "conda 环境激活失败: ${target_env}（环境不存在？请用 conda env list 确认，或检查 CONDA_ENV_NAME 设置）"
        fi
    fi

    # 恢复之前的 shell 选项（仅恢复本函数改动的 e/u）
    # 对称恢复：原本开启的重新开启；原本关闭的强制关闭——既精确还原调用者
    # 原状（函数内部曾 set +e/+u 容忍 conda 失败），又防止被 source 的
    # conda.sh/profile.d 脚本新启用的 -e/-u 泄漏（如 source run_env.sh 的父
    # shell，其按设计不启用 errexit）
    if ((restore_u)); then set -u; else set +u; fi
    if ((restore_e)); then set -e; else set +e; fi

    return "$activate_rc"
}

# --- 文件锁 --------------------------------------------------
# 动态文件描述符（exec {fd}>>）：bash 不会为此自动设置 FD_CLOEXEC，故
# fork 出的子进程（ninja/gcc 等）会继承该 fd。正常运行无害——本进程退出
# （含经 trap 清理的信号）时 fd 关闭、锁随即释放；仅当本进程被 SIGKILL/
# OOM-kill 而 fork 的子进程仍幸存时，锁可能延迟至孤儿退出才释放。

# Usage: _lock_grab <lock_file>
# 打开锁文件、flock、写入持有者 PID。
# 返回：0=成功（设置 LOCK_FD），1=锁被占用（或等待超时），2=锁文件无法
# 打开/写入（已输出错误）。
# 内部辅助 — 供 llama_acquire_lock / llama_acquire_lock_wait 与
# _recover_stale_lock 复用，消除多份「exec {fd}>> → flock → 截断 → 写 PID
# → LOCK_FD=$fd」重复拷贝。
# $2（wait_sec，缺省 0）＝ flock 模式：0 为非阻塞（flock -n，历史行为）；
# 正数为阻塞等待（flock -w <wait_sec>），供"持锁者已知将退出"的场景。
_lock_grab() {
    local lock_file="$1"
    local wait_sec="${2:-0}"
    local fd
    # 拒绝符号链接与非常规文件：XDG_RUNTIME_DIR 缺失时锁文件路径退化为可预测的
    # /tmp/llama_cpp_helper-<UID>.lock（config.sh），exec {fd}>> 与下方的
    # printf > 截断写均跟随符号链接——预置 symlink 会构成同机本地 clobber 面
    if [[ -L "$lock_file" || ( -e "$lock_file" && ! -f "$lock_file" ) ]]; then
        llama_err "锁文件不是常规文件（拒绝跟随符号链接）: ${lock_file}"
        return 2
    fi
    # if ! 守护：exec 重定向失败时只打印错误并返回，不杀死 shell
    if ! exec {fd}>>"$lock_file"; then
        llama_err "无法打开锁文件: ${lock_file}"
        return 2
    fi
    local -a flock_args
    if ((wait_sec > 0)); then
        flock_args=(-w "$wait_sec")
    else
        flock_args=(-n)
    fi
    if ! flock "${flock_args[@]}" "$fd"; then
        # bash 关闭已关闭/无效的 fd 静默返回 0——这里不能加 2>/dev/null：
        # 无命令 exec 的重定向会永久改变当前 shell 的 stderr，
        # 实测会吞掉调用点之后的全部 llama_err 输出
        exec {fd}>&-
        return 1
    fi
    # 单步 open+write 写入 PID：原「: > 截断 + echo $$ 追加」两步之间存在
    # 竞争者读到空文件的窗口。$BASHPID 在子 shell 中也是实际持锁进程的
    # PID（$$ 会写成顶层 shell 的 PID，活锁被误诊为残留锁）
    if ! printf '%s\n' "$BASHPID" > "$lock_file"; then
        llama_err "无法写入锁文件: ${lock_file}"
        exec {fd}>&-
        return 2
    fi
    LOCK_FD=$fd
    return 0
}

# Usage: _recover_stale_lock <lock_file>
# 尝试恢复残留锁。成功返回 0（设置 LOCK_FD），失败返回 1。
# 内部辅助函数 — 仅由 llama_acquire_lock 调用。
_recover_stale_lock() {
    local lock_file="$1"
    local holder_pid
    holder_pid=$(cat "$lock_file" 2>/dev/null || true)

    llama_warn "检测到残留锁（原持有者 PID ${holder_pid:-未知} 已不存在）"
    llama_detail "尝试自动清理残留锁..."
    local grab_rc=0
    _lock_grab "$lock_file" || grab_rc=$?
    if [[ "$grab_rc" -eq 2 ]]; then
        return 1  # 打开/写入失败，_lock_grab 已输出明确错误
    fi
    if [[ "$grab_rc" -ne 0 ]]; then
        llama_err "自动清理失败，锁仍然被占用"
        llama_detail "请手动检查是否有其他进程在使用该锁文件"
        llama_detail "请在确认没有其他进程占用锁文件后重试"
        return 1
    fi

    llama_ok "残留锁已自动清理，继续执行"
    return 0
}

# Usage: llama_acquire_lock [lock_file]
# 返回：成功返回 0（设置 LOCK_FD），锁被占用或不可用返回 1。
llama_acquire_lock() {
    # ${LOCK_FILE:-}：未 source config.sh 的调用方在 set -u 下也应得到
    # 下方"未指定锁文件路径"的明确诊断，而非 bash 裸 unbound variable 中止
    local lock_file="${1:-${LOCK_FILE:-}}"  # 默认使用脚本级 LOCK_FILE
    if [[ -z "$lock_file" ]]; then
        llama_err "未指定锁文件路径"
        return 1
    fi

    # flock 缺失时 flock -n 返回 127，会被误判为"锁被占用"——提前明确诊断
    if ! command -v flock &>/dev/null; then
        llama_err "缺少 flock 命令（通常由 util-linux 包提供），无法进行文件锁检查"
        return 1
    fi

    # 确保锁文件目录存在
    local lock_dir
    lock_dir=$(dirname "$lock_file")
    if [[ ! -d "$lock_dir" ]]; then
        if ! mkdir -p "$lock_dir" 2>/dev/null; then
            llama_err "无法创建锁目录: ${lock_dir}"
            return 1
        fi
    fi

    local grab_rc=0
    _lock_grab "$lock_file" || grab_rc=$?
    case "$grab_rc" in
        0) return 0 ;;
        2) return 1 ;;  # 打开/写入失败，_lock_grab 已输出明确错误
    esac

    # 锁被占用 — 从文件读取 PID 用于诊断
    local holder_pid
    holder_pid=$(cat "$lock_file" 2>/dev/null || true)
    if [[ -z "$holder_pid" ]]; then
        # 持有者在获得 flock 后、写入 PID 前存在极窄窗口；
        # 短暂重读一次，避免把正常锁竞争误诊为残留锁
        sleep 0.1
        holder_pid=$(cat "$lock_file" 2>/dev/null || true)
    fi
    local holder_cmd
    if [[ -n "$holder_pid" ]] && kill -0 "$holder_pid" 2>/dev/null; then
        holder_cmd=$(ps -p "$holder_pid" -o comm= 2>/dev/null || echo "未知")
        llama_err "另一个进程正在运行 (PID: ${holder_pid}, 命令: ${holder_cmd})，请等待其完成"
        return 1
    fi
    _recover_stale_lock "$lock_file"
}

# Usage: llama_acquire_lock_wait <timeout_sec> [lock_file]
# 阻塞等待版锁获取（flock -w <timeout_sec>）：持锁者为已知将在超时内退出的
# 子进程时使用——如 update.sh 中断回滚前等待 build.sh 释放（SIGINT 同步
# 送达前台进程组，build.sh 的 trap 清理构建目录后即退出；删除 GB 级构建
# 目录在慢盘上可达分钟级）。成功返回 0（设置 LOCK_FD），超时/打开失败
# 返回 1（已输出错误）。
# 与 llama_acquire_lock 的差异：不做"持有者 PID 已死"的残留锁诊断——等待
# 语义下由超时统一兜底（持有者进程退出后 flock 内核锁自动释放，无需恢复
# 路径；文件内残留的旧 PID 会被下方的截断写覆盖）。
llama_acquire_lock_wait() {
    local timeout_sec="$1"
    local lock_file="${2:-${LOCK_FILE:-}}"
    if [[ -z "$lock_file" ]]; then
        llama_err "未指定锁文件路径"
        return 1
    fi
    if ! command -v flock &>/dev/null; then
        llama_err "缺少 flock 命令（通常由 util-linux 包提供），无法进行文件锁检查"
        return 1
    fi
    local lock_dir
    lock_dir=$(dirname "$lock_file")
    if [[ ! -d "$lock_dir" ]]; then
        if ! mkdir -p "$lock_dir" 2>/dev/null; then
            llama_err "无法创建锁目录: ${lock_dir}"
            return 1
        fi
    fi
    # symlink 拒绝/PID 写入由 _lock_grab 统一处理（与非阻塞路径同款契约）
    if _lock_grab "$lock_file" "$timeout_sec"; then
        return 0
    fi
    llama_err "等待锁超时（${timeout_sec}s）或锁文件不可用: ${lock_file}"
    return 1
}

# Usage: llama_release_lock
# 关闭锁文件描述符
llama_release_lock() {
    if [[ -n "${LOCK_FD:-}" ]]; then
        # bash 关闭已关闭的 fd 静默返回 0，无需错误屏蔽；
        # 绝不能加 2>/dev/null——无命令 exec 的重定向会永久改变当前
        # shell 的 stderr（实测吞掉 llama_safe_exit 之前的全部错误输出）
        exec {LOCK_FD}>&-
        unset LOCK_FD
    fi
    # 锁文件不可删除 — flock 基于 inode 而非文件名操作。
    # 当另一个进程正在等待时删除文件，会导致其锁定已删除的 inode。
}

# --- 磁盘空间检查 --------------------------------------------
# Usage: llama_check_disk_space <path> [min_gb]
# 空间充足返回 0，不足返回 1
llama_check_disk_space() {
    local path="$1"
    local min_gb="${2:-${MIN_FREE_DISK_GB:-10}}"

    if [[ ! -d "$path" ]]; then
        llama_warn "无法检查磁盘空间：路径不存在 $path"
        return 0  # 不阻塞，仅警告
    fi

    local available_kb
    # || true：df 在某些文件系统（FUSE/损坏挂载）下失败时，pipefail 使管线返回非零，
    # 在 set -e 下会中止脚本。本函数契约是"不阻塞"（仅警告），故显式忽略退出码，
    # 交由下方 -z 检查处理空输出。
    # -k 强制 1K 块：POSIXLY_CORRECT=1 时裸 -P 退化为 512 字节块（POSIX 语义的
    # 默认块大小），可用量被高估 2×（实测）——fail-open 方向，会把磁盘不足
    # 误判为充足。
    available_kb=$(LC_ALL=C df -Pk "$path" 2>/dev/null | awk 'NR==2 {print $4}') || true
    if [[ -z "$available_kb" ]]; then
        llama_warn "无法获取磁盘空间信息"
        return 0
    fi
    # 某些文件系统（FUSE/overlay/损坏挂载）df 成功但第 4 列非数字（如 "-"）：
    # 算术展开在 set -e/-u 下会中止脚本，绕过本函数"不阻塞"契约
    if [[ ! "$available_kb" =~ ^[0-9]+$ ]]; then
        llama_warn "无法解析磁盘可用空间: ${available_kb}"
        return 0
    fi

    local available_gb=$((available_kb / 1024 / 1024))
    llama_detail "磁盘可用空间: ${available_gb}GB (要求: ${min_gb}GB)"

    if ((available_gb < min_gb)); then
        llama_err "磁盘空间不足: 可用 ${available_gb}GB, 需要至少 ${min_gb}GB"
        return 1
    fi

    llama_ok "磁盘空间检查通过"
    return 0
}

# --- 信号陷阱管理 --------------------------------------------
# 入口脚本统一处理的终止信号：SIGINT（Ctrl-C，退出码 130）、SIGTERM（kill/监管器，
# 143）、SIGHUP（终端关闭/SSH 断线，129）。SIGHUP 必须在列：关闭终端窗口或断线是
# 长时构建最常见的中断方式，按默认处置脚本会直接死亡——未完成构建不清理、源码不回滚。
# Usage: llama_setup_trap <cleanup_command>
# 注册 SIGINT/SIGTERM/SIGHUP 处理函数
llama_setup_trap() {
    local cleanup_cmd="$1"
    if [[ -z "$cleanup_cmd" ]]; then
        return 1
    fi
    # shellcheck disable=SC2064  # 有意为之：在定义时展开 $cleanup_cmd，而非信号触发时
    trap "$cleanup_cmd" SIGINT SIGTERM SIGHUP
}

# Usage: llama_cleanup_trap
# 将信号处理函数重置为默认值
llama_cleanup_trap() {
    trap - SIGINT SIGTERM SIGHUP
}

# --- 长时子进程（可被信号及时打断）-----------------------------
# bash 对前台命令期间到达的 trapped 信号，要等该命令结束才执行 handler：只发给脚本
# 自身 PID 的 SIGTERM/SIGINT（kill <pid>、只信号主进程的监管器）既到不了子进程，
# 清理/回滚也要等 30-60 分钟的构建自然结束才触发（已实证）。后台启动 + wait 后，
# wait 可被 trapped 信号即时打断，handler 经 _llama_stop_child 转发并回收子进程。
_llama_setsid_bin="$(command -v setsid 2>/dev/null || true)"
readonly _LLAMA_SETSID_BIN="${_llama_setsid_bin}"
unset _llama_setsid_bin

# Usage: _llama_spawn_long <pid_out_var> <command> [args...]
# 后台启动外部命令 <command>（stdout/stderr 仍直连调用者，输出流式可见），pid 经
# printf -v 写入 <pid_out_var>（调用点须先 local 声明，动态作用域下才会写进局部变量）。
# setsid 可用且脚本未开启作业控制时经 setsid 启动：子进程成为新会话/进程组首进程
# （非组长进程上 setsid 原地 exec，pid 不变），信号 trap 可按进程组整体转发
# （cmake → ninja → 编译器）；否则裸后台启动，只能终止直接子进程。
# <command> 须是外部命令——setsid 无法 exec shell 函数。
# 误用（缺失/非法变量名、保留前缀 _sl_）返回 2。
_llama_spawn_long() {
    local _sl_pid_var="${1:-}"
    shift
    if ! _llama_validate_out_var "$_sl_pid_var" "_sl_"; then
        llama_err "_llama_spawn_long: 无效或保留的输出变量名: ${_sl_pid_var:-<空>}"
        return 2
    fi
    printf -v "$_sl_pid_var" '%s' ""
    if [[ $- != *m* && -n "${_LLAMA_SETSID_BIN:-}" && -x "$_LLAMA_SETSID_BIN" ]]; then
        "$_LLAMA_SETSID_BIN" "$@" &
    else
        "$@" &
    fi
    printf -v "$_sl_pid_var" '%s' "$!"
}

# Usage: _llama_stop_child <pid> <exit_code>
# 停止并回收 _llama_spawn_long 启动的子进程：<exit_code> 为 130 时转发 SIGINT
# （Ctrl-C 语义），否则转发 SIGTERM。先按进程组转发，失败（未经 setsid 启动）时
# 退化为仅终止直接子进程；随后 wait 回收，保证调用方后续的清理不会与仍在写盘的
# 子进程并发。<pid> 为空时无操作。恒返回 0。
_llama_stop_child() {
    local pid="${1:-}"
    local exit_code="${2:-143}"
    local sig=TERM
    if [[ "$exit_code" -eq 130 ]]; then
        sig=INT
    fi
    [[ -n "$pid" ]] || return 0
    kill -s "$sig" -- "-${pid}" 2>/dev/null || kill -s "$sig" -- "${pid}" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 0
}

# --- 网络上下文包装 ------------------------------------------
# Usage: llama_with_network_context <description> <command> [args...]
# 在网络错误上下文中运行命令
llama_with_network_context() {
    local desc="$1"
    shift
    if "$@"; then
        return 0
    else
        local exit_code=$?
        llama_err "${desc} 失败 (退出码: ${exit_code})"
        llama_detail "请检查网络连接和远程仓库状态"
        return "$exit_code"
    fi
}

# --- Git 辅助 ------------------------------------------------
# Usage: llama_is_full_commit_sha <string>
# 参数为完整 40 字符十六进制 commit SHA 时返回 0，否则返回 1。
llama_is_full_commit_sha() { [[ "$1" =~ ^[a-fA-F0-9]{40}$ ]]; }

# Usage: llama_is_commit_sha <string>
# 参数为 7-40 位十六进制（短/完整 commit SHA）时返回 0，否则返回 1。
# update.sh 的用户目标版本接受同一形态（refs/tags 解析在前，
# 同名纯 hex tag 优先按 tag 处理）——版本对比与 checkout 两处共用此规则，
# 避免各自维护正则而漂移。
llama_is_commit_sha() { [[ "$1" =~ ^[a-fA-F0-9]{7,40}$ ]]; }

# Usage: llama_check_build_health
# 检查当前构建是否完整且与当前源码 commit 匹配。
# 返回 0 = 构建健康，1 = 构建缺失或过期。
llama_check_build_health() {
    # 前置检查：LLAMA_CPP_SRC 与构建布局常量（BUILD_BIN_DIR/BUILD_STAMP）均由
    # config.sh 统一定义——与 build.sh/update.sh 的「无回退，直接引用」协议一致，
    # 未 source config.sh 时 fail-closed 按不健康处理（影子布局副本会随
    # config.sh 默认值漂移而静默看错目录，且不经 BUILD_DIR 覆盖派生）
    if [[ -z "${LLAMA_CPP_SRC:-}" || -z "${BUILD_BIN_DIR:-}" || -z "${BUILD_STAMP:-}" ]]; then
        return 1
    fi
    local bin_dir="$BUILD_BIN_DIR"
    if [[ ! -d "$bin_dir" ]]; then
        return 1
    fi
    # 检查关键二进制文件是否存在且可执行
    local binary
    for binary in "${REQUIRED_BINARIES[@]}"; do
        if [[ ! -x "${bin_dir}/${binary}" ]]; then
            return 1
        fi
    done
    # 检查构建标记文件是否存在且与当前源码 commit 匹配
    local build_stamp="$BUILD_STAMP"
    local current_head
    current_head=$(git -C "$LLAMA_CPP_SRC" rev-parse HEAD 2>/dev/null || echo "")
    # git 不可用（缺失/dubious ownership/.git 损坏）时无法判定：
    # 空串与 git 失败时留下的空 stamp 文件相等会造成"健康"误判，必须按不健康处理
    [[ -z "$current_head" ]] && return 1
    if [[ -f "$build_stamp" ]]; then
        local stamped_head
        stamped_head=$(cat "$build_stamp" 2>/dev/null || echo "")
        if [[ "$stamped_head" == "$current_head" ]]; then
            return 0
        fi
    fi
    # 无标记文件或不匹配意味着构建目录可能来自不同版本
    return 1
}

# --- 跨平台文件大小 ------------------------------------------
# Usage: llama_file_size <path>
# 返回文件大小（字节数），出错时返回空字符串
llama_file_size() {
    local path="$1"
    if [[ ! -f "$path" ]]; then
        return 1
    fi
    # 优先使用 GNU stat，然后回退到 BSD stat
    local size
    size=$(stat -c %s "$path" 2>/dev/null) || \
    size=$(stat -f%z "$path" 2>/dev/null) || \
    size=""
    echo "$size"
}

# --- 可读文件大小 --------------------------------------------
# llama_human_size 的字节常量
readonly _LLAMA_BYTES_KIB=1024
readonly _LLAMA_BYTES_MIB=1048576
readonly _LLAMA_BYTES_GIB=1073741824
# Usage: llama_human_size <bytes>
# 将字节数转换为人类可读格式（KiB/MiB/GiB）
llama_human_size() {
    local bytes="$1"
    if ((bytes >= _LLAMA_BYTES_GIB)); then
        local gb=$((bytes / _LLAMA_BYTES_GIB))
        local frac=$(( (bytes % _LLAMA_BYTES_GIB) * 100 / _LLAMA_BYTES_GIB ))
        printf '%d.%02dGiB\n' "$gb" "$frac"
    elif ((bytes >= _LLAMA_BYTES_MIB)); then
        echo "$((bytes / _LLAMA_BYTES_MIB))MiB"
    elif ((bytes >= _LLAMA_BYTES_KIB)); then
        echo "$((bytes / _LLAMA_BYTES_KIB))KiB"
    else
        echo "${bytes}B"
    fi
}

# --- 退出辅助 ------------------------------------------------
# Usage: llama_die [message] [exit_code]
llama_die() {
    local msg="${1:-}"
    local code="${2:-1}"
    if [[ -n "$msg" ]]; then
        llama_err "$msg"
    fi
    llama_safe_exit "$code"
}

# out-param（printf -v 写回）接口的保留变量名单：覆写这些变量会破坏
# shell 自身行为（PATH 被改写后全部外部命令 lookup 失败——已实证）或
# 直接报错（UID/SHELLOPTS 等 readonly）。llama_run_silent 与 _parse_args
# 等 out-param 接口在形态校验之外必须过此名单。
# 尾部同时列入本项目跨模块可变状态（AGENTS.md 记录的例外清单）：覆写
# LOCK_FD 会使真锁 fd 泄漏（锁持有至进程退出）、llama_release_lock 误关
# stdin；覆写构建事务哨兵会使失败构建的清理条件被结构性短路。
# declare -ar 是 Bash 中声明只读数组的唯一方式（readonly 无法作用于数组）
declare -ar _LLAMA_OUT_VAR_DENY=(
    PATH IFS HOME PWD OLDPWD SHELL TERM LANG LC_ALL LC_CTYPE PS1 PS2
    BASH_SOURCE FUNCNAME BASHPID BASHOPTS SHELLOPTS
    UID EUID PPID GROUPS RANDOM SECONDS LINENO DIRSTACK PIPESTATUS
    LOCK_FD incremental _CLEANUP_DONE _BUILD_TOUCHED _BUILD_COMMITTED
    _interrupt_handling
)
# Usage: llama_out_var_denylisted <name>
# <name> 在 out-param 保留名单（_LLAMA_OUT_VAR_DENY）中时返回 0，否则返回 1。
llama_out_var_denylisted() {
    local name="$1" denied
    for denied in "${_LLAMA_OUT_VAR_DENY[@]}"; do
        [[ "$name" == "$denied" ]] && return 0
    done
    return 1
}

# Usage: _llama_validate_out_var <name> <reserved_prefix>
# out-param 接口的结果变量名统一校验（C1 防呆模式的单一实现点）：
# 合法标识符、不以 <reserved_prefix> 开头、不在 _LLAMA_OUT_VAR_DENY 名单。
# llama_run_silent 与 update.sh 的 _parse_args 共用；报错文案留在各调用点。
_llama_validate_out_var() {
    local name="$1" prefix="$2"
    [[ "$name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || return 1
    [[ "$name" != "$prefix"* ]] || return 1
    ! llama_out_var_denylisted "$name"
}

# Usage: llama_safe_exit [exit_code]
# 统一退出漏斗：解除信号 trap、释放文件锁、并清理 llama_run_silent 遗留的
# 捕获临时文件（信号路径经此处退出时，llama_run_silent 自身的 rm -f 不可达）。
llama_safe_exit() {
    local code="${1:-0}"
    llama_cleanup_trap
    llama_release_lock
    if [[ -n "${_LLAMA_RUN_SILENT_TMP:-}" ]]; then
        rm -f -- "${_LLAMA_RUN_SILENT_TMP}"
        unset _LLAMA_RUN_SILENT_TMP
    fi
    exit "$code"
}

# Usage: llama_return_or_exit <exit_code>
llama_return_or_exit() {
    local code="$1"
    # BASH_SOURCE[1] 是调用者所在文件：与 $0 相同 → 脚本上下文（exit）；
    # 不同（调用者正被 source）→ source 上下文（return）。
    # 原实现靠"函数体内 return 失败回退 exit"检测上下文——但函数体内
    # return 永远合法，该回退是死代码，脚本退出码实际依赖"它是文件最后
    # 一条命令"这一巧合（末尾追加任何语句都会把失败退出码覆盖为 0）。
    if [[ "${BASH_SOURCE[1]}" == "$0" ]]; then
        exit "$code"
    fi
    return "$code"
}

# --- 初始化/引用/帮助辅助 ------------------------------------
# SCRIPT_DIR 由各入口脚本在 source common.sh 之前内联解析（见 build.sh /
# update.sh 顶部）；run_env.sh 刻意不设置 SCRIPT_DIR——source 场景下赋值
# 会覆写父 shell 的同名变量（dotfiles 常用名）。它对 config.sh 的少量需求
# （版本号、conda 环境名默认值）一律经子 shell 读取，不向父 shell 引入脚本级变量。

# 帮助文本标签遵循文件顶部定义的语言策略。

# Usage: llama_show_help <script_name> <description> [options] [examples]
# 向 stdout 输出格式化帮助文本，包含用法、描述、选项和示例节。
llama_show_help() {
    local script_name="$1"
    local description="$2"
    local options="${3:-}"
    local examples="${4:-}"
    cat <<EOF
用法: ${script_name} [选项]

描述:
  ${description}
EOF
    if [[ -n "$options" ]]; then
        echo
        echo "选项:"
        echo "$options"
    fi
    if [[ -n "$examples" ]]; then
        echo
        echo "示例:"
        echo "$examples"
    fi
}

# Usage: llama_show_version
# 向 stdout 输出版本字符串。
llama_show_version() {
    echo "llama.cpp_helper ${LLAMA_HELPER_VERSION:-unknown}"
}

# 注：llama_save_colors / llama_restore_colors 已移至文件顶部颜色区定义
# （颜色赋值之前），以便 source 时自动保存调用者原值。

# Usage: llama_print_run_examples <bin_dir>
llama_print_run_examples() {
    local bin_dir="${1:?bin_dir required}"
    local script_dir="${SCRIPT_DIR:-.}"
    echo "运行示例:"
    echo "  source ${script_dir}/run_env.sh"
    echo "  ${bin_dir}/llama-cli -m /path/to/model.gguf -ngl 99 -p \"你好\""
    echo "  ${bin_dir}/llama-server -m /path/to/model.gguf -ngl 99 --port 8080"
}

# Usage: llama_run_silent <rc_var> <command> [args...]
# 在禁用 set -e 的情况下运行命令并捕获输出；退出码经 printf -v 写入 <rc_var>。
# 契约：
#   - 恒返回 0 —— 被包装命令失败不会中止 set -e 的调用者；状态只经 <rc_var> 传递。
#     如何响应失败（die / 回滚 / 忽略）由调用者读取 <rc_var> 决定
#   - <rc_var> 必写（含命令失败与缺命令误用路径），调用者在 set -u 下读取
#     安全；调用点应先 local 声明该变量，使动态作用域下的 printf -v 写入
#     局部变量而非产生全局变量
#   - 命令失败时 warn 并转储捕获输出到 stderr
#   - 被包装命令可以是 shell 函数：调用在 if 豁免上下文中进行（其内部
#     set -e 后的 return 非零不会杀死本 shell），返回后对称恢复 errexit，
#     防止其内部开启的 set -e 泄漏给调用者
#   - 误用（rc_var 缺失/非法、保留前缀 _lrs_、缺少命令）返回 2 —— 程序员错误，
#     与被包装命令的失败是两类，必须大声失败
# 内部局部变量使用 _lrs_ 前缀：动态作用域下同名的函数内 local 会遮蔽调用者
# 变量，printf -v 会写到函数自己的 local 上（调用者永远拿不到值）；保留前缀
# 使碰撞在结构上不可能。
llama_run_silent() {
    local _lrs_rc_var="${1:-}"
    if ! _llama_validate_out_var "$_lrs_rc_var" "_lrs_"; then
        llama_err "llama_run_silent: 无效或保留的输出变量名: ${_lrs_rc_var:-<空>}（_lrs_ 前缀与 shell 关键变量名为实现保留）"
        return 2
    fi
    # 先落默认值：任何后续路径（含缺命令的误用路径）都保证 <rc_var> 必写
    # （set -u 调用者读取安全）；默认非零——命令未运行按失败处理，绝不谎报成功
    printf -v "$_lrs_rc_var" '%s' 1
    shift
    if (($# == 0)); then
        llama_err "llama_run_silent: 缺少命令"
        return 2
    fi

    local _lrs_tmp_out
    _lrs_tmp_out=$(mktemp "${TMPDIR:-/tmp}/llama_run_silent.XXXXXX" 2>/dev/null) || _lrs_tmp_out=""
    # 登记到脚本级变量供 llama_safe_exit 清理：信号路径（trap → llama_safe_exit
    # → exit）不会执行下方 rm -f，临时文件（可能是整份构建日志）会遗留 $TMPDIR。
    # 本项目内无嵌套调用；若将来嵌套，内层先完成会提前 unset（仅影响信号路径清理）。
    _LLAMA_RUN_SILENT_TMP="$_lrs_tmp_out"
    # 与 llama_activate_conda 同理：不能用 prev_opts=$(set +o) 保存/恢复
    # errexit——bash 默认在命令替换子 shell 中重置 errexit（inherit_errexit
    # 默认 off），eval 恢复后会把调用者的 set -e 永久静默关闭（已实证）。
    # $- 在当前 shell 读取，|| / if 等豁免上下文中仍反映真实选项状态。
    local _lrs_restore_e=0
    if [[ $- == *e* ]]; then _lrs_restore_e=1; fi
    set +e
    local _lrs_ret
    if [[ -n "$_lrs_tmp_out" ]]; then
        # if/else 豁免上下文：被包装的若是 shell 函数且内部启用了 set -e，
        # 其 return 非零时裸调用 "$@" 会在返回瞬间杀死整个 shell（rc 未写、
        # 捕获输出未转储、临时文件泄漏——已实证）；作为 if 条件则只是被测状态
        if "$@" >"$_lrs_tmp_out" 2>&1; then
            _lrs_ret=0
        else
            _lrs_ret=$?
        fi
        if [[ "$_lrs_ret" -ne 0 ]]; then
            llama_warn "命令失败 (退出码: ${_lrs_ret})"
            cat "$_lrs_tmp_out" >&2 2>/dev/null || true
        fi
        rm -f "$_lrs_tmp_out"
    else
        if "$@"; then
            _lrs_ret=0
        else
            _lrs_ret=$?
        fi
    fi
    unset _LLAMA_RUN_SILENT_TMP
    # 对称恢复（与 llama_activate_conda 同款）：原本开启的重新开启，原本关闭
    # 的强制关闭——被包装的 shell 函数内部 set -e 后成功返回会把 errexit 泄漏
    # 给调用者，其剩余代码会在不知情的严格模式下运行
    if ((_lrs_restore_e)); then set -e; else set +e; fi
    printf -v "$_lrs_rc_var" '%s' "$_lrs_ret"
    return 0
}
