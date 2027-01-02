<p align="center">
  <img src="brand/rita-icon.png" width="112" alt="Rita App Icon" />
</p>

<h1 align="center">Rita</h1>

<p align="center">
  <strong>让不同 Agent 在同一项目里分工、交接，由插件验收交付物。</strong><br/>
  <strong>Coordinate agents across providers and verify their work with plugins.</strong>
</p>

<p align="center">
  <a href="#简体中文">简体中文</a> &nbsp;·&nbsp; <a href="#english">English</a>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-black.svg" alt="License: MIT" /></a>
  <a href="https://github.com/regrevia/Rita/releases/latest"><img src="https://img.shields.io/github/v/release/regrevia/Rita" alt="Latest release" /></a>
  <img src="https://img.shields.io/badge/macOS-15%2B-black.svg" alt="macOS 15+" />
  <img src="https://img.shields.io/badge/Swift-6-black.svg" alt="Swift 6" />
</p>

---

<a id="简体中文"></a>

## 简体中文

**在 Mac 上用群聊分工，用 CLI 复用流程，用插件检查交付文件。**

基于单进程 **Swift 6 运行时 + SQLite WAL**，Rita 把 **Claude Code**、**Codex**、**Antigravity**、**DeepSeek Harness**、**WorkBuddy** 与自定义 API Agent 收拢进一个原生 **macOS 15+ SwiftUI 工作台**（macOS 26/27 自动启用 Liquid Glass），同时提供统一 CLI 管线（`rita run`）与零依赖本地 Web 端（`rita web`）。

> **工具权限**　桌面普通对话和 CLI 对话默认使用引擎的最高权限，可能无确认执行命令、联网及修改项目外文件。只在可信工作区使用。明确只读时请指定「只读」或使用 CLI 只读选项。独立 Git 工作树不提供系统隔离。

自定义 API Agent 默认仅对话。在 Mac 侧栏右键选择「编辑 Agent」，可改为逐次确认或全自动。支持工具调用的模型可在桌面单聊或群内单独点名时请求列目录、读文件、执行终端命令。工具结果会发给模型服务商。全自动使用当前 Mac 用户权限，无虚拟机隔离。每条命令限时 120 秒，输出最多 32 KiB，每次回复最多调用 32 个工具。

### 核心体验

1. **一句话跨 Agent 协作与圆桌讨论（零流程图、零 YAML）**
   - 多人群聊直接发送普通文字，支持只读讨论的在线成员可独立回应或保持沉默，每位收到消息的成员都可能消耗额度。用 `@Codex` 指定回答者，`@所有人` 邀请全部在线引擎。
   - 在空闲群聊输入 `Claude 先审阅，Codex 再修复`，发送前可看到分工和顺序。输入 `大家讨论一下架构` 可邀请全群，成员均支持只读时直接开始。输入 `@Claude @Codex 各自评价` 可并行回答。
   - 群聊里支持按项目会话勾选参与 Agent，并行 `@` 时谁先吐字谁先出现，底部实时显示正在输入的 Agent；随时可打字插嘴或暂停接管（立即终止真实 OS 子进程）。
   - 工具栏自带**会话 Token 统计饼图**，随时看清各成员消耗占比。
2. **AI 原生检查器与极客快捷交互**
   - 内置 AI 浏览器支持**一键截屏发给 Agent**、**一键提取网页正文给 Agent**，并可随时切换本机 Chrome 镜像。
   - 支持直接拖入文件/图片附件；附件右键内置 `dsh-chat-link-actions` 风格动作，支持**自定义打开应用**（Cursor / VS Code / Zed / 任意 `.app`）。
3. **主分支零污染的 Git Worktree 与事务状态**
   - 写代码任务默认在隔离 Worktree 中执行，合回前自动执行主树脏文件拦截、`git merge-tree --write-tree` 冲突预检与失败回滚保护。
   - 工作区元数据集中存于 `workspace_state`（乐观锁 + `rita state undo` + 审计日志）。**撤销边界**：`rita state undo` 仅撤销工作区元数据；源码回退依赖 Git 检查点（仅恢复已跟踪路径）。
