# Junimo

一个住在 Mac 刘海旁边的轻量 Agent 伴侣。

Junimo 让你不打开 Codex 也能看到剩余用量和等待授权的任务。任务完成时，它会播放一次提示音并短暂显示可点击的横幅。展开刘海面板还可以直接打开自己配置的常用网站或应用。

## 你能用它做什么

- 在刘海旁并排查看 Codex 和 Grok Bot 剩余用量。
- 打开 Antigravity 时，第三个紫色圆环显示 Gemini Models 的每周剩余额度，工作时旋转。展开面板可看到具体百分比。Junimo 每分钟从正在运行的 Antigravity 桌面端刷新一次。
- Codex 任务完成时播放 `Hero` 提示音，不必一直盯着窗口。
- 点击完成横幅，直接回到对应的 Codex 任务。
- 等待授权时，点击黄色感叹号或展开后的“等待授权”即可回到对应会话。
- 悬停刘海区域，展开常用入口面板。
- 用一个本地 JSON 文件新增、删除和排序网站或应用入口。
- 保存配置后立即刷新，不需要重新构建或重启 Junimo。

## Rust 后端试用

本分支默认构建 Rust 后端。Swift 仍通过 v7 本机接口连接独立的 `junimo-backend`。Go 版保留用于对照，运行 `JUNIMO_BACKEND=go scripts/run.sh` 即可回退。两版共用收藏文件和回调入口。详见 [模块设计、测试与性能测量](backend-rs/README.md)。

## 运行要求

