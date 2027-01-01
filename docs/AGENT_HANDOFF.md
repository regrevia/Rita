# 群聊交接

拖左侧 Agent 图标到群聊正文或输入框。空闲时先填入 @，发送后才执行。运行时可拖入图标或单独发出 @成员。输入框显示下一棒，再选可替换，点叉可撤销。切换会话不会转移选择。

普通回复成功后再交接。接力只调整尚未执行的成员，保留原有权限、角色和轮次。并行讨论时选的是随后开发阶段的首位成员。手动停止、等待决策或执行失败时不强行续跑。待交接选择只在当前运行期间有效。

群聊输入「Claude 和 Antigravity 讨论文档三轮，GPT 和 WorkBuddy 开发两轮」。发送前检查预览。讨论每轮两位并行，开发每轮两位依次执行，共十次。这里 GPT 对应 Codex。识别依赖本地规则和群内可用成员。

## 竞品交互依据

- [T3 Code](https://github.com/pingdotgg/t3code/blob/main/docs/user/composer.md) 区分排队和即时引导。Rita 把单独点名用于安排下一棒，避免打断当前输出。
- [Multica](https://github.com/multica-ai/multica/blob/main/apps/docs/content/docs/agents.mdx) 把成员指派、评论点名和私聊分开。Rita 让拖放和单独点名共享同一选择，显示接手人。
- [VS Code](https://code.visualstudio.com/docs/agent-customization/custom-agents) 支持在本轮结束时提供带上下文的交接选项。Rita 允许在本轮结束前先选人。
- [Orca](https://github.com/stablyai/orca/blob/main/docs/site/content/docs/cli/orchestration.mdx) 通过任务、派发和决策关口管理多位执行者。Rita 在运行时保留这些约束，聊天区只显示与下一步有关的信息。
- [AG2](https://classic.docs.ag2.ai/0.14.1/docs/user-guide/advanced-concepts/groupchat/groupchat/) 提供手动、轮转和自动等下一位发言者选择方式。Rita 默认沿用原计划，用户需要时才调整。

以上依据为公开文档。未核实这些产品提供与 Rita 相同的拖图标交接手势。

## CLI 和 Swift SDK

`plan` 只在本地解析，不启动服务或模型。其他 `relay` 命令通过当前用户的 Unix socket 连接运行中的新版 Rita 桌面端。先在项目中创建群聊并配置成员和模型。独立无界面管线继续使用 `rita run --config pipeline.json`。

```bash
goal='Claude 和 Antigravity 讨论文档三轮，GPT 和 WorkBuddy 开发两轮'
rita relay plan "$goal"
rita relay threads
# 将 THREAD 设为目标群聊的 id
rita relay start "$THREAD" "$goal"
rita relay status "$THREAD"
rita relay next "$THREAD" workbuddy
# 在交接前撤回本次指定
rita relay next "$THREAD" cancel
```

`start` 发起实际执行，开发成员可按原工作流权限写入。启动不会发送输入框草稿或附件。未识别分工、成员不可用、需要确认或已有任务时请求会被拒绝。启动响应只确认已接受，使用 `status` 查询进度。连接超时后先查询状态，避免重复发起。

并行只读审阅直接在目标群发起，成员各自回复后，群内排序第一的在线参与者汇总。也可以写「最后由 Claude 汇总」。并行任务不支持 `next`，本次状态保留到下一次运行或桌面端退出。群成员及顺序由桌面端解析，本地 `plan` 只预览顺序接力与讨论。

```bash
rita relay start "$THREAD" '@Codex @DeepSeek Harness 并行只读审阅，各给一条建议'
rita relay status "$THREAD"
```

Swift Package 使用 `RitaProtocol` 和 `RitaRuntime` 两个库。以下示例与上面的 CLI 启动方式任选其一。

```swift
import RitaProtocol
import RitaRuntime

func start(threadID: String, goal: String) async throws -> RelaySelection {
    let client = RitaRelayClient()
    let state = try await client.start(threadID: threadID, prompt: goal)
    if state.candidates.contains(.workbuddy) {
        return try await client.choose(.workbuddy, for: state)
    }
    return state
}
```

用 `RelayLifecycle.parseIntent(from:)` 预览，用 `client.threads()` 列出会话，用 `client.status(threadID:)` 获取快照。快照中 `active` 为执行成员，`candidates` 为可选成员，`next` 为手动指定。传入 `nil` 可取消。轮次、运行或指定发生变化后，旧快照会收到冲突错误，重新查询后再决定。三轮双人并行讨论加两轮双人串行开发，共七个调度步骤、十次成员执行。
