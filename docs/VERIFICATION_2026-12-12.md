# Rita 可靠性优化验证记录（2026-12-12）

## 范围与边界

本次继续已有性能改动，优先修复历史分页、流式停止和检查器文件预览的真实问题，不扩展插件市场或重写应用。用户现有未提交工作全部保留，未执行 commit 或 push。

所有运行时新增测试使用独立临时数据库和本地占位 CLI；不读取真实 Agent 配置，不调用线上模型，不使用真实 API Key。正式应用仅按项目交付约定更新本机安装，不以用户真实 HOME 启动。

## 修复内容

### 历史分页失败

`SQLiteStore.listMessagePage` 与 `listMessages` 原先只在 `sqlite3_step` 返回 `SQLITE_ROW` 时累积数据，没有区分正常结束与错误。读取错误可能被误认为空历史，继而丢失“加载更早消息”的重试游标。

现在在步进循环中明确区分 `SQLITE_ROW`、`SQLITE_DONE` 和其他错误结果。错误通过 `SQLiteStoreError.stepFailed` 传播，不将失败静默转换为不完整历史。

App 的失败后游标恢复逻辑继续使用现有实现，并用临时隔离数据库的表重命名故障验证：首次读取 185 条中的最近 160 条，注入失败后仍保留游标，恢复后重试得到完整的 185 条，消息 ID 无重复，最旧与最新消息均正确。

### 普通与并行流式停止

- 两个路径均检查取消状态，并能进入统一的取消持久化收尾。
- 已生成的文本继续保存；空白占位在 UI 中显示“已停止”。
- 运行记录写入 `.cancelled`，退出码为 130，不再把用户停止误写成 `.completed`。
- 取消时不生成完成态 Git Diff，不发送虚假的系统完成通知。
- 普通回复的会话水位只在 Assistant 消息实际持久化成功后指向该消息，否则回落到真实的用户消息，避免悬空引用。
- 并行回复在文本部分落库或用户消息回退之间选择有效水位。
- 保留现有批处理最终 flush 与运行时 Stream 终止本地子进程的行为，不声称第三方 CLI 能忽略或撤销其已完成的外部副作用。

测试使用两个不访问网络的 shell 占位程序，分别模拟结构化 JSONL 引擎和纯文本引擎。首次输出部分文本后等待 20 秒，让测试实际调用 `AppStore.stopStreaming()`，再检查运行记录和 SQLite，而不是只测试一个独立辅助函数。

### 检查器有界预览

- 普通文本预览最多读取 60,000 字节，UTF-8 尾部按完整标量裁剪。
- 未跟踪文件的 Diff 最多读取 200 行和 60,000 字节，不再使用 `String(contentsOf:)` 整文件读取。
- 普通预览和未跟踪文件 Diff 均显示截断提示。
- 空的工作区 Diff 会先检查暂存 Diff，再确认文件是否由 Git 跟踪，避免把未变化或已暂存文件错误地按未跟踪文件重新读取。
- 以上上限针对文件及未跟踪文件预览，不宣称全部大型 Git Diff 的内存上限已完成。

## 实际编译及测试

在中途编译中发现并修正一处 `FileHandle.read(upToCount:)` 可选 `Data` 的解包错误。旧 Unicode 预览断言也适配了新增的截断提示。分页故障测试揭示了 SQLite 步进错误被忽略的问题，修复后重新运行测试。

最终执行：

```bash
./scripts/ui-guard-lint.sh
swift test --filter RitaAppTests
swift test
git diff --check
```

结果：

| 检查 | 结果 |
| --- | --- |
| UI-Guard | 通过，0 violations |
| RitaAppTests | 10/10 通过，0 failures |
| RitaRuntimeTests | 33/33 通过，0 failures |
| 完整测试 | 43/43 通过，0 failures |
| `git diff --check` | 通过 |

新增覆盖包括并行停止与部分文本持久化、普通停止与有效会话水位、失败历史重试、未跟踪文件行数与字节上限、暂存文件真实 Diff。

## 隔离 Debug 启动

