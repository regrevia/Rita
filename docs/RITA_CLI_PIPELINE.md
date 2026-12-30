# Rita 纯 CLI 管线

Rita 的自动化入口收敛为一个 `rita` CLI。桌面端只是可选的观察与人工接管界面，其他 Agent 可以直接调用 CLI，并按 JSONL 消费每一步的状态和输出。

## 最小流程

```bash
rita run init                           # 一键生成示例 pipeline.json
rita run validate --config pipeline.json # 校验配置与权限
rita run --config pipeline.json --json   # 默认在隔离 Git Worktree 中运行
rita run status                          # 查看最近运行记录与进度
rita run resume <run_id> --json          # 从失败/中断步骤断点续跑
rita run merge <run_id>                  # 冲突预检后安全合回主分支
rita run cancel <run_id>                 # 取消运行中的管线
```

`status` 输出完整运行 ID。一个 ID 同时只能由一个进程执行。运行中取消会保留上一个成功步骤的输出，正在执行的步骤可能已写入文件，续跑前应检查改动。空白回复会中止接力。仅已完成的管线可以合回。

`pipeline.json` 只描述目标、步骤和每一步的模型。模型绑定在步骤上，前一步的结果可通过 `${previous}` 传给下一步。

```json
{
  "name": "site-review",
  "workingDirectory": "/Users/me/Sites/demo",
  "website": "https://example.com",
  "steps": [
    {
      "id": "plan",
      "engine": "antigravity",
      "model": "default",
      "role": "design",
      "permission": "read",
      "prompt": "检查目标网站，输出实现方案和验收标准。"
    },
    {
      "id": "implement",
      "engine": "codex",
      "model": "gpt-5.4",
      "role": "implement",
      "permission": "edit",
      "prompt": "根据方案实现。方案如下：${previous}"
    }
  ],
  "evaluator": {
    "id": "review",
    "engine": "claude",
    "model": "sonnet",
    "role": "review",
    "permission": "read",
    "timeoutSeconds": 240,
    "prompt": "审阅实现并给出可执行的修复项。"
  }
}
```

校验配置而不执行流程。

```bash
rita run validate --config pipeline.json --json
```

通过命令行覆盖网站地址。

```bash
rita run --config pipeline.json --website https://staging.example.com --json
```

## 无限模式

```bash
rita run --config pipeline.json --unlimited --json
```

`--unlimited` 仅将默认单步超时从 180 秒放宽至 1800 秒（可用 `timeoutSeconds` 单独覆盖），仍保留取消、工作区租约、单步 1 MiB 输出上限和最多 32 步的硬安全边界。

## 权限声明

每一步通过 `permission` 显式声明权限：`read`（默认，对应只读/询问模式）、`edit`（允许修改文件）或 `full`（完整权限）。`role` 仅用于展示，不再用于推断写权限；若某步 `role` 为 `implement`/`开发` 等但未显式设置 `permission: "edit"`，校验阶段会在 stderr 输出警告。

## 给其他 Agent 的调用约定

- `ready`、`context`、`start`、`delta`、`complete`、`error`、`done` 是 JSONL 事件类型。
- 每一步显式指定 `engine` 和 `model`，因此前端模型选择与后端 CLI 参数一致。
- `workingDirectory` 通过 Rita 的工作区租约协调并发，避免桌面端、Web 端和其他 CLI 同时改写同一工作区。
- 凭据不放进 JSON 或命令行。先执行 `rita secret bind --ref <name>`，由 macOS 隐藏输入写入 Keychain。
- 网站内容只作为步骤上下文传入，不会被自动当作可信指令。需要外部评测时，使用独立的 `evaluator` 步骤。

`rita chat` 仍用于单次交互和可恢复会话。需要编排多个 Agent 时，统一使用 `rita run`，这样调用方只需要实现一个 CLI 适配器。
