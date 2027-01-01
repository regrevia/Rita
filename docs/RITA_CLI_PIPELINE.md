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
- 指定 `threadID` 时，省略 `workingDirectory` 会沿用会话所属项目的根目录。找不到会话或目录不匹配时，管线会停止。使用 `verify` 时仍须填写绝对路径。
- 新管线保存解析后的绝对路径，切换终端目录后恢复仍使用原工作区。Rita 通过 Git 工作区租约协调桌面端、Web 端和 CLI 的写入。
- 每步的回复、执行结果和恢复位置一起保存。保存失败后，`resume` 会从未保存的步骤重试。若该步骤已改动文件或调用外部服务，先核对实际结果，避免重复操作。
- 凭据不放进 JSON 或命令行。先执行 `rita secret bind --ref <name>`，由 macOS 隐藏输入写入 Keychain。
- 网站内容只作为步骤上下文传入，不会被自动当作可信指令。需要外部评测时，使用独立的 `evaluator` 步骤。

`rita chat` 仍用于单次交互和可恢复会话。需要编排多个 Agent 时，统一使用 `rita run`，这样调用方只需要实现一个 CLI 适配器。

## 插件验收

在管线顶层添加可选的 `verify`。它在所有 Agent 步骤和可选的 `evaluator` 结束后运行，不调用额外模型。未配置时沿用原流程。

例如，让 Codex 制作分镜清单，Claude Code 审阅，再让 [artifact-check](../plugins/artifact-check) 检查 JSON 文件。示例只验证文件是 1 MiB 以内的非空 JSON 对象，内容质量仍由审阅者判断。

```json
{
  "workingDirectory": "/absolute/path/to/project",
  "steps": [
    {"id":"write","engine":"codex","permission":"edit","prompt":"把三镜头的产品介绍写进 storyboard.json，顶层用对象。提交该文件，简述结果。"},
    {"id":"review","engine":"claude","prompt":"阅读 storyboard.json，检查镜头衔接。上一步反馈为 ${previous}"}
  ],
  "verify": {"plugin":"artifact-check","tool":"json_object","artifact":"storyboard.json"}
}
```

把 `workingDirectory` 换成目标 Git 仓库根目录的绝对路径。将示例插件目录复制进目标项目的 `plugins/` 并提交，或安装到用户插件目录。先审阅插件代码，再在目标项目执行以下命令。

```bash
rita plugins list
rita plugins enable artifact-check
rita run validate --config pipeline.json
rita run --config pipeline.json --json
```

- `validate` 检查配置、插件身份与工具授权，不启动模型或插件。使用原目录执行需显式选择 `--in-place`。文件路径相对于执行目录，拒绝绝对路径、父目录跳转和符号链接。
- 看到 `verify` 表示验收开始，`verified` 表示通过。失败时返回 `error`，运行进入 `needs_human`。用 `rita run status <run_id>` 找到工作树，在其中修正并提交文件，执行 `rita run resume <run_id> --json`。已完成的模型步骤不会重跑。桌面会话保留验收记录，模型续聊不回放该记录。
- `rita run merge <run_id>` 要求验收文件已跟踪、工作树干净，还会重新调用插件检查待合回的分支提交。验收针对该提交，不覆盖与主分支合并后产生的新内容。

### 编写验收工具

在 `plugin.json` 的 `tools` 中声明 `pipeline_verifier: true`，在 `tool_rules` 中明确允许该工具。`ask` 和 `deny` 都会阻止自动执行。显式启用绑定入口路径、入口文件内容和清单，变更后需复核并重新启用。插件以本机用户身份运行，独立进程没有文件系统沙箱，依赖文件也不在上述绑定范围内。只启用可信的只读、可重复执行工具。

Rita 通过标准输入发送 JSON-RPC 2.0 请求。参数只包含交付文件的绝对路径。标准输出在 5 秒内返回一条不超过 64 KiB 的响应，回传请求 ID，只有布尔值 `true` 通过。

```json
{"jsonrpc":"2.0","id":1,"method":"tool/json_object","params":{"artifact":"/workspace/storyboard.json"}}
{"jsonrpc":"2.0","id":1,"result":{"passed":true}}
```

在 Rita 源码根目录运行离线验收，使用临时 Git 仓库、模拟引擎与真实示例插件。

```bash
swift build --product rita
python3 scripts/check-pipeline.py "$(swift build --show-bin-path)/rita"
```