- Apple Silicon Mac
- macOS 14 或更高版本
- Rust 稳定版（含 Cargo，使用 2024 edition）
- [Go 1.26](https://go.dev/dl/) 供双版本测试或 Go 构建使用
- Xcode Command Line Tools，其中需要包含 `swiftc`
- 本机已经安装并登录 Codex

可以先检查环境：

```bash
cargo --version
go version
swiftc --version
codex --version
```

## 快速开始

克隆主分支并启动：

```bash
git clone https://github.com/KokoiRin/Junimo.git
cd Junimo
scripts/run.sh
```

`scripts/run.sh` 会构建 Junimo、关闭当前用户的旧实例，然后启动开发版。构建产物位于：

```text
.build/app/Junimo.app
```

从源码安装或更新到“应用程序”目录时，使用同一命令校验签名、替换安装包并启动。Antigravity 的 Stop hook 会继续通过这个固定路径调用新版后端。

```bash
scripts/run.sh --install
```

### Codex 额度刷新

Rust 版每 30 秒优先连接已运行的本机 Codex 服务查询周额度，查完断开。服务不可用时才按需启动临时进程。旧版会话数据库不兼容时也可能触发临时查询。Junimo 不会启动或停止系统里的共享服务。

### Codex 任务回调

安装到“应用程序”后，将 [Junimo 的 Codex 回调配置](integrations/codex/hooks.json) 中的四组事件加入 `~/.codex/hooks.json`（自定义 `CODEX_HOME` 时使用该目录）。文件不存在时可直接复制。升级时只需补上 `PermissionRequest`。打开 Codex CLI，输入 `/hooks`，核对并信任调用 Junimo 的命令。

本地会话请求授权约一秒后，Junimo 会核对当前轮次和写入进程，短时间内已处理的请求不会亮灯。只有等待期间才额外检查状态。桌面端记录授权答复后会清除标志。多个请求并发时，答复日志缺少会话编号，Junimo 会按各会话的工具执行记录、结束或中断信号分别清除，长命令可能要等执行完。只支持触发 `PermissionRequest` 且有本地执行记录的请求，无法覆盖所有插件弹窗或纯云端任务。Junimo 不会替你批准或拒绝操作。

开始信号会立刻点亮绿环。Stop 到达后，后端读取持久化的成功记录，再发送一次通知。中断只触发状态核对。命令只向本机 Junimo 转交事件类型、会话 ID 和轮次 ID。Rust 后端在工作中每 2 秒复核一次，收到 Stop 后加快到 350 毫秒。空闲时，首次收到回调前每 3 秒检查一次，之后每 8 秒补查一次。

### Antigravity 完成提醒

将 Junimo 安装到 `/Applications/Junimo.app` 后，把 [Junimo 的 Stop 配置](integrations/antigravity/hooks.json) 中的 `junimo-completion` 条目加入 `~/.gemini/config/hooks.json`。该文件尚不存在时，可直接将示例复制到该位置。任务正常结束且后台工作都已完成时，Junimo 会播放提示音并显示任务标题。点击横幅可打开 Antigravity。

## 下载已构建版本

不想安装开发环境时，可以从 [GitHub Releases](https://github.com/KokoiRin/Junimo/releases/latest) 下载 Apple Silicon 版本。解压后将 `Junimo.app` 拖到“应用程序”目录即可。

当前发布包使用开发者本地签名，尚未经过 Apple 公证。如果 macOS 阻止首次打开，请在 Finder 中右键 Junimo，选择“打开”并确认。

## 日常使用

1. 启动 Junimo 后，刘海左侧按应用运行情况显示 Codex、Grok Bot 和 Antigravity 的用量圆环。右侧显示正在运行的收藏应用。Codex 圆环和展开卡片显示周额度，悬停提示会列出重置时间（如果可读）。暂时刷新失败时，如果周额度尚未重置，且上次读数在五分钟以内，圆环会保留该读数。悬停可查看刷新状态和上次更新时间。
   本机 Codex 有任务正在运行时，薄荷绿额度弧顺时针旋转，每 2.4 秒一圈。弧头渐变为稍亮的浅绿，满额时也能看出转动方向。所有任务结束后，圆弧回到顶部静止。启用 macOS“减少动态效果”时，工作中的圆弧只显示明暗渐变。ChatGPT Work 的本地执行会话也会驱动这个圆环。额度暂不可读或为零时，沿环移动的浅绿小点仍能显示工作状态。后端增量读取桌面端主进程日志，跟踪会话标识变化。会话撤销、执行线程完成、对应对话刷新为空闲或所属窗口关闭时，停止计入该会话。此判断只影响圆环，不触发完成提醒。纯云端任务或没有这类记录的桌面版本无法通过此途径判断工作态。
2. 默认将鼠标移到圆环或屏幕顶部中央即可展开面板，查看剩余百分比。右键点击圆环，取消勾选“悬停展开面板”即可关闭自动展开，重启后仍然生效。需要时可在同一菜单选择“Show Junimo”手动展开。
3. 等待授权时，Codex 绿环暂时变成黄色感叹号，展开后可点击标题下的“等待授权”返回对应会话。多个会话同时等待时优先显示最早的一个。任务结束后不会留下常驻提醒。
4. 点击“快速打开”中的入口，打开对应网站或应用。
5. Codex 任务完成时，点击 Junimo 横幅可以返回对应任务。
6. 右键点击刘海旁的用量圆环或展开后的 Junimo 面板，可以管理常用应用、编辑快捷入口或退出应用。

## Grok Bot 用量

Grok Bot 圆环显示本周剩余用量。后端每 30 秒读取 Grok Bot 桌面应用的本机用量缓存，跟随原应用更新；悬停可查看采样时间。打开 Grok Bot 的 Settings → Usage & Billing 可以刷新原应用数据。

读取范围为 `~/.grokbot/settings.json` 的当前账户/团队与 `~/Library/Application Support/Grok Bot/sand-client-persistence` 的对应用量缓存，不读取登录凭据。账户切换、缓存超过原有效期或 24 小时、跨过额度重置时间、格式不支持时显示 `—`，Codex 继续独立刷新。支持 Grok Bot 0.79.2 的 v2 缓存和 1.1.0 的 v3 缓存，并校验缓存中实际查询的团队归属；原应用升级可能需要更新适配器。

本机协议 v7 的 `/state` 增加独立 `grok` 快照，字段与 `codex` 用量一致，包含状态、主额度窗口、来源说明和采样时间。

## 常用应用切换栏

在 Junimo 菜单中选择“管理常用应用…”即可添加本机应用、移除或上移/下移排序，最多收藏 12 个。细绿色描边和淡底色标记当前前台应用；点击图标打开或切换，悬停显示名称。前台应用不在当前展示图标中时，不显示选中标记。

应用退出、用 Command＋H 隐藏、关闭最后一个窗口，或全部窗口最小化时，会暂时移出应用栏和切换列表。通过 Dock 重新打开应用或恢复窗口后，图标会按收藏顺序回来。窗口检测和应用切换共用辅助功能权限，窗口状态每两秒补查一次。

缺少辅助功能授权时，从 Junimo 菜单选择“恢复 Command＋滑动或滚轮切换…”，进入系统辅助功能设置并允许 Junimo。Junimo 每两秒检查一次，授权后自动连接，无需重启。监听器失效时会自动重建。触控板和鼠标共用这个开关。

应用栏显示至少两个图标时，按住 Command，触控板双指向左或鼠标滚轮向上切到上一个应用，双指向右或滚轮向下切到下一个，首尾循环。触控板每次需抬起手指再滑，惯性不会再次触发。切换直接复用点击行为，“更多”里的图标不参与。普通滚动和触控板竖滑仍按原方式处理。应用栏隐藏或管理窗口打开时，滚动交给当前应用。正在打开应用时忽略额外切换，防止重复启动。

本机开发可运行一次 `scripts/setup_local_signing.sh` 配置固定签名：该脚本生成 Junimo 专用自签名证书，将私钥导入当前用户默认钥匙串，只为代码签名用途建立当前用户信任，随后删除磁盘私钥。证书和身份指纹保存在 `~/Library/Application Support/Junimo/signing`，后续构建自动复用；重新运行不会生成新的身份。首次从临时签名迁移仍需重新授权。此配置会持久化修改钥匙串，运行前应确认接受；它不会自动开启辅助功能权限，也不用于应用分发或公证。若已有签名身份，可用 `JUNIMO_SIGNING_IDENTITY` 指定。没有固定身份时保留临时签名并在构建中提示，签名失败则停止构建，避免静默生成身份改变的应用。

首次签名时，系统可能要求允许 `codesign` 使用“Junimo Local Development”私钥；可在系统弹窗选择“始终允许”以供后续构建复用。构建后运行 `scripts/verify_local_signing.sh`，它修改并重新签名一个临时应用副本，确认内容哈希变化后仍保持相同身份，并满足原版本的签名要求；不启动测试副本或操作辅助功能权限。

应用栏固定显示在刘海右侧，“显示应用栏”可临时关闭。最多直接展示 4 个应用，超出的应用进入“更多”。右侧空间不足时会进一步收起图标；仍需在实际屏幕上确认没有与其他菜单栏图标冲突。展开 Junimo 大面板时应用栏暂时隐藏。

常用应用由后端保存到 `~/Library/Application Support/Junimo/app-shortcuts.json`，首次只导入旧快捷配置中的应用项目。之后独立管理；清空后保持为空，原有网页快捷入口仍留在展开面板。显示开关由 macOS 偏好设置保存。切换应用使用系统打开动作，具体多窗口、最小化恢复和跨桌面行为由 macOS 与目标应用决定。

本机协议 v6 增加 `GET/PUT /app-shortcuts`；PUT 使用 JSON `{"revision":1,"items":[{"bundleId":"com.openai.codex","name":"Codex"}]}`，并携带当前启动实例的 `X-Junimo-Instance-ID`。保存前先 GET 获取最新 `revision`；旧版本写入返回 409，未提供版本返回 428，防止覆盖其他修改。界面通过长轮询同步后端收藏，发生保存冲突时刷新列表并提示重新操作。

`POST /app-shortcuts/selection` 接收同一实例的 JSON `{"revision":1,"visibleCount":3,"activeId":"com.openai.codex","direction":1}`，方向为 `-1` 或 `1`。后端在当前收藏的可见前缀中选出相邻应用，返回 `{"item":...}`；空栏返回 `{"item":null}`，过时版本返回 409。该接口不修改收藏，也不执行应用打开动作。

## 配置快捷入口

Junimo 第一次启动时会生成：

```text
~/Library/Application Support/Junimo/quick-launch.json
```

也可以右键点击 Junimo 面板，选择 `Edit Quick Launches…` 直接打开它。默认配置只有 Codex：

```json
{
  "iconOptions": ["app", "code", "website", "reading", "document", "tools", "data", "video", "music", "ai", "link"],
  "version": 1,
  "items": [
    {
      "id": "codex",
      "title": "Codex",
      "icon": "code",
      "type": "application",
      "target": "com.openai.codex"
    }
  ]
}
```

### 添加一个网站

把下面的对象追加到 `items` 数组中：

```json
{
  "id": "docs",
  "title": "文档",
  "icon": "document",
  "type": "url",
  "target": "https://example.com/docs"
}
```

### 添加一个 macOS 应用

`target` 需要填写应用的 Bundle ID：

```json
{
  "id": "notes",
  "title": "备忘录",
  "icon": "app",
  "type": "application",
  "target": "com.apple.Notes"
}
```

保存文件后，运行中的面板会自动更新。应用升级不会覆盖已经存在的个人配置。

配置需要满足以下规则：

- 每个入口都需要唯一的 `id`，可使用字母、数字、`-` 和 `_`。
- `type: "url"` 只接受 HTTP 或 HTTPS 地址。
- `type: "application"` 的 `target` 必须是应用 Bundle ID。
- 配置文件需要保留 1～12 个入口。
- JSON 写错时，Junimo 会继续显示上一份有效配置；修复并保存后会自动恢复。

<details>
<summary>查看所有图标选项</summary>

- `app`：通用应用
- `code`：开发工具和终端
- `website`：通用网站
- `reading`：阅读和学习
- `document`：文档和笔记
- `tools`：实用工具
- `data`：数据面板和分析
- `video`：视频网站
- `music`：音乐网站
- `ai`：AI 工具
- `link`：通用链接

</details>

## 常见问题

### 看不到 Codex 用量

先确认终端可以找到 Codex：

```bash
codex --version
```

如果 Codex 安装在特殊位置，可以在启动 Junimo 前指定：

```bash
export JUNIMO_CODEX_EXECUTABLE=/path/to/codex
scripts/run.sh
```

### 修改配置后没有更新

检查 `quick-launch.json` 是否仍是有效 JSON。配置错误时，“快速打开”旁会出现橙色警告图标；将鼠标停在图标上可以看到错误原因。

### App 构建或启动失败

运行完整检查：

```bash
scripts/verify_ci.sh
```

它会执行 Rust 和 Go 测试、Swift 行为测试、两版后端的 Swift 契约测试、视觉回归和 App Bundle 构建。

## 本地数据

快捷入口配置保存在：

```text
~/Library/Application Support/Junimo/quick-launch.json
```

Junimo 不会把这份个人配置写回代码仓库。删除该文件后，下次启动会重新生成只包含 Codex 的默认配置。

## 开发命令

```bash
scripts/test.sh       # 运行行为、契约和视觉测试
scripts/build_app.sh  # 生成 .build/app/Junimo.app
scripts/run.sh        # 构建并启动
scripts/verify_ci.sh  # 运行完整本地验证
```

### 圆环为什么还在转

在项目目录运行 `scripts/ring_trace.py --motion` 查看开转、停转、持续时间和异常。运行 `scripts/ring_trace.py --limit 80` 可按本地时间回看完整链路，用 `--pid` 限定某次外壳运行。

- 先看 Rust 的「状态变化」和「定时复核」。`writers` 是持有写锁且最新轮次仍在进行的会话，`work` 是仍在执行的 ChatGPT Work 路由，`starts` 是开始回调后的短暂保护。状态不变时约每分钟采样一次。
- 用 `revision` 对照「后端返回」和「界面采用」。每个状态版本仅记首次返回，同一状态被其他客户端先读时序号可能跳过。长轮询超时应为「轮询无变化」。接口禁用缓存，避免系统将旧实例的工作状态与当前 304 响应合并。
- 按 `layer` 配对「图层开转」与「图层停转」。工作中切换布局或额度加载完成时可能重建图层。停转时 `removed=true` 表示已移除动画。界面更新约 350 毫秒后核对旋转图层，空闲仍有绿环会记录「图层异常」并清理。强制退出可能没有停转记录。

日志在 `~/Library/Logs/Junimo/ring-{backend,shell}.jsonl`，各保留当前和上一份文件，每份上限 512 KiB。会话和轮次只记进程内临时标签，不写入标题、正文或完整 ID。日志仅供本机排查。

### 本机性能检查

完成一次 `scripts/test.sh` 后，用 `python3 scripts/compare_backends.py` 对比两版后端。脚本使用独立端口和临时收藏，结果写入 `.build/backend-comparison.json`。以下旧基线覆盖 Swift 圆环和 Go 采集逻辑。

第一次在装有 Codex、屏幕已解锁的 Mac 上运行 `scripts/verify_ci.sh --perf-baseline`。此后在同一工作区运行 `scripts/verify_ci.sh`，就会测量当前改动并与基线比较。性能采样约多用一分钟，平时使用 Junimo 没有额外的采样进程。只跑功能测试可用 `scripts/test.sh`。

- 圆环测试在无焦点小窗中显示真实折叠视图，固定为一枚 50% 额度的 Codex 绿环。静止和转动各采三次，每次预热一秒再测五秒，比较进程 CPU 的中位数，并记录整轮测试的峰值常驻内存（RSS）。系统开启“减弱动态效果”时会提示无法测量转动。
- 后台测试用独立的 Codex 子进程读取本机会话，保留 3 秒、6 秒两组定时扫描作对照。回调组另测 12 秒空闲期间的查询次数、子进程 CPU 和一次模拟 Stop 到确认完成的时间。测试记录只存在内存中。
- CPU 以一个核心为 100%。当前间隔的指标或圆环 CPU 同时超过绝对与相对增幅时，验证会标出具体指标并返回失败。双倍间隔仅供观察。测试覆盖圆环和 Codex 活动采集，未覆盖 WindowServer、GPU、实际横幅上屏或快捷切换响应。

原始样本在 `.build/perf/latest.json`，参照值在 `.build/perf/baseline.json`。普通验证保留原基线。可用 `scripts/verify_ci.sh --perf` 强制要求基线存在，避免清理构建目录后跳过比较。升级 macOS 或 Codex 后，可在检查结果后重新运行 `--perf-baseline` 建立新的参照。
