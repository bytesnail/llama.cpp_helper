#!/bin/bash
# ============================================================
# config.sh — 集中管理共享路径和常量
# Usage: source /path/to/llama.cpp_helper/config.sh
# ============================================================

# 防止直接执行
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "[WARN] 本文件应当被 source，而非直接执行" >&2
    echo "用法: source ${BASH_SOURCE[0]}" >&2
    exit 1
fi

# 防止重复 source
_LLAMA_CONFIG_SOURCED=${_LLAMA_CONFIG_SOURCED:-0}
if [[ "$_LLAMA_CONFIG_SOURCED" -eq 1 ]]; then
    return 0 2>/dev/null || true
fi
_LLAMA_CONFIG_SOURCED=1

# --- 路径 ----------------------------------------------------
# 默认源码目录为本项目同级的 llama.cpp：从 config.sh 自身位置派生并规范化
# 为绝对路径（不写死机器绝对路径，也不依赖调用者 cwd）；可经环境变量
# LLAMA_CPP_SRC 覆盖。
# readlink -f 先解析符号链接：经符号链接 source 本文件时 BASH_SOURCE[0] 是链接所在
# 目录，派生出的默认 LLAMA_CPP_SRC / UI 缓存目录会跟着指到别处
_llama_config_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" >/dev/null && pwd)"
_llama_parent_dir="$(cd "${_llama_config_dir}/.." >/dev/null && pwd)"
LLAMA_CPP_SRC="${LLAMA_CPP_SRC:-${_llama_parent_dir}/llama.cpp}"

# 构建产物布局（写方 build.sh 与读方 common.sh/update.sh 的共享协议，单一定义）
BUILD_DIR="${BUILD_DIR:-${LLAMA_CPP_SRC}/build}"
BUILD_BIN_DIR="${BUILD_BIN_DIR:-${BUILD_DIR}/bin}"
BUILD_STAMP="${BUILD_STAMP:-${BUILD_DIR}/.build-stamp}"

# UI 资产缓存目录：build.sh 按源码 HEAD 键控快照 build/<ui 相对目录> 的
# provisioning 产物（dist.tar.gz / .ui-stamp / dist 解压树），全量清理后
# 预放置回去——llama.cpp 的 UI provisioning 读到匹配 stamp 即完全跳过 HF
# 下载。动机：us.aws.cdn.hf.co（xet CDN）直连劣化是链路常态（见
# system-config docs/network/hfd-aria2c-process-rule-rootcause.md），3.1MB
# 的 dist.tar.gz 单流下载必超时，llama-server 会静默缺失内嵌 Web UI。
# 默认锚定本项目根（从 config.sh 自身位置派生，与 LLAMA_CPP_SRC 布局
# 无关）：生产/PR 环境共用一份（pr_env.sh 注入隔离源码路径也不改变缓存
# 位置）、按源码 HEAD 天然隔离、不随 update.sh 清理 build 目录而丢失。
# ui 相对目录由 build.sh 按源码布局探测（llama.cpp v1.2.0 起为
# ui/apps/chat，旧版本为 tools/ui）。
# 项目内未跟踪目录由 .gitignore 屏蔽（注意 git clean -xfd 仍会删，见 README）。
LLAMA_UI_ASSET_CACHE_DIR="${LLAMA_UI_ASSET_CACHE_DIR:-${_llama_config_dir}/.cache/ui-assets}"
unset _llama_config_dir _llama_parent_dir

# --- 仓库信息 ------------------------------------------------
REPO="ggml-org/llama.cpp"
readonly REPO
# 由 REPO 派生（单一事实来源）：两处字面量各自维护会在迁移 fork/镜像时漂移
REPO_URL="https://github.com/${REPO}"
readonly REPO_URL

# --- 资源限制和路径 ------------------------------------------
MIN_FREE_DISK_GB=10
readonly MIN_FREE_DISK_GB

# host 工具链（gcc/g++ 与 gcc 的 ld/as 等子程序）查找目录：conda 激活后
# env bin 优先于系统 PATH，其中的交叉 binutils（sysroot_linux-64 依赖链带入）
# 裸名 ld/as 会劫持系统 gcc 的链接——conda ld 为 glibc 2.28 sysroot 构建，
# 链接系统 glibc 报 GLIBC_PRIVATE 符号未定义，CMake try_compile 即失败；
# cuda-compiler 依赖链带入的裸名 gcc/g++ 也会劫持编译器选择，导致
# CMake FindBLAS 架构错位找不到系统 OpenBLAS、nvcc host 编译器不一致
LLAMA_HOST_TOOLCHAIN_BIN="${LLAMA_HOST_TOOLCHAIN_BIN:-/usr/bin}"
LOCK_FILE="${LOCK_FILE:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/llama_cpp_helper-${UID}.lock}"
readonly LOCK_FILE
# build.sh 取锁失败（另一进程正在构建）的专属退出码：update.sh 据此把"锁被占用"
# 与真实构建失败区分开——后者才回滚源码。锁在 update.sh 释放与子进程 build.sh 取锁
# 之间交接，交接窗口内抢到锁的进程正在同一棵（已切换到目标版本的）源码树上工作，
# 此时的回滚会把它脚下的源码切走（曾与构建失败同用退出码 1，无法区分）
readonly LLAMA_EXIT_LOCK_BUSY=3

