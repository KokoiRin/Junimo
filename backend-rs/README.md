# Junimo Rust 后端设计与验证

这版保留一个 Swift 外壳和一个本机后端进程。Rust 负责业务判断和采集，Swift 负责 AppKit、可见窗口识别、手势、打开应用、横幅和提示音。两者沿用本机 HTTP v7。每次只运行一种后端，Go 版用于对照和回退。

## 三条功能路径

| 功能 | 输入 | 规则落点 | 外壳拿到什么 |
| --- | --- | --- | --- |
| 额度环 | Codex RPC、Grok 本机缓存、Antigravity 本机服务 | [额度规则](src/quota.rs)、[采集调度](src/runtime/quotas.rs) | 周剩余百分比、更新时间、可用性及运行状态 |
| 快捷切换 | 收藏、真实可见的应用 ID、前台应用、方向 | [收藏与选择](src/shortcuts.rs) | 一个可见应用或空目标，Swift 负责切换 |
| 完成通知 | Hook、只读轮次记录、桌面日志、Antigravity 摘要 | [Codex 规则](src/activity.rs)、[Antigravity 轮次匹配](src/gravity.rs) | 可去重的事件 ID、标题、截止时间，Codex 另带会话 ID |

[启动入口](src/main.rs) 只决定运行模式、监听地址和进程退出。监听限定在本机回环地址。外壳退出后，托管的后端随之关闭。两个 Hook 命令仍可在外壳未启动时独立执行。Codex 只转发事件类型、会话 ID 和轮次 ID，投递最多等 300 毫秒。

[HTTP 模块](src/http.rs) 处理请求、实例标识和长轮询。[运行时](src/runtime.rs) 组合各功能最新结果。每个采集任务持有自己的可变状态，阻塞式 SQLite 查询和日志扫描交给工作线程。额度查询不会持有收藏锁，切换应用不用等一次网络请求。

## 以一次 Codex 任务为例

1. 收到开始信号后立即发布工作态。写入锁和最近轮次共同确认是否还在运行。ChatGPT Work 的本机路由另外由 [work.rs](src/work.rs) 增量读取，只影响工作态和授权答复。
2. Stop 触发核对。先查 [history.rs](src/history.rs) 中的本机 SQLite 只读投影。最近 12 个主会话各读至多 20 轮，并补查回调明确指向的旧会话。表缺失、查询失败或整批没有轮次时用 [rpc.rs](src/rpc.rs) 兼容读取。
3. [Activity](src/activity.rs) 收到轮次和时间，判断是否产生事件。启动时记录已有成功，避免重放。最新轮次须成功、没有并行未结束的轮次、未被新输入覆盖，且完成时间在 15 秒以内。多个会话完成时排序，逐次交付，交付前重新确认。
4. 工作中每 2 秒补查。空闲时首次收到回调前每 3 秒补查，之后通常每 8 秒补查。待确认的结束和排队事件缩短到 350 毫秒，查询持续失败时，过期事件不再触发快速重试。授权等待满 1 秒才可见，同时有多个授权时按各自执行记录清除。
5. Swift 通过长轮询收到快照，按事件 ID 去重并检查时效。断开期间只保留最新快照，离线时不保证所有横幅逐条重播。

Antigravity 使用独立规则。Stop 标记和空闲摘要必须匹配，后台未完成时继续等待，重复 Stop 不能重置 30 秒时限。Grok 只接入额度显示。

## 修改时要保持的约定

- 每次读取完整状态都会递增 `revision`。只有内容变化才推进 `X-Junimo-State-Version`，游标没变化时长轮询返回 304。两者用途不同。
- 收藏有自己的持久化版本。先校验实例与版本，临时文件成功替换原文件后才发布。旧版本返回 409，缺版本返回 428。空列表代表用户明确清空，不能自动重新导入。
- 新增额度来源时，在 [调度模块](src/runtime/quotas.rs) 实现 `Provider`，给出运行条件、读取方法、刷新间隔和写入的快照字段，注册一次。应用退出时取消读取并释放连接。若需要新增圆环，还须补上 Swift 的字段和渲染测试。
- 新增独立功能时，先确定谁拥有状态、输入来自哪里、外壳需要哪种输出。只读展示可以接入快照，需确认结果的操作走单独请求，像收藏保存一样明确失败时是否能重试。当前没有动态插件、通用事件总线或跨功能数据库。
- Codex 数据库和桌面日志是版本相关的适配点。表仍可读但语义发生变化时，自动兼容路径未必能发现。升级后应重点复查漏通知、误通知和圆环停止。纯云端会话没有本地记录时不能依靠此路径判断。

## 验证与回退

从仓库根目录执行。Rust 使用稳定工具链和锁文件，macOS 自带 SQLite。若工作区已有 `.build/toolchain`，构建脚本会使用其中的独立工具链。

```bash
# 只跑 Rust 测试，不要求打开 Agent
ROOT_DIR="$PWD"
source scripts/backend.sh
rust_command test

# 系统工具链也可以直接运行
cargo test --locked --manifest-path backend-rs/Cargo.toml

# Go 和 Rust 共用 Swift 契约，另跑 Swift 状态、视觉回归、构建与签名检查
scripts/verify_ci.sh

# 在同一台机器上交替运行 Go、Rust、Rust、Go，各采 36 秒
python3 scripts/compare_backends.py

# 构建和启动开发版。每次只启动一个版本
scripts/run.sh
JUNIMO_BACKEND=go scripts/run.sh
```

