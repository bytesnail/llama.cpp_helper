# llama.cpp_helper — AI 代理开发指南

本文档为本项目的 AI 编码代理（Claude Code、opencode 等）提供统一上下文，面向修改脚本的开发者。`CLAUDE.md` 是指向本文件的软链接，两套工具读取同一份内容。用户文档（快速开始、配置、故障排除）见 [README.md](README.md)。

> 本项目是针对 [llama.cpp](https://github.com/ggml-org/llama.cpp) 的自动化构建与管理 **Bash 脚本工具集**，面向双路 RTX 2080 Ti (NVLink) 工作站调优。**不含 C/C++ 代码**——通过调用 CMake/Ninja/git 等外部工具构建位于本项目同级 `../llama.cpp` 的上游源码（基于 config.sh 位置派生，`LLAMA_CPP_SRC` 可覆盖）。

## 语言策略

**核心原则：以中文为主要语言，仅在必要时使用英文。**

- **中文（默认）**：日志输出、错误消息、帮助文本、CLI 输出、代码注释、项目文档
- **英文（仅在必要时）**：代码引用（函数名/变量名）、文件引用（路径/文件名）、技术术语/专有名词、Git ref、URL

## 开发命令

```bash
make check          # lint + syntax + test 全部（质量门禁，提交前运行）
make lint           # ShellCheck 静态分析（7 个脚本：common/config/build/update/run_env/pr_env + test_helper.bash）
make syntax         # bash -n 语法检查
make test           # bats-core 测试套件（数量随开发增长，`make help` 显示实时计数）

# 运行单个测试文件
bats tests/test_common.bats

# 按名称过滤运行单个用例（-f 对 @test 描述做正则匹配）
bats tests/test_common.bats -f "acquire_lock"
```

构建/更新/运行入口（用户侧）：

```bash
bash build.sh            # 完整重建（清理+配置+编译+验证）
bash build.sh -i         # 增量构建
bash update.sh           # 更新到上游最新构建标签
bash update.sh b3631     # 更新到指定 commit/tag
source run_env.sh        # 加载运行时环境变量（必须 source，直接执行会报错）
```

所有入口脚本均支持 `--help` 和 `--version`。**测试依赖** `shellcheck` 和 `bats-core`（`make` 各目标会自动检测缺失并提示安装）。

## Git 工作流

**个人仓，简易流程：修改直接提交到 `main` 分支**（不使用 feature 分支 + PR）。

- **分支**：日常开发直接在 `main` 上提交，无需新建 feature 分支
- **提交前**：先运行 `make check`（lint + syntax + test 全部通过）再提交
- **提交信息**：遵循 [Conventional Commits](https://www.conventionalcommits.org/) 中文风格——`<type>: <描述>`，描述用中文，代码引用/路径用英文（遵循 [语言策略](#语言策略)）
- **类型前缀**：`feat`（新功能）、`fix`（修复）、`docs`（文档）、`refactor`（重构）、`test`（测试）、`chore`（构建/配置/工具）
- **每个提交聚焦单一变更**，保持历史清晰可追溯

> 示例：`fix: 修复 set -e 中止、构建产物误删与 Bash 4.2 兼容性问题`

## 架构

理解四层 source 链是高效修改的前提：

```
config.sh   (配置层，纯数据)   ─┐
common.sh   (工具层，共享函数) ─┤  被 build.sh / update.sh / pr_env.sh 三个入口 source
                               │
build.sh ──┐                   │
update.sh ─┼── source ─────────┘
pr_env.sh ─┘

run_env.sh ── source ── 仅 common.sh（config.sh 的 readonly 变量会灌入
                        父 shell，版本号经子 shell 提取，见 run_env.sh 注释）
```

每个入口脚本的统一骨架：

```bash
main "$@"                          # 入口函数：参数解析 + 全部业务逻辑
_main_rc=$?
llama_return_or_exit "$_main_rc"   # source 上下文用 return，脚本上下文用 exit
```

入口脚本通过 `_LLAMA_SOURCE_ONLY=1` 支持**测试提取模式**：测试 source 入口脚本时跳过锁获取、trap 注册、`set -euo pipefail` 等副作用，仅加载函数定义供测试调用（`build.sh`、`update.sh` 和 `pr_env.sh` 使用）。

## 模块分层

| 层 | 文件 | 职责 |
|----|------|------|
| 配置层 | `config.sh` | 纯数据：路径、构建常量、构建旋钮表（`LLAMA_CMAKE_KNOBS`）、版本号。用 `${VAR:-default}` 允许环境覆盖 |
| 工具层 | `common.sh` | 所有共享函数：日志、锁、信号、磁盘、GPU 检测、**硬件信息采集**（CPU 拓扑/指令集/内存/GPU/NVLink）、conda 激活、网络、Git 辅助、构建健康检查、文件大小、颜色管理、长时子进程启动/停止（`_llama_spawn_long` / `_llama_stop_child`）、退出辅助 |
| 入口层 | `build.sh`, `update.sh`, `pr_env.sh`, `run_env.sh` | 各自独立的业务逻辑，均以 `main "$@"` 开头，`llama_return_or_exit` 结尾（`run_env.sh` 例外：source-only） |
| 测试层 | `tests/` | 每个源文件对应一个 `test_*.bats`，另有 `test_smoke.bats` 覆盖基础设施检查 |

## 何处查找

| 需求 | 位置 | 备注 |
|------|------|------|
| 修改构建逻辑 | `build.sh` → `main()` | main() 包含参数解析和全部构建逻辑 |
| 修改更新逻辑 | `update.sh` → `_ensure_source_repo()` / `_resolve_target()` / `_update_source()` / `_build_with_rollback()` | 首装克隆 → 决策 → 切换 → 构建 → 回滚链路 |
| 修改 PR 隔离环境 | `pr_env.sh` → `_cmd_create()` / `_cmd_update()` / `_cmd_build()` / `_run_build()` | fetch `refs/pull/<N>/head` → detached checkout → 注入隔离路径调用 `build.sh` |
| 添加新工具函数 | `common.sh` | 遵循 `llama_` 公开 / `_` 私有两级命名 |
| 修改配置默认值 | `config.sh` | 所有变量用 `${VAR:-default}` 模式（`CMAKE_CUDA_FLAGS` 例外：空值有意义，用 `${VAR-default}`） |
| 修改长时子进程的信号处理 | `common.sh` → `_llama_spawn_long` / `_llama_stop_child` | 调用点：`build.sh` → `main()` 步骤 3、`update.sh` → `_build_with_rollback` |
| 添加/删除构建旋钮 | `config.sh` → `LLAMA_CMAKE_KNOBS` | 定义变量 + 登记旋钮表；`build.sh` 循环生成 `-D`，无需改动；同步更新 `tests/test_smoke.bats` 精确清单与 README 构建配置表 |
| 清理 conda 注入的编译标志 | `build.sh` → `_sanitize_compiler_flags_env` | 在 `llama_activate_conda` 之后、CMake 配置之前调用 |
| 修改测试 | `tests/test_<name>.bats` | 每脚本对应一个文件 |
| 测试辅助函数 | `tests/test_helper.bash` | setup/teardown + 共享 fixture |
| ShellCheck 规则调整 | `.shellcheckrc` | 每条 disable 有注释说明原因 |

> **ShellCheck 禁用说明：** `.shellcheckrc` 禁用规则 (SC2034/SC2119/SC2312/SC2317)，其中仅 SC2034 在 0.10.0 触发（已知误报），其余三条保留以供旧版本兼容。

## 命名约定

| 类型 | 模式 | 示例 |
|------|------|------|
| 公开函数 | `llama_<verb>` / `llama_<noun>_<verb>` | `llama_info`, `llama_acquire_lock` |
| 私有函数 | `_<lowercase_snake>` | `_show_help`, `_verify_binary_exists`, `_recover_stale_lock` |
| 全局常量 | `UPPER_SNAKE_CASE` | `REPO`, `MIN_FREE_DISK_GB` |
| 可覆盖变量 | `UPPER_SNAKE_CASE` + `${VAR:-default}` | `LLAMA_CPP_SRC`, `CMAKE_BUILD_TYPE`, `CMAKE_CUDA_ARCHITECTURES` |
| 局部变量 | `lowercase_snake_case` | `local exit_code=$?` |
| Source 守卫 | `_LLAMA_<NAME>_SOURCED` | `_LLAMA_COMMON_SOURCED` |
| 脚本文件 | `lowercase.sh` | `build.sh`, `common.sh` |

`LOCK_FD` 是主要的跨模块可变状态例外：由 `common.sh` 函数设置和读取，多处访问（含各脚本和测试 teardown），保留 `UPPER_SNAKE_CASE` 以突出其跨模块可见性。

其他跨模块变量例外：
- `incremental`、`_CLEANUP_DONE`、`_BUILD_TOUCHED` 和 `_BUILD_COMMITTED`：`build.sh` 中的 script-level 可变状态，供 trap handler 访问。其中 `_BUILD_COMMITTED` 在构建成功后置位，使 `_cleanup_on_exit` 的删除条件结构性短路（不依赖 EXIT trap 上 `$?==0` 这一非保证），保护已提交构建不被信号路径误删。
- `_LLAMA_SOURCE_ONLY`：由测试设置，供 `build.sh`、`update.sh` 和 `pr_env.sh` 读取以跳过副作用。
- `_LLAMA_RUN_SILENT_TMP`：登记当前临时文件的路径，`llama_safe_exit` 统一退出漏斗据此清理——信号路径（trap → `llama_safe_exit` → exit）不会执行登记方自身的 `rm -f`，缺该登记会把整份构建日志遗留在 `$TMPDIR`。登记方：`llama_run_silent`（捕获文件）；`update.sh` 的 `_resolve_target`（release 查询的 JSON 临时文件——必须在父 shell 创建并登记，经参数交给在命令替换子 shell 里运行的 curl adapter，子 shell 内的登记对父 shell 的退出漏斗不可见）。
- `pr_env.sh` 的 4 个脚本级状态（`pr_command`、`pr_number`、`pr_src`、`pr_incremental`）：`_parse_args` 写入，`_cmd_*` / `_require_*` / `_run_build` / `main` 经动态作用域读取。
- `update.sh` 的 `_interrupt_handling`：`_cleanup_on_interrupt` 的重入守卫，供 trap handler 访问；`run_env.sh` 的 `_llama_run_env_rc`：source 期间的返回码暂存，收尾函数内 unset。
- `build.sh` 的 `main()` 与 `update.sh` 的 `_build_with_rollback()` 各有一个**局部**变量 `_long_child_pid`（长时子进程 pid）：信号只会打断该函数执行期间的 `wait`，trap handler 经动态作用域读取，函数返回即消失。
- `update.sh` 的更新会话状态 7 个脚本级全局（`current_commit`、`current_tag`、`current_branch`、`release_tag`、`release_date`、`need_source_update`、`skip_update`）：写入面已收敛为 3 个具名入口——`_session_capture_current`（从 git 捕获更新前状态）、`_session_set_target`（记录目标版本）、`_resolve_target`（更新决策，两态显式写保证可重入）；跨函数读取的性质不变，故仍用 `lowercase_snake_case` 脚本级变量。短 SHA 由 `_short_sha` 现算（derive-don't-store，原 `current_short`/`release_short` 已消除），其余函数间数据经参数/返回值传递（`target_version` 是 `main` 局部，经 `_parse_args` out-param 与 `_resolve_target` 参数传递；release 查询经 `_fetch_latest_release` seam 返回 TAB 行）。写入面不变量由 `tests/test_smoke.bats` 三个契约测试钉住（顶格赋值清单、已消除名字消失、函数体外无会话全局赋值）。

## 日志规范

6 级彩色日志（定义于 `common.sh`），仅在终端时着色（`[[ -t 1 ]]` 检测）：

| 函数 | 标签 | 颜色 | 输出 |
|------|------|------|------|
| `llama_info` | `[INFO]` | 青色 | stdout |
| `llama_ok` | `[OK]` | 绿色 | stdout |
| `llama_warn` | `[WARN]` | 黄色 | stdout |
| `llama_err` | `[ERROR]` | 红色 | **stderr** |
| `llama_step` | `=== text ===` | 粗体 | stdout |
| `llama_detail` | `  →` | 蓝色 | stdout |

例外：stdout 承载数据契约的函数在调用点以 `>&2` 把 `llama_warn` 改道到 stderr——`llama_get_gpu_count`（stdout 是数量）与 `_fetch_latest_release` 的 gh 回退告警（stdout 是 TAB 行）。

## 错误处理模式

- **严格模式**：直接执行脚本（`build.sh`, `update.sh`, `pr_env.sh`）必须 `set -euo pipefail`
- **source 脚本**：`common.sh` 条件启用严格模式；`run_env.sh` 不启用（防止杀死父 shell）
- **防重复 source**：`_LLAMA_*_SOURCED` 守卫，二次 source 时 `return 0`（例外：`run_env.sh` 不设守卫——它是可重复执行的命令，每次执行末尾卸载自身定义；守卫会让同一 shell 的第二次 `source run_env.sh ...` 静默 no-op。其颜色在每次 source 后经 `llama_load_colors` 重载，保存槽待恢复时只重定义、不覆盖调用者原值）
- **防直接执行**：`run_env.sh`、`config.sh` 检测 `BASH_SOURCE[0] == $0` 并报错
- **退出路径**：`llama_return_or_exit` — 用 `BASH_SOURCE[1] == $0` 判断上下文：脚本上下文 `exit`，source 上下文 `return`（函数体内 `return` 永远合法，不能靠 return 失败检测）
- **信号处理**：`llama_setup_trap <cmd>` 注册 SIGINT/SIGTERM/SIGHUP；`llama_cleanup_trap` 重置。入口脚本按信号分别注册并显式传入退出码（SIGINT 130、SIGTERM 143、SIGHUP 129——终端关闭/SSH 断线）：信号在 builtin 间隙到达时 `$?` 可能为 0，会跳过清理并以 0 退出（下游误判构建成功）
- **长时子进程必须可被信号及时打断**：bash 对前台命令期间到达的 trapped 信号，要等该命令结束才执行 handler——只发给脚本自身 PID 的 SIGTERM/SIGINT（`kill <pid>`、只信号主进程的监管器）到不了子进程，清理/回滚要等 30-60 分钟的构建自然结束才触发。编译与 `bash build.sh` 一律经 `_llama_spawn_long` 后台启动 + `wait`（输出仍直连终端、退出码原样返回），trap handler 经 `_llama_stop_child` 按进程组停止子进程后再清理/回滚
- **清理/回滚期间屏蔽终止信号并加重入守卫**：trap 保持武装时再次到达的信号会在当前前台命令结束后就地重入 handler（bash 5.2 实测）；`_cleanup_on_exit` 以 `_CLEANUP_DONE`、`_cleanup_on_interrupt` 以 `_interrupt_handling` 让嵌套调用直接返回，并在清理/回滚前 `trap '' SIGINT SIGTERM SIGHUP`，保证安全路径完整执行（`llama_safe_exit` 末尾仍会重置 trap）
- **build.sh 覆盖 `llama_die`**：失败退出直接走 `_cleanup_on_exit`，`rm -rf "$BUILD_DIR"` 在持锁状态下执行后才放锁（通用实现经 `llama_safe_exit` 先放锁再 exit，EXIT trap 的删除在无锁状态下进行）
- **取锁失败的专属退出码**：`LLAMA_EXIT_LOCK_BUSY`（config.sh，值为 3）——`build.sh` 取不到锁以 3 退出，`update.sh` 据此只报“另一进程正在构建”并退出、不回滚（持锁进程正在已切换到目标版本的源码树上工作）
- **命令包装**：`llama_run_silent <rc_var> <cmd...>` 临时禁用 `set -e` 运行命令并捕获输出——**恒返回 0**，退出码经 `printf -v` 写入 `<rc_var>`（必写，`set -u` 下读取安全）；调用点先 `local` 声明该变量（动态作用域下 `printf -v` 才会写入局部变量），再读取它决定失败响应（die/回滚）。误用（缺/非法变量名、保留前缀 `_lrs_`、缺命令）返回 2 大声失败——与被包装命令的失败是两类。适用边界：仅短命令（秒级，如 CMake 配置）——长时命令（ninja 编译、build.sh 子进程）必须直跑流式输出（`cmd || rc=$?` 捕获退出码），静默包装会使数十分钟构建期间控制台零输出（曾实证 update.sh 的成功运行不含 build.sh 任何一行输出）
- **保存/恢复 errexit 必须用 `$-`**：绝不能用 `prev_opts=$(set +o)` 保存 shell 选项——bash 默认在命令替换子 shell 中重置 errexit（`shopt inherit_errexit` 默认 off），捕获到的恒为 `set +o errexit`，`eval` 恢复后会把调用者的 `set -e` 永久静默关闭。正确写法：`if [[ $- == *e* ]]; then restore_e=1; fi`（`$-` 在当前 shell 读取，`||`/`if` 豁免上下文中仍正确）。参考 `llama_run_silent`、`llama_activate_conda`
- **conda 环境选择**：`llama_activate_conda` 中 `CONDA_ENV_NAME` 恒为权威——当前激活其他环境时强制切换；已定位 conda 但激活失败返回 1（`build.sh`/`update.sh` 的裸调用在 `set -e` 下中止；`run_env.sh` 打印错误后继续，不杀父 shell）；找不到 conda 安装才软跳过。判断"已在目标环境"必须用 `CONDA_DEFAULT_ENV`——base 的 `CONDA_PREFIX` 是安装根，basename 不是 `base`
- **conda 编译标志清理**：conda 激活脚本还会向 `CFLAGS`/`CXXFLAGS` 注入 conda-forge 通用标志（`-march=nocona -mtune=haswell -O2 -fstack-protector-strong`）。`build.sh` 在激活后调用 `_sanitize_compiler_flags_env` 剔除架构/调优/优化级别/栈保护标志（保留 include 路径），否则 `-mtune=haswell` 会压过 `GGML_NATIVE=ON` 的 `-march=native` 调优、`-O2` 仅靠参数顺序被 Release `-O3` 覆盖，且给 CPU 热路径添加栈保护开销。剔除不区分来源（调用者自带的同类标志也会被移除），构建优化统一走 config.sh 旋钮
- **管线赋值防护**：`var=$(cmd | cmd)` 在 `set -euo pipefail` 下，若管线可能返回非零（如 `grep` 无匹配、外部工具缺失），必须加 `|| true`——否则会中止脚本，使文档承诺的优雅降级路径（空串/0/回退）无法到达。参考 `common.sh` 中 `_llama_lscpu_field`、`llama_print_hardware_summary`、`llama_hw_cpu_*` 的实现
- **测试提取模式**：`_LLAMA_SOURCE_ONLY=1` 允许测试 source 入口脚本时跳过锁获取和 trap 注册等副作用

## 反模式（本项目禁止）

1. **绝不直接执行** `config.sh` 或 `run_env.sh` — 它们有 source-only 守卫。`run_env.sh` 只能用 `source run_env.sh`
2. **绝不在 source 脚本中无条件启用** `set -euo pipefail` — 会导致父 shell 退出
3. **绝不删除锁文件** — `flock` 基于 inode，删除会导致等待进程锁住已删除 inode。`llama_release_lock` 只关 FD
4. **绝不在 Python 中嵌入字段名** — 使用 `sys.argv` 传递字段名避免 Python 注入（参考 `_parse_release_json`）。常量字面量不在此列：`_pick_latest_release` 里的 `"sha"` 是 JSON 结构的固定键，不来自外部输入
5. **source 脚本绝不污染父 shell 颜色变量** — 颜色变量名清单（`_LLAMA_COLOR_VARS`）在 `common.sh` 单一定义；`common.sh` 被 source 时先自动 `llama_save_colors` 保存父 shell 原值，`run_env.sh` 退出时由 `llama_restore_colors` 恢复（unset 与空串不做区分，恢复为空串）
6. **绝不启用** `GGML_CUDA_ENABLE_UNIFIED_MEMORY` — 离散 GPU（RTX 2080 Ti）有害。仅集成 GPU 或 OOM 时手动启用
7. **绝不在测试中修改生产环境的 llama.cpp 仓库** — 所有测试操作必须在 `tests/test_helper.bash` 创建的临时目录中进行。`_setup_tmpdir()` 自动创建 `${TEST_TMPDIR}/llama.cpp` 最小 git 仓库并 export `LLAMA_CPP_SRC` 指向它，`teardown` 时自动清理。测试需不同仓库时显式覆盖 `LLAMA_CPP_SRC`，但不得指向默认生产路径（本项目同级 `../llama.cpp`）
8. **绝不写无保护的 `var=$(pipeline)` 赋值**（当管线可能返回非零时）— 在 `set -euo pipefail` 下，`grep` 无匹配、外部工具缺失等场景会使管线返回非零，赋值语句中止脚本。若函数设计了优雅降级（输出空串/0/回退值），必须用 `var=$(... || true)` 保护。参考 `common.sh` 的 `_llama_lscpu_field`、`llama_get_gpu_count`、`llama_hw_mem_total_bytes`、`llama_print_hardware_summary` 和 `run_env.sh` 的 `gpu_count=$(llama_get_gpu_count || true)`
9. **绝不给无命令的 `exec {fd}>&-` 加输出重定向**（如 `2>/dev/null`）— 无命令 `exec` 的重定向会**永久改变当前 shell 的 FD**（实测吞掉后续全部 stderr 输出，含 `llama_safe_exit` 前的错误消息）。bash 关闭已关闭的 fd 静默返回 0，无需屏蔽。参考 `llama_release_lock`、`_lock_grab`、测试 teardown
10. **绝不用 `git checkout <tag名>` 切换版本** — 本地存在同名分支时 git 按歧义规则优先取分支，会静默构建错误 commit。必须先 `git rev-parse --verify --quiet "refs/tags/<tag>^{commit}"` 解析到 SHA 再 checkout SHA（参考 `update.sh` 的 `_update_source`）
11. **绝不在 `update.sh` 中依赖进程 cwd 执行 git** — `update.sh` 不 `cd` 进仓库（无 cwd 环境契约），所有 git 调用必须显式 `git -C "$LLAMA_CPP_SRC"`（含打印给用户的恢复指引）；`[[ -f ".gitmodules" ]]` 这类路径检查同理用绝对路径。`tests/test_smoke.bats` 的契约测试逐行钉住该不变量

## 安全特性

- **首次自动克隆**：`update.sh` 在 `LLAMA_CPP_SRC` 缺失/为空时自动完整克隆（`_ensure_source_repo`）；clone 失败/中断（SIGINT/SIGTERM/SIGHUP 分信号 trap）清理半成品目录恢复"未安装"状态，trap 注册窗口即"目录内无用户数据"不变量；父目录不存在时 die（不自动创建目录树，防错误挂载点）；`git clone` 是 C3 `git -C` 契约的登记豁免（目标不存在时 `-C` 无意义，集中在 `_clone_repo` 一行）
- **文件锁**：`flock` + 动态 FD（`exec {fd}>>`），`build.sh` 和 `update.sh` 互斥，均在参数解析**之后**获取（`--help`/`--version` 不受锁占用影响）；`update.sh` 在调用 `build.sh` 前释放锁以避免死锁，构建失败进入回滚前经 `llama_acquire_lock_wait` 阻塞等待重取（回滚修改源码树，防止与仍在清理退出的 build.sh 子进程或并发进程交错；等待 300s 超时后降级为无锁回滚——安全路径必须执行）
- **构建失败清理**：`build.sh` 通过双重 trap（SIGINT/SIGTERM/SIGHUP 显式退出码 + EXIT）删除未完成构建目录（删除在持锁状态下执行；`-i` 增量构建开始前先使旧 `.build-stamp` 失效，失败的增量构建不会被 `llama_check_build_health` 判为最新）
- **更新失败回滚**：`update.sh` 自动回滚到更新前 commit + 重新构建；回滚失败时不再继续重建（防止谎报"已回滚"），输出详细恢复步骤后中止；纯重建（无更新事务）的构建失败按普通构建失败处理（die + exit 1）——源码从未被触碰，回滚与"更新事务失败"的退出码 2 均为语义误报；中断恢复 trap 在 `_update_source`（首个修改源码库的步骤）注册——只读阶段（前置检查/release 查询）中断即干净退出，不触发对未修改树的回滚；持锁后即以 `_arm_readonly_traps` 注册只读阶段的中断处置（经 `llama_safe_exit` 退出：放锁并清理已登记的 release 查询临时文件，而不是被信号直接杀死）；版本切换先解析 `refs/tags/<tag>` 到 SHA 再 checkout，避免分支/tag 同名歧义；"本地已在该版本"的 tag 名短路经 `ls-remote` 做 commit 级比对（上游重指标签时跟随更新，比对失败降级按名字判定并警告）；用户指定的裸 commit 按 7-40 位 hex 经 `rev-parse` 通用解析（短/完整 SHA），同名纯 hex tag 优先按 tag 处理；中断恢复与构建失败回滚执行前均须持有文件锁（`_cleanup_on_interrupt` 经 `LOCK_FD` 判断本进程持锁状态，构建成功后经 `llama_cleanup_trap` 解除中断恢复 trap，成功事务不可被信号撤销）
- **磁盘空间检查**：构建前验证 ≥10GB 可用（`llama_check_disk_space`）
- **PR 隔离环境**：`pr_env.sh` 在独立目录检出 PR head 并构建，向 `build.sh` 经 `env` 注入 `LLAMA_CPP_SRC` / `BUILD_DIR` / `BUILD_BIN_DIR` / `BUILD_STAMP` / 独立 `LOCK_FILE`（`LOCK_FILE` 是 readonly，命令前缀赋值会被 bash 拒绝）；`create`/`update` 的 PR head 拉取与检出在 PR 锁内执行，调用 `build.sh` 前释放（与 `update.sh` 的锁交接同款）。版本更新**不走 `update.sh`**（release tag 语义会把 PR commit 切走），应使用 `pr_env.sh update <PR号>` 或手动 fetch `refs/pull/<N>/head` 后 `build.sh -i`；PR head 以 detached HEAD 检出，`.build-stamp` 记录实际构建 commit
- **子模块清理**：`update.sh` 自动清理旧版本遗留的子模块目录和 `.git/modules/` 条目（`ls-files --stage` 按 TAB 解析，兼容含空格路径；`core.quotePath=false` 兼容非 ASCII 路径）。三重安全契约：`git ls-files` 失败则白名单构建失败、保守不删除（进程替换吞错曾导致空白名单全删，已实证）；find 不深入当前子模块内部（嵌套子模块豁免）；gitdir 指针必须指向 `.git/modules/`（未跟踪 worktree 指向 `.git/worktrees/`，预检查放行的未跟踪内容不得删除）。清理失败经调用点 `|| true` 容忍，不阻断更新/回滚主流程
- **UI 资产缓存**：`build.sh` 按源码 HEAD 键控把 `build/<ui 相对目录>` 的 provisioning 产物（`dist.tar.gz` / `.ui-stamp` / `dist` 解压树）快照进 `LLAMA_UI_ASSET_CACHE_DIR`（默认本项目根 `.cache/ui-assets`，从 config.sh 自身位置派生、与 `LLAMA_CPP_SRC` 布局无关——pr_env.sh 注入隔离源码路径也不改变缓存位置，生产/PR 环境共用、按 HEAD 天然隔离；目录由 `.gitignore` 屏蔽，但 `git clean -xfd` 仍会删除，删后下次构建需重新过 HF 下载），全量清理后预放置回去——llama.cpp 的 UI provisioning（每次构建重跑的 custom target）读到匹配 stamp 即完全跳过 HF 下载。快照按源码 HEAD 累积，每次成功快照后只保留最新 5 份（`_ui_asset_cache_prune`），其余按 mtime 删除。`ui` 相对目录由 `_ui_asset_rel_dir` 按源码树实际布局探测：llama.cpp v1.2.0 起为 `ui/apps/chat`，旧版本为 `tools/ui`（回滚/PR 环境可能检出旧版本）。动机：`us.aws.cdn.hf.co`（xet CDN）直连劣化是链路常态（见 system-config `docs/network/hfd-aria2c-process-rule-rootcause.md`），`dist.tar.gz` 单流下载易超时/截断，llama-server 会静默缺失内嵌 Web UI。save/restore 对缺失文件静默跳过（恒返回 0，不阻断构建）；`_warn_ui_not_embedded` 在源码带 UI 构建系统但产物缺 stamp 时打 WARN，使该静默降级显式可见

## 注意事项

- **Bash ≥ 4.2 是硬性要求**：项目声明的兼容下限，实际依赖 `declare -A` 关联数组（`run_env.sh` 的 `declare -A`、`update.sh` 的 `local -A`）与 `${var,,}` 等特性（早期依赖的 `[[ -v ]]` 用法已移除）。注：`update.sh` 的 `_cleanup_stale_submodules` 刻意用 `${arr[k]+x}` 而非 `[[ -v arr[k] ]]`，因为后者对关联数组元素需 Bash 4.3+
- **测试范围**：覆盖 CLI 接口（`--help`/`--version`/参数解析）及可离线测试的内部函数（如 `_resolve_target`、`_rollback`、`_parse_release_json`、硬件信息采集、`set -e` 管线防护回归等）。实际构建/更新行为（依赖真实 CUDA 工具链和 llama.cpp 源码的端到端流程）不在测试范围
- **无 CI/CD**：所有质量检查（lint/syntax/test）仅支持本地手动运行
- **临时补丁**：`build.sh` 的 CUDA RPATH 检测（`_detect_cuda_lib_dir` 周围，注释标记 `TODO(upstream)`）是 llama.cpp b8940+ 的临时补丁（CUDA 私有依赖 RPATH 问题），上游修复后应移除
- **`llama_check_disk_space` 不阻塞**：路径不存在时仅警告，不阻止继续
- **测试隔离机制**：`tests/test_helper.bash` 的 `_setup_tmpdir()` 为每个测试创建独立的临时 git 仓库并 export `LLAMA_CPP_SRC` 指向它（覆盖 `config.sh` 的默认生产路径），确保测试绝不触碰默认生产路径（本项目同级 `../llama.cpp`）。`_teardown_tmpdir` 在 `teardown` 时自动清理。新增测试应使用已导出的 `LLAMA_CPP_SRC` 或在 `TEST_TMPDIR` 下自建 fake repo
- **Bash 源文件扩展名**：测试辅助使用 `.bash`（`test_helper.bash`），不是 `.bats`——它是被 load 的库文件，不是测试文件
- **脚本注释布局**：文件头 `# ===...===` 块；节分隔 `# --- 节名 ---`；函数注释 `# Usage: <name> <args>`
