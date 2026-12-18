# Rita 本机验证记录（2026-12-11）

## 验证环境

- 设备：Apple M5 Pro，arm64。
- macOS：27.3（26C60）。
- Xcode：27.2（27B52）。
- Swift：Apple Swift 6.4.2。
- 测试数据：一次性隔离目录 `/tmp/rita-p0-smoke.MO1kfw/`。项目临时根目录不属于用户现有 Rita 数据。
- 账号边界：未使用线上 Agent 会话或用户 API Key。调试 App、CLI 和 Web 使用空 HOME、最小环境变量及无网络 Agent 占位程序；流式测试使用 `127.0.0.1:5891` 的无认证中文模拟 SSE 服务。

## 编译修复

在本机第一次编译时发现并修复两个 Swift 6 问题：

1. `@Observable` 会展开 `AppStore.streamingBatcher` 的惰性属性，产生非法初始化访问器。使用 `@ObservationIgnored` 隔离纯任务状态，未改变 UI 观察对象。
2. 并行回复的 `TaskGroup` 闭包触发 region-based isolation checker 错误。新增 `ParallelMentionWorkItem: Sendable`，并把执行体提取到 `@MainActor` 的 `runParallelMentionedResponse`，保留上下文、流式合批、错误、持久化和最终 flush 语义。没有关闭或放宽严格并发检查。

## 已通过的检查

| 检查 | 实际结果 |
| --- | --- |
| `git diff --check` | 在初次验证和编译修复后均通过 |
| `./scripts/ui-guard-lint.sh` | 通过，0 violations |
| `swift test` | 通过：RitaRuntimeTests 33 项，RitaAppTests 5 项，合计 38 项，0 failures |
| `swift test --filter StreamingMessageBatcherTests` | 3 项通过 |
| `swift test --filter InspectorWorkspaceIOTests` | 2 项通过 |
| `swift test --filter testMessageHistoryPagingIsBoundedAndStableWithEqualTimestamps` | 通过 |
| 隔离 `rita state schema` | 实际 CLI 进程成功执行并输出状态契约，没有访问线上模型 |
| 原生 Debug App 启动 | PID 52361，创建 1240×800 原生窗口；运行日志为空，控制面成功启动 |
| TCP 控制面 | `/v1/health`、`/v1/projects`、`/v1/threads`、`/v1/engines` 返回 200，健康状态 ok，SQLite WAL，15 张核心表 |
| Unix Socket 控制面 | 带本地握手指令访问 `/v1/health` 返回 200；无 Authorization 时另一条请求返回 401 |
| 本地 Web | 由真实 Web 服务和页面交互选择 Agent、发送消息、打开历史及检查器；浏览器无 console error、无 failed network request |
| 中文 SSE 模拟流 | 页面最终显示 `首字立即显示，中段逐步合并；RITA_STREAM_TAIL_完整尾部`；用户与 Assistant 内容均正确落 SQLite |
| 历史对话 | Web 按既有全量读取行为显示 185 条消息，从 `历史消息 000` 到 `历史消息 184`；Runtime 的分页边界另有单元测试覆盖 |
| 文件与 Git 视图 | README 文件枚举与 `hello smoke` 预览正确；分支 main，干净工作区和空 Diff 展示正确 |

## 未完成或本次未覆盖

- 当前自动化会话不具备 macOS 辅助功能和屏幕录制权限。已验证原生窗口与控制面存活，但没有完成原生界面点击、截图、浅色/深色外观、Reduce Motion/Transparency 和原生“加载更早消息”按钮的操作验收。
- Web 消息流证明模拟服务和持久化正确，不等同于原生流式合批的视觉实测。首帧时延、合帧帧率、停止按钮的真实响应与@并行会话没有实测。
- 没有调用线上 Claude、Codex 或自定义渠道，未验证真实凭据、配额、模型响应及其中断行为。按用户账号安全要求，本轮不主动读取或使用这些凭据。
- 185 条相同时间戳历史写入隔离数据库；分页专项测试另有 30 条fixture。没有构造真实大型生产仓库，未测量大规模 UI 内存、滚动帧率或冷/温启动时间。本报告不提供性能提升百分比。
- 本地 CLI `state`、`health` 与共享数据库已验证，但 `cmdWeb` 会启动独立 core 与 server，并非自动复用已运行 App 的进程；本轮 Web 烟测验证了该实际行为，不能把其称作“单一进程跨全部客户端”。
- 签名采用本机 ad-hoc 模式，不等同于 Developer ID 签名、Apple 公证或公开分发就绪。

## API 冒烟覆盖范围

通过隔离 Runtime 的真实 HTTP API 创建项目、185 条消息、无凭据模拟 Bot 与两个会话。随后停止准备服务，由 Debug RitaApp 接管同一隔离数据目录。Web 预览通过真正页面控件驱动，不是仅调用内部 Swift 函数。

## 进程清理

本轮启动的准备 Runtime、Debug App、中文模拟服务、Web 预览均已停止。没有停止用户已有的 Rita 进程；开始验证时未发现正在运行的正式 Rita。

## Release 安装

- `./scripts/deploy-local.sh` 成功：UI-Guard、Release RitaApp、Release rita 均构建成功。
- 应用安装路径：`~/Applications/Rita.app`；CLI 安装路径：`~/.local/bin/rita`。
- 安装校验：唯一 `Rita.app` 保留，无 `.new` / `.old` 临时应用残留。`codesign --verify --deep --strict` 通过。
- 签名为 ad-hoc、Bundle ID `app.rita.desktop`、无 TeamIdentifier；不是 Apple 公证发布。
- 已安装 CLI 再次成功执行隔离 `state schema`，与 Release 构建产物的 SHA-256 一致。App 二进制签名会改变文件哈希，不将签名前后的不同哈希误称为内容不一致。
- 从 `~/Applications/Rita.app/Contents/MacOS/Rita` 启动隔离 Release 实例，PID 11863，创建 1240×800 窗口，Release 日志为空。通过其本地握手访问 `/v1/health` 返回 200，SQLite WAL 正常。校验后停止该实例。
- 未以用户真实 HOME 或线上 Agent 账号启动正式版；安装完成不等同于真实账号界面验收。
- 临时预览 `.claude/launch.json` 已删除。所有测试进程停止后，本轮创建的临时数据、模拟脚本和数据库也已删除。

**验证结论：源码编译、38 项自动化测试、Release 构建签名、安装及隔离启动均通过。原生点击/截图、线上 Agent、并行与停止实测仍未完成，不能据此宣称完整 UI/账号验收或公开分发就绪。**
