# 知行共享契约样例（contracts）

安卓与苹果各端都必须通过的「给定输入 → 期望输出」样例，用来防止两端口径悄悄分叉。**安卓是口径原版**：期望值按安卓源码写，每组文件的 `android_ref` 指出对应的安卓代码。

## 目录与格式

- `v1/<suite>.json`：一组样例。字段：`suite`、`description`、`android_ref`、`cases`（可选 `tz`：执行该组样例时的本机时区）。
- 每条 case：`name`、`status`、`input`、`expected`，按需有 `op`（同组内的子操作）和 `note`。
- `status`：
  - `agreed`：两端都必须通过；失败即 CI 红。
  - `decision-needed`：已知两端不一致、改哪边涉及产品或同步语义，等用户/Jarvis 定。各端测试**跳过但要打印**这些 case；定案后改成 `agreed`（必要时改期望值），再改落后的那一端。
- 只比较 `expected` 里列出的字段，没列的不算契约。

## 现有各组

| 组 | 内容 |
|---|---|
| `merge` | 按 id 合并，新者胜，墓碑不复活，平局规则 |
| `time` | deadline / next_start_at 与 timestamptz 互转，ISO 解析 |
| `subtasks` | 子任务总时长口径 |
| `idle_nag` | 空档催促云端对象 → 派生行为，缺省与夹取 |
| `timer_state` | 跨设备计时状态换算 |

## 各端如何接入

- **Mac / iPhone**：`Packages/KnowDoCore/Tests/KnowDoCoreTests/ContractTests.swift` 读取本目录（可用环境变量 `KNOWDO_CONTRACTS_DIR` 指向别处），在 CI 的 macOS 与 Linux job 里都会跑。
- **安卓**：待 Jarvis 在安卓仓库接入（JVM 单元测试读同一组 JSON）。

## 存放位置

目前先放在 `knowdo-mac` 仓库起草。计划迁到安卓仓库 `gty3310/knowdo` 的 `contracts/`（安卓是口径原版），迁后 Mac CI 改从那里取。