# --- 构建配置（可通过环境变量覆盖） ---------------------------
CMAKE_BUILD_TYPE="${CMAKE_BUILD_TYPE:-Release}"
CMAKE_CUDA_ARCHITECTURES="${CMAKE_CUDA_ARCHITECTURES:-75}"
# 本旋钮用 ${VAR-default} 而非 ${VAR:-default}：空值是有意义的覆盖（"不附加任何
# nvcc 标志"），:- 会把显式置空静默换回默认值；其余旋钮（ON/OFF、版本号）空值无意义，仍用 :-
CMAKE_CUDA_FLAGS="${CMAKE_CUDA_FLAGS---threads=0}" # NVCC 并行编译线程数（0=自动检测所有核心）
GGML_CUDA="${GGML_CUDA:-ON}"
# 注：GGML_CUDA_PEER_MAX_BATCH_SIZE 已移除——llama.cpp v0.3.0 的 CUDA 后端
# 不再消费该选项（上游 #24216/#19378 重构中移除，仅 SYCL 侧还有同名），
# 透传为无效参数；如上游恢复使用，经环境变量设置即可（CMake cache STRING）
# FlashAttention CUDA 内核（编译期开关，默认 ON）：GPU/混合部署的长上下文必需，
# 关闭后注意力走非 FA 回退路径，显存占用与计算量显著上升
GGML_CUDA_FA="${GGML_CUDA_FA:-ON}"
# FlashAttention 编译的 K/V 缓存类型组合：all 编译全部 8×8 受支持组合（含量化
# KV cache），未编译组合运行时回退 f16-f16 慢路径并告警。v1.2.0 起布尔选项
# GGML_CUDA_FA_ALL_QUANTS 已弃用，等价写法为本项 = all
GGML_CUDA_FA_QUANTS="${GGML_CUDA_FA_QUANTS:-all}"
# CUDA graphs（编译期开关，默认 ON）：捕获并重放 GPU 计算图，降低逐 token 的
# 内核发射开销。上游 llama.cpp 自 #9465 起默认 ON；要求 Volta+（本机 sm_75
# 满足），不兼容节点（如需同步的 MUL_MAT_ID）运行时自动回退逐节点执行
GGML_CUDA_GRAPHS="${GGML_CUDA_GRAPHS:-ON}"
# NCCL（多 GPU 集合通信，默认 ON）：tensor 分片模式的跨卡归约依赖；conda 环境
# 提供 NCCL，缺失时 CMake 仅告警并降级（layer 默认模式不依赖 NCCL）
GGML_CUDA_NCCL="${GGML_CUDA_NCCL:-ON}"
GGML_NATIVE="${GGML_NATIVE:-ON}"
GGML_BLAS="${GGML_BLAS:-ON}"
GGML_BLAS_VENDOR="${GGML_BLAS_VENDOR:-OpenBLAS}"
# CPU 后端性能三项（显式钉住上游默认 ON，防上游默认漂移导致纯 CPU/混合部署退化）：
GGML_OPENMP="${GGML_OPENMP:-ON}"           # CPU 后端 OpenMP 多线程
GGML_CPU_REPACK="${GGML_CPU_REPACK:-ON}"   # 量化权重（Q4_0/Q4_K/Q8_0 等）运行期重排为 SIMD 优化布局
GGML_LLAMAFILE="${GGML_LLAMAFILE:-ON}"     # llamafile CPU 矩阵内核（加速 CPU 推理）
LLAMA_BUILD_TESTS="${LLAMA_BUILD_TESTS:-OFF}" # 是否构建 llama.cpp 自身测试（节省编译时间默认 OFF）

# 构建旋钮表：build.sh 按此表循环生成 cmake -D 透传参数（单一事实来源）。
# 新增构建旋钮 = 在上方定义变量（${VAR:-default}）+ 在此表登记名字，build.sh 无需改动；
# 表内名字与本节变量定义的同步由 test_smoke.bats 钉住。
# declare -ar 是 Bash 中声明只读数组的唯一方式（readonly 无法作用于数组）
declare -ar LLAMA_CMAKE_KNOBS=(
    CMAKE_BUILD_TYPE
    CMAKE_CUDA_ARCHITECTURES
    CMAKE_CUDA_FLAGS
    GGML_CUDA
    GGML_CUDA_FA
    GGML_CUDA_FA_QUANTS
    GGML_CUDA_GRAPHS
    GGML_CUDA_NCCL
    GGML_NATIVE
    GGML_BLAS
    GGML_BLAS_VENDOR
    GGML_OPENMP
    GGML_CPU_REPACK
    GGML_LLAMAFILE
    LLAMA_BUILD_TESTS
)

# --- conda 配置 ----------------------------------------------
CONDA_AUTO_ACTIVATE="${CONDA_AUTO_ACTIVATE:-1}"     # 0=跳过, 1=自动激活
CONDA_ENV_NAME="${CONDA_ENV_NAME:-llama.cpp}"        # 要激活的 conda 环境名称（默认为本机构建专用环境，CUDA 工具链所在；权威：已激活其他环境时强制切换；激活失败 build.sh/update.sh 报错中止）

# --- 网络超时配置（可通过环境变量覆盖） -----------------------
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-10}"  # 秒；update.sh HTTP 连接超时
CURL_MAX_TIME="${CURL_MAX_TIME:-30}"                 # 秒；update.sh HTTP 最大请求时间
# git HTTP 低速保护：低于限速持续超时秒数即中止传输（防止网络半挂起时 update.sh 无限期持锁）
GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1000}"  # 字节/秒
GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-15}"      # 秒

# --- 关键二进制文件（用于构建验证和健康检查） -----------------
# declare -ar 是 Bash 中声明只读数组的唯一方式（readonly 无法作用于数组）
declare -ar REQUIRED_BINARIES=("llama-cli" "llama-server")

# --- 版本号 ---------------------------------------------------
LLAMA_HELPER_VERSION="1.2.0"
readonly LLAMA_HELPER_VERSION
