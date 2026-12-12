<p align="center">
  <img src="brand/rita-icon.png" width="112" alt="Rita App Icon" />
</p>

<h1 align="center">Rita</h1>

<p align="center">
  <strong>The lightest, sharpest multi-agent workbench a solo developer can actually use.</strong><br/>
  <strong>Rita 是个人能用到最轻便、最好用的多 Agent 工作台。</strong>
</p>

<p align="center">
  <a href="#english">English</a> &nbsp;·&nbsp; <a href="#简体中文">简体中文</a>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-black.svg" alt="License: MIT" /></a>
  <a href="https://github.com/regrevia/Rita/releases/tag/v0.1.0"><img src="https://img.shields.io/badge/Release-v0.1.0-black.svg" alt="Release v0.1.0" /></a>
  <img src="https://img.shields.io/badge/macOS-15%2B-black.svg" alt="macOS 15+" />
  <img src="https://img.shields.io/badge/Binary-2.4%20MB-black.svg" alt="2.4 MB Native Binary" />
  <img src="https://img.shields.io/badge/Swift-6-black.svg" alt="Swift 6" />
</p>

---

<a id="english"></a>

## English

> **2.4 MB native Swift binary. Zero Electron. Zero Docker. Zero Redis. Zero bloated "virtual company" theater.**  
> **AI coding agents can rewrite your workspace state. Rita lets you undo it.**

Other multi-agent tools want you to babysit a 250 MB Electron browser, Docker containers, Kanban boards, and fake email inboxes just to run two coding CLIs.  
**Rita throws all of that away.**

Built on a single-process **Swift 6 runtime + SQLite WAL (15 core tables)**, Rita unifies **Claude Code**, **Codex**, **Antigravity**, **DeepSeek Harness**, **WorkBuddy**, and custom API agents inside a calm **native macOS 15+ SwiftUI app** (with native Liquid Glass on macOS 26/27) plus a **zero-dependency local Web UI** (`rita web`).

### Why Rita Hits Different

1. **Natural-Language Multi-Agent Relay (Zero Flowcharts, Zero YAML)**
   - Just write what you want in plain language: *"Build login auth — Codex implements, Claude Code reviews."*
   - Agents take turns inside **one clean conversation stream**, share one isolated Git Worktree serially, respect a hard `max_rounds` cap and per-round wall-clock deadlines, and let **you chime in or pause at any second** (`generation += 1` immediately kills the running OS child process).
2. **Transactional, Undoable Workspace State (`State over Action`)**
   - Workspace metadata, pinned threads, model preferences, room members, and plugin toggles live in one authoritative `workspace_state` table with monotonic `revision` optimistic locking (`BEGIN IMMEDIATE`), human-priority short leases, inverse-operation `rita state undo`, and an append-only `state_audit` log.
3. **Non-Destructive Git Worktree Merge-Back**
   - Isolated worktree changes go through dirty main-tree refusal, 3-way conflict preflight (`git merge-tree --write-tree`), and automatic `git merge --abort` rollback protection before touching your main branch.
4. **Standalone Multi-Session Direct Agents + Collaborative Project Rooms**
   - Expand any Agent in the sidebar to spin up unlimited independent sessions (1:1 mapped to `thread_sessions` with `--resume` and automatic dated sandboxes under `~/Documents/Rita/<agent>/YYYY-MM-DD/<id>`), or collaborate across multiple agents inside any Git workspace.
   - Auto-resolves CC-Switch third-party `custom` Codex providers (`/models` & `models_cache.json`) without touching your local config.
5. **2.4 MB Native Speed & Out-of-Process Plugin Kernel**
   - Cold-starts in under a second. Plugins run out-of-process over stdio JSON-RPC 2.0 with dependency resolution and explicit capability permissions.

### Enforced vs. Delegated Boundaries

Rita states plainly what the runtime **enforces in code** vs. what is **delegated to the underlying CLI**:

| Guarantee | Mechanism | Enforced by Rita Runtime? |
|---|---|---|
| **Zero Secret Exposure to Subprocesses** | `CLIRunner.sanitizedEnvironment` allowlist strips `RITA_*` and provider keys; secrets stay in macOS Keychain (`SecretBroker`) | **Yes (Enforced)** |
| **Bot `RULES.md` Tamper Rejection** | Fail-closed SHA-256 checksum verified before every Bot turn (`BotHomeManager`) | **Yes (Enforced)** |
| **Single Active Session & Relay Locks** | SQLite partial unique indexes (`ux_active_session`, `ux_active_relay_per_thread`) + startup stale recovery | **Yes (Enforced)** |
| **Human Priority & Real Process Kill** | Human always preempts Agent leases; interrupting a relay terminates the real OS child PID | **Yes (Enforced)** |
| **Atomic Worktree Merge Protection** | Dirty main-tree refusal + `git merge-tree --write-tree` preflight + `git merge --abort` rollback | **Yes (Enforced)** |
| **Loopback-Only LocalServer** | UDS `0600` / `127.0.0.1`, DNS-rebinding `Host` check, `1 MB` body cap, `5s` timeout, constant-time Bearer auth | **Yes (Enforced)** |
| **Plugin `Tool Guard` & Permissions** | Applies to Rita plugin `tool/*` RPCs (`PluginHost` + `PluginPermissionGuard`) | **Yes (Plugins only)** |
| **CLI Engine Permission Flags** | Maps `ask` / `accept_edits` / `full` to Claude `--permission-mode` & Codex `--sandbox` / `--full-auto` | **Passed to CLI** (interactive mid-run tool approval UI is not yet supported in `-p` headless mode) |