实际启动 `.build/debug/RitaApp`，使用 `env -i`、临时 HOME、`RITA_DATA_DIR` 和独立本机端口。未将用户真实数据目录、真实凭据或用户消息提供给测试运行时；模型与停止回归测试均由独立单元测试中的本地占位 CLI 驱动。

- 测试目录：`/tmp/rita-optimize.WYLJ1m/`。
- 进程 PID：88185。
- `CGWindowList` 检查到 1240×800 原生窗口。
- 启动日志为 0 字节。
- 不带认证访问本机控制面返回 HTTP 401 和 `{"error":"unauthorized"}`，证明控制面存活且未开放无授权访问；本次未复制控制面令牌，未把该结果写成已认证数据库健康检查。
- Debug 实例已在检查后停止。

## 原生自动化权限

本轮再次使用不弹窗方式检查：辅助功能 `false`，屏幕录制 `false`。因此未完成原生按钮点击、截图、浅色/深色外观或辅助功能视觉验收。上述 App 测试验证真实状态与运行时流程，不等同于原生视觉操作。

## 尚未覆盖

- 没有使用线上 Claude、Codex 或自定义供应商，不验证真实配额、模型响应或中断时的供应商副作用。
- 没有测量冷启动、滚动帧率、内存或性能提升百分比。
- 停止路径的状态和本地占位 CLI 已测试，但原生停止按钮的点击仍需辅助功能权限。
- 大型已跟踪 Git Diff、插件持久进程与主线接力功能不在本次小范围修复的覆盖扩展中。

## Release 安装与实际启动

- `./scripts/deploy-local.sh` 成功执行。UI-Guard、Release RitaApp 与 Release rita 均构建通过。
- 应用已原子替换至 `~/Applications/Rita.app`，CLI 已替换至 `~/.local/bin/rita`。
- 安装目录中仅存在 `Rita.app`，没有 `.new` 或 `.old` 临时应用残留。
- `codesign --verify --deep --strict --verbose=2` 通过。Bundle ID 为 `app.rita.desktop`，架构为 arm64，签名为 ad-hoc，没有 TeamIdentifier；不是 Apple 公证发布。
- 安装后的 CLI 与 `.build/release/rita` 的 SHA-256 完全一致。
- 安装后的 `rita state schema` 使用独立数据目录实际执行成功。
- 从 `/Users/apple/Applications/Rita.app/Contents/MacOS/Rita` 启动隔离 Release，PID 89700，窗口为 1240×800，日志为 0 字节，隔离数据库文件可识别为 SQLite。
- Release 未认证控制面请求返回 HTTP 401，符合拒绝未授权请求的安全契约。未复制控制面令牌，不以真实 HOME 或线上账号启动应用。
- 本次只使用临时测试实例；常规正式版保持未启动状态。

## 本地启动子进程的网络边界与清理

应用常规启动会扫描本地引擎并执行其 `--version`。源码显示，Antigravity 被识别为可用时，额度刷新还会执行 `agy usage --json`。实际隔离启动的 HOME 下观察到本地 CLI 生成的 `.gemini` 配置目录。此行为不同于使用占位程序的取消回归测试。

本轮未捕获这些本地 CLI 的网络流量，没有证明它们全程离线，也没有验证真实账号登录态或真实模型对话。文档不将隔离 HOME 或无模型提示等同于无网络访问；后续需要完全离线启动验证时，应显式替换所有引擎探测及额度刷新路径，而不仅是关闭模型请求。

Debug 与已安装 Release 测试实例均已通过其任务 ID 停止，测试端口无监听，未发现 Rita/RitaApp 遗留进程。已列明并删除本轮专用目录 `/tmp/rita-optimize.WYLJ1m/`，没有删除用户现有 Rita 数据或应用。

**结论：本轮源码编译、43 项测试、隔离 Debug 启动、Release 构建签名、安装与隔离启动均已完成。原生点击/截图、线上供应商行为、本地 CLI 网络流量及性能基准仍未验证，不将本机安装等同于完整视觉验收、完全离线验证或公开分发就绪。**
