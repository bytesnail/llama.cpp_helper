# llama.cpp conda 环境记录

本目录记录本机构建 llama.cpp 所用的 conda 环境声明与解析结果，供复现或新机器部署参考。

- 记录日期：2026-12-16
- 解析平台：`linux-64`，conda 26.10.0
- 本机环境位置：`/home/meteor/tools/miniforge/envs/llama.cpp`

## 文件

- `environment.yml`：系列级可移植声明（`python=3.14`、`cuda=13.2`、`nccl=2.32`，渠道 `conda-forge`）。
- `explicit-linux-64.txt`：`conda list -n llama.cpp --explicit` 原样导出，记录当时解析到的精确包版本、构建号与下载 URL。

## 创建命令

```bash
conda create -n llama.cpp -c conda-forge python=3.14 cuda=13.2 nccl=2.32
```

核对 dry-run 时确认解析结果与渠道符合预期（全部来自 conda-forge，NCCL 选取 CUDA 13 构建）后再实际创建。

## 解析到的关键版本

| 包 | 版本 | 构建 |
|----|------|------|
| `cuda` | 13.2.2 | `ha804496_0` |
| `cuda-toolkit` | 13.2.2 | `ha804496_0` |
| `cuda-runtime` | 13.2.2 | `ha804496_0` |
| `cuda-version` | 13.2 | `he2cc418_3` |
| `cuda-nvcc` | 13.2.86 | `hcdd1206_0` |
| `libcublas` | 13.4.1.3 | `h676940d_0` |
| `nccl` | 2.32.7.1 | `hf1e94c4_0`（CUDA 13 构建，依赖 `cuda-version >=13,<14`） |
| `python` | 3.14.10 | `hcd007b5_100_cp314` |

## 复现方式

- 按系列声明复现（解析当时渠道上的最新补丁版）：

  ```bash
  conda env create -f envs/llama.cpp/environment.yml
  ```

- 按精确清单复现（需可访问 `explicit-linux-64.txt` 中的包 URL）：

  ```bash
  conda create -n llama.cpp --file envs/llama.cpp/explicit-linux-64.txt
  ```

## 注意事项

- 构建产物通过 RPATH 引用该 conda 环境目录内的 CUDA/NCCL 动态库，环境目录不可删除；删除后需恢复该环境或重建 llama.cpp 构建产物。
- `nccl` 仅用于 tensor 等多卡集合通信路径；默认 `layer` 流水线不依赖 NCCL。