4. **内置可选插件市场（默认关闭，零打扰）**
   - 在设置中开启**插件市场**，可离线安装[五款只读面板](docs/PLUGIN_DEVELOPMENT.md#安装只读面板)。安装后需手动启用。[社区索引](https://github.com/regrevia/rita-market)中的其他项目提供源码链接。

   - 在项目聊天中发送 `/plugin release-list 做一份发布清单`，生成默认停用的静态面板。
   - [开发插件](docs/PLUGIN_DEVELOPMENT.md)可从「插件 → … → 开发者模式」或项目根目录的 `rita plugins init hello-panel` 开始。
   - CLI 支持[插件验收](docs/RITA_CLI_PIPELINE.md#插件验收)。修正交付文件后可单独重跑验收，保留前面各步的模型输出。

### 快速开始（macOS 15+，Apple Silicon）

前往 **[GitHub Releases](https://github.com/regrevia/Rita/releases/latest)** 下载 main 自动构建的 Apple Silicon 安装包，采用临时签名，未经 Apple 公证（首次打开请右键 `Rita.app` → 打开），或源码一键编译安装：

```bash
git clone https://github.com/regrevia/Rita.git
cd Rita

# UI-Guard 检查与全部 Swift 测试
./scripts/ui-guard-lint.sh
swift test

# 编译、签名并安装至 ~/Applications/Rita.app 与 ~/.local/bin/rita
./scripts/deploy-local.sh --launch
```

```bash
rita agents                               # 检查本机已就绪 CLI
rita quota                                # 查看各家额度
rita relay threads                        # 列出桌面端项目会话
rita relay plan "Codex 实现，Claude 审阅"  # 只预览分工
rita run init                             # 生成示例 pipeline.json
rita run --config pipeline.json --json    # 在隔离 Worktree 中执行多 Agent 管线
rita run status / resume / merge          # 查看进度、断点续跑、预检合回
rita state undo                           # 撤销上一次工作区元数据变更
rita web --port 4789                      # 启动零依赖本地 Web 端
```

**Windows 网页端**　先在 Mac 启动 Rita，或在解压后的 CLI 目录运行上面的 Web 命令。若已有访问 Mac 的 SSH 权限，在 Windows PowerShell 执行以下命令，将用户名和主机名替换为自己的配置。

```powershell
ssh -N -L 127.0.0.1:4789:127.0.0.1:4789 mac-user@mac-host
```

保持终端打开，在 Edge 或 Chrome 访问 http://127.0.0.1:4789 。用 Ctrl+Alt+N 新建会话，Ctrl+Alt+K 打开命令面板。项目文件、Agent 和命令都在 Mac 上运行。只在可信电脑使用，不要公开转发端口。关闭 SSH 即断开访问。

[群聊交接、自然语言工作流与 Swift SDK](docs/AGENT_HANDOFF.md)

---

<a id="english"></a>

## English

> **Tool access**　Regular desktop and CLI chats default to full engine access. Commands, network requests and writes outside the project may run without confirmation. Use trusted workspaces only. Git worktrees do not sandbox processes.

**Coordinate agents across providers and verify their work with plugins.**

Built on a single-process **Swift 6 runtime + SQLite WAL**, Rita brings **Claude Code**, **Codex**, **Antigravity**, **DeepSeek Harness**, **WorkBuddy**, and custom API agents into a calm **native macOS 15+ SwiftUI workbench** (with Liquid Glass on macOS 26/27), paired with a unified CLI pipeline (`rita run`) and a zero-dependency local Web UI (`rita web`).

### Highlights

1. **Natural-Language Multi-Agent Workflows & Round-Table Discussions**
   - Preview the order in an idle group chat with `Claude review then Codex fix`. Use `everyone discuss the architecture` for a read-only discussion or `@Claude @Codex compare these options` for parallel replies.
   - Pick participating agents per project thread, stream first-output-first with live typing indicators, inspect live **session token breakdown pie charts**, and interrupt or chime in at any moment (terminating the real OS child process).
2. **AI-Native Inspector & Fast Geek Ergonomics**
   - Built-in AI browser with **one-click page snapshot to chat**, **DOM text extraction to chat**, and optional local Chrome mirror.
   - Drag-and-drop attachments with `dsh-chat-link-actions`-style right-click menus and **custom Open-With macOS apps** (Cursor, VS Code, Zed, or any `.app`).
3. **Isolated Git Worktrees & Transactional Workspace State**
   - Coding tasks run inside isolated Git worktrees with dirty main-tree refusal, `git merge-tree --write-tree` conflict preflight, and automatic `git merge --abort` rollback.
   - **Undo scope**: `rita state undo` reverses workspace metadata only; source rollback uses Git checkpoints (tracked paths).
4. **Opt-In Built-In Plugin Market (Off by Default)**
   - Send `/plugin release-list Make a release checklist` in project chat to generate a static panel. Review it before enabling.
   - [Create a plugin](docs/PLUGIN_DEVELOPMENT.md) with `rita plugins init hello-panel` or open Developer Mode from the Plugins menu to preview native panels.
   - Use a [verification plugin](docs/RITA_CLI_PIPELINE.md#插件验收) to check a pipeline artifact. Fix the file and resume without rerunning completed agents.
   - Enable **Plugin Market** in Settings to install five bundled read-only panels offline. Enable each panel explicitly after installation. Other [community entries](https://github.com/regrevia/rita-market) link to their source projects.

### Enforced vs. Delegated Boundaries

| Guarantee | Mechanism | Enforced by Rita Runtime? |
|---|---|---|
| **Zero Secret Exposure to Subprocesses** | `CLIRunner.sanitizedEnvironment` allowlist; secrets stay in macOS Keychain (`SecretBroker`) | **Yes (Enforced)** |
| **Bot `RULES.md` Tamper Rejection** | Fail-closed SHA-256 checksum before every Bot turn (`BotHomeManager`) | **Yes (Enforced)** |
| **Single Active Locks & Real Process Kill** | SQLite partial unique indexes + `WorkspaceLease` (`flock`) + real OS child PID termination | **Yes (Enforced)** |
| **Atomic Worktree Merge Protection** | Dirty main-tree refusal + `git merge-tree --write-tree` preflight + `git merge --abort` rollback | **Yes (Enforced)** |
| **Loopback-Only LocalServer** | UDS `0600` / `127.0.0.1`, DNS-rebinding check, `1 MB` cap, constant-time Bearer auth | **Yes (Enforced)** |
| **CLI Engine Permission Flags** | Maps `read`/`edit`/`full` to Claude `--permission-mode` & Codex `--sandbox` | **Passed to CLI** |

### Quick Start (macOS 15+, Apple Silicon)

Download from **[Releases](https://github.com/regrevia/Rita/releases/latest)** (Apple Silicon, ad hoc signed, not notarized. First launch: Right-click `Rita.app` → Open), or build from source:

```bash
git clone https://github.com/regrevia/Rita.git
cd Rita
./scripts/ui-guard-lint.sh && swift test
./scripts/deploy-local.sh --launch
```

---

## 文档 / Documentation

- [插件市场仓库 / Plugin Market](https://github.com/regrevia/rita-market)
- [iPhone 扫码配对与远程会话](ios/README.md)
- [纯 CLI 多 Agent 管线](docs/RITA_CLI_PIPELINE.md)
- [会话模型与供应商额度](docs/MODELS_AND_USAGE.md)
- [本机性能基线](docs/PERFORMANCE_2026-12-13.md)
- [Secret Security & Brokering](docs/SECRET_SECURITY.md)
- [Security Policy](SECURITY.md)

## License

MIT © 2026 regrevia