| 检查 | 能验证的内容 | 仍需要实机确认的内容 |
| --- | --- | --- |
| Rust 规则测试 | 缓存过期、切换顺序、并发写入、授权、完成去重、工作态及来源退出 | 外部客户端未来版本的格式 |
| [临时 SQLite 与真实 HTTP](src/runtime/tests.rs) | 开始、Stop 先到、延迟提交、长轮询唤醒和重复事件静默 | 真实 Agent 是否发送回调 |
| [Swift 契约](../Tests/JunimoBackendContractTests/main.swift) | 两套可执行文件的启动、解码、收藏保存、并发冲突、重启及实例隔离 | macOS 辅助功能授权和实际窗口焦点 |
| [性能对照](../scripts/compare_backends.py) | 可执行文件大小、进程 CPU、常驻内存和本机选择接口 P95 | GPU、提示音、从手势到窗口切换完成的耗时 |

性能对照需要先运行测试生成两份可执行文件，并保持已登录的 Codex 或 ChatGPT 打开。用 `JUNIMO_CODEX_EXECUTABLE` 指定需要拉起的 Codex 可执行文件。预热后每秒采样进程，CPU 按单核 100% 计算，RSS 取中位数。选择请求复用本机连接，预热 10 次后统计 100 次。结果在 `.build/backend-comparison.json`。两进程 RSS 相加可能重复计算共享页，不能当作系统实际回收内存。原有 `--perf-baseline` 仍用于 Swift 圆环和 Go 历史基线。

## Codex 额度与进程生命周期

会话 SQLite 用于判断工作态和完成记录。周额度由 `account/rateLimits/read` 返回，仍然每 30 秒刷新。

1. [本机连接](src/daemon.rs) 只连接当前 `CODEX_HOME` 下已有的 `app-server-control/app-server-control.sock`。连接前检查目录和套接字归属及权限，再校验对端 UID。通过 Unix 套接字建立短期 WebSocket 会话，读完断开。Junimo 不管理 Codex 的共享服务。
2. 服务缺失、连接异常或 6 秒超时时，尝试 [临时 stdio 会话](src/rpc.rs)。正常结束时关闭标准输入，等候进程退出，超时或取消时回收。整个额度刷新限时 40 秒。没有有效周窗口时显示不可用，短暂查询失败沿用原有五分钟缓存规则。
3. 旧数据库兼容读取也可能临时启动进程。无需常驻，但在没有本机服务的机器上，启动成本和瞬时内存仍然存在。若架构或权限改变，应首先检查共享服务是否可用。

2026-12-31 在同一台 Mac 上同时运行改动前后的 Rust 后端，逐秒采 70 个样本。用测试可执行文件记录新版是否尝试启动备用进程。三次刷新都没有启动，周剩余比例一致，重置时间相差 0～1 秒。旧后端 RSS 中位数 5.58 MiB，专属 Codex 86.44 MiB，新后端 5.75 MiB。另有原本运行的共享服务，测得 RSS 中位数 65.13 MiB，不计入任一版。这里比较的是 Junimo 额外持有的进程，不能等同于系统物理内存释放量。

性能脚本允许子进程消失或换 PID，使用 macOS `ps -S` 汇总已退出子进程的 CPU 时间。占用采样比例和最大采样 RSS 用来识别短时启动。每秒一次的采样可能漏掉短任务，共享服务成本另计。

## 早期 Go 与常驻子进程版 Rust 对照

2026-12-31 在同一台 Apple Silicon Mac 上对比。Go 参照提交为 `5f86cf8`，Rust 用 release 构建。每个实现各跑两次，每次预热后采 36 秒，顺序为 Go、Rust、Rust、Go。没有手动触发真实任务或操作窗口。表中是两次结果的中位数。

| 指标 | Go | Rust |
| --- | ---: | ---: |
| 后端可执行文件 | 9.62 MiB | 2.32 MiB |
| 后端 RSS | 17.58 MiB | 5.29 MiB |
| 后端 CPU | 0.40% | 0.18% |
| 后端与 Codex 子进程 RSS 合计 | 112.42 MiB | 91.77 MiB |
| 后端与 Codex 子进程 CPU 合计 | 0.57% | 0.26% |
| 选择应用请求 P95 | 0.178 ms | 0.162 ms |

上表是改造前的历史基线，使用 ChatGPT 桌面端附带的 Codex `0.180.0-alpha.5.1`。以下命令可用当前版本复测，Rust 优先使用已运行的服务，指定的 CLI 供 Go 和 Rust 兼容路径使用。

```bash
JUNIMO_CODEX_EXECUTABLE=/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex \
  python3 scripts/compare_backends.py
```

另一次迭代期间用终端的 Codex `0.167.0` 做了相同对照。Rust 自身 RSS 从 17.05 MiB 降到 5.29 MiB，两个进程的合计 CPU 从 1.97% 升到 2.13%。该轮之后又调整了额度调度模块和空记录兼容。两组短测均支持后端内存下降，整体 CPU 还要结合 Codex 版本与负载判断。这里没有测耗电，不能据此推算续航。

通过了 Rust 单元和集成测试、Go 测试、Swift 双实现契约、视觉回归、App 构建和固定签名校验。用隔离的模拟 RPC 验证了数据库缺失时的兼容读取、启动历史静默和父进程退出清理。开发版运行时通过 `/health`、`/state` 和收藏接口确认可用。真实 Grok、Antigravity 在线读取、完整手势切换和真实通知音仍需在对应使用场景中确认。