### Quick Start (macOS 15+, Apple Silicon)

Download the latest `2.4 MB` build from **[Releases](https://github.com/regrevia/Rita/releases/tag/v0.1.0)** (first launch: Right-click `Rita.app` → Open), or build from source:

```bash
git clone https://github.com/regrevia/Rita.git
cd Rita

# Lint & test suite (43 tests: 33 runtime + 10 app)
./scripts/ui-guard-lint.sh
swift test

# Build, sign & install ~/Applications/Rita.app + ~/.local/bin/rita
./scripts/deploy-local.sh --launch
```

```bash
rita agents          # Inspect local coding CLIs & live status
rita quota           # Check live quotas
rita state dump      # Dump authoritative workspace state
rita state undo      # Atomically undo the last agent workspace change
rita web --port 4789 # Launch the zero-dependency local Web frontend
```

---

<a id="简体中文"></a>

## 简体中文

> **2.4 MB 原生 Swift 应用。零 Electron，零 Docker，零 Redis，拒绝笨重的“虚拟公司”过家家。**  
> **AI Coding Agent 可以改写你的工作台状态，而 Rita 让你随时一键撤回。**

市面上的多 Agent 工具要么套着 250 MB 的 Electron 壳子，要么逼个人开发者配 Docker、看板、邮箱和几十个复杂模板。  
**Rita 把这些包袱全部砍掉——只为做个人开发者能用到最轻便、最好用的多 Agent 工作台。**

基于单进程 **Swift 6 运行时 + SQLite WAL（15 张核心表）**，Rita 把 **Claude Code**、**Codex**、**Antigravity**、**DeepSeek Harness**、**WorkBuddy** 与自定义 API Agent 收拢进一个极速的 **macOS 15+ 原生 SwiftUI 桌面端**（macOS 26/27 自动启用 Liquid Glass），同时附带同源 **零依赖本地 Web 端**（`rita web`）。

### 为什么 Rita 更好用？

1. **自然语言轻接力工作流（零流程图、零 YAML）**
   - 直接说人话即可编排协作：例如 *「开发登录模块，Codex 实现，Claude Code 审阅」*。
   - 多个 Agent 在**同一条干净的对话流**里轮流发言、共享同一棵隔离 Git Worktree 串行读写；内置轮次上限、单轮超时熔断与防空转检测，**你随时可以打字插嘴或暂停接管**（立即终止底层真实 OS 子进程，绝不空烧 Token）。
2. **可撤回的事务级状态引擎（`State over Action`）**
   - 工作区、置顶、模型偏好、群聊成员与插件状态全部收敛至唯一权威表 `workspace_state`，具备 `BEGIN IMMEDIATE` 乐观锁、人类优先短租约、逆操作级 `rita state undo` 与只追加 `state_audit` 审计日志。
3. **主分支零污染的 Git Worktree 合回闭环**
   - 隔离 Worktree 改动在合回前自动执行：主工作区脏文件拦截 → `git merge-tree --write-tree` 非破坏性冲突预检 → 失败自动 `git merge --abort` 回滚保护。
4. **独立多会话 Agent 体验 + 项目级协作工作区**
   - 侧栏点击任意 Agent 即可展开/创建多个互相隔离的独立对话（1:1 映射 `thread_sessions` 与 `--resume`，未指定目录时自动分配 `~/Documents/Rita/<agent>/YYYY-MM-DD/<id>` 隔离目录），直接在 Rita 里替代各家独立客户端；
   - 原生兼容 **CC-Switch 第三方 `custom` 渠道**（自动识别占位模型并从 `/models` 或 `models_cache.json` 解析真实可用模型，不改写你的本机配置）。
5. **原生 2.4 MB 秒开 + 进程外插件内核**
   - 冷启动小于 1 秒；插件通过 stdio JSON-RPC 2.0 进程外运行，支持拓扑依赖解析与显式权限门控，闲置零后台常驻。

### 快速开始（macOS 15+，Apple Silicon）

直接前往 **[GitHub Releases](https://github.com/regrevia/Rita/releases/tag/v0.1.0)** 下载 `2.4 MB` 安装包（首次打开请右键 `Rita.app` → 打开），或源码一键编译安装：

```bash
git clone https://github.com/regrevia/Rita.git
cd Rita

# 运行 UI-Guard 检查与全部 43 项单元测试（33 项 Runtime + 10 项 App）
./scripts/ui-guard-lint.sh
swift test

# 编译、签名并安装至 ~/Applications/Rita.app 与 ~/.local/bin/rita
./scripts/deploy-local.sh --launch
```

---

## Documentation / 文档

- [Security Policy](SECURITY.md)
- [Secret Security & Brokering](docs/SECRET_SECURITY.md)
- [Runtime Protocol](docs/PROTOCOL.md)
- [Architecture & Design System](docs/BRAND_AND_ARCHITECTURE.md)

## License

MIT © 2026 regrevia
