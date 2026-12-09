<p align="center">
  <img src="brand/rita-icon.png" width="112" alt="Rita App Icon" />
</p>

# Rita

[![License: MIT](https://img.shields.io/badge/License-MIT-black.svg)](LICENSE)
[![Platform: macOS 15+](https://img.shields.io/badge/macOS-15%2B-black.svg)](#requirements)
[![Swift 6](https://img.shields.io/badge/Swift-6-black.svg)](#quick-start)

**AI coding agents can rewrite your workspace state. Rita lets you undo it.**

Rita is a lightweight, zero-Electron, zero-Docker personal multi-agent workbench for local coding CLIs (**Claude Code**, **Codex**, **Antigravity**, **DeepSeek Harness**, **WorkBuddy**) and custom API agents.

Built on a single-process Swift runtime + SQLite WAL, Rita pairs a **native macOS 15+ SwiftUI desktop app** (with Liquid Glass on macOS 26/27) with a **zero-dependency local Web UI** (`rita web`) served from the exact same live runtime.

---

## Why Rita?

Most multi-agent GUIs either wrap heavy Electron renderers around dozens of terminals or let agents mutate local workspace state blindly. Rita focuses on three concrete engineering guarantees:

1. **Transactional, Undoable Workspace State (`State over Action`)**
   - Workspace metadata, pinned threads, model preferences, room participants, and plugin toggles live in a single authoritative `workspace_state` table with monotonic `revision` tracking, `BEGIN IMMEDIATE` optimistic locking, human-priority leases, and an append-only `state_audit` log.
   - Any agent patch (`rita state patch`) can be reversed atomically via `rita state undo` with row-level preconditions — and never silently deletes human-created threads or plugin data.
2. **Lightweight Multi-Agent Project Rooms & Diff-Grounded Handoffs**
   - Every workspace thread is a collaborative room: `@Claude @Codex` dispatches agents in parallel on one shared timeline, each keeping its own incremental watermark and session epoch (`thread_sessions` with `WHERE state = 'active'` partial unique index).
   - Handoffs pass compact working-tree ground truth (`branch` + `git status --short` + `git diff --stat`) instead of bloated chat transcripts, letting each coding agent use its own native tools.
   - Isolated Git Worktree workers support non-destructive 3-way conflict preflight (`git merge-tree --write-tree`) and one-step merge-back + cleanup.
3. **Zero-Electron Footprint & Out-of-Process Plugin Kernel**
   - Zero Docker, zero Redis, zero `node_modules`. Cold starts in under a second with single-process actor concurrency.
   - Plugins run out-of-process over stdio JSON-RPC 2.0 with topological dependency resolution, explicit capability permissions, and zero idle background processes.

---

## Enforced Security & Governance Boundaries

Rita explicitly distinguishes what the runtime **enforces in code** vs. what is **delegated to the underlying CLI**:

| Guarantee | Mechanism | Enforced by Rita Runtime? |
|---|---|---|
| **Zero Secret Exposure to Subprocesses** | `CLIRunner.sanitizedEnvironment` strict allowlist strips `RITA_*` and provider API keys; secrets stay in OS Keychain (`SecretBroker`) | **Yes (Enforced)** |
| **Bot `RULES.md` Tamper Rejection** | SHA-256 checksum verified fail-closed before every Bot turn (`BotHomeManager`) | **Yes (Enforced)** |
| **Single Active Session per `(Thread, Agent)`** | SQLite partial unique index `ux_active_session WHERE state = 'active'` | **Yes (Enforced)** |
| **Human Priority over Agent Leases** | `actor == "human"` always preempts active Agent leases; Agents cannot steal leases (`409 lease_held`) | **Yes (Enforced)** |
| **Loopback-Only LocalServer** | UDS `0600` / `127.0.0.1`, DNS-rebinding `Host` check, `1 MB` body cap, `5s` timeout, constant-time Bearer auth | **Yes (Enforced)** |
| **Plugin `Tool Guard` & Permissions** | Applies to Rita plugin `tool/*` RPCs (`PluginHost` + `PluginPermissionGuard`) | **Yes (Plugins only)** |
| **CLI Engine Permission Flags** | Maps `BotPermissionMode` (`ask` / `accept_edits` / `full`) to Claude `--permission-mode` & Codex `--sandbox` / `--full-auto` | **Passed to CLI** (interactive mid-run tool approval UI is not yet supported in `-p` headless mode) |

---

## Architecture

- **Headless Single-Process Runtime (`RitaRuntime`)**: SQLite WAL (14 core tables), `EventBus` SSE, `SessionLifecycle`, `BotHomeManager`, `WorktreeManager`, `PluginHost`, `LocalServer`.
- **First Frontend (`RitaApp`)**: Native macOS 15+ SwiftUI desktop shell (automatically enables Liquid Glass on macOS 26/27).
- **Second Frontend (`web/`)**: Pure vanilla HTML/CSS/ES Modules served locally via `rita web` (or embedded inside `Rita.app` on `127.0.0.1:4789`), sharing the exact same live runtime and SSE event stream.

---

## Requirements

- **macOS 15.0+** (Apple Silicon; native Liquid Glass automatically activates on macOS 26/27)
- **Swift 6.0+ / Xcode 16+**
- One or more local coding CLIs installed (`claude`, `codex`, `agy`, `dsh`, `workbuddy`) or any OpenAI/Anthropic-compatible API endpoint.

---

## Quick Start

```bash
git clone https://github.com/regrevia/Rita.git
cd Rita

# Run lint & full test suite (27+ suites)
./scripts/ui-guard-lint.sh
swift test

# Build & install native macOS app to ~/Applications/Rita.app + CLI to ~/.local/bin/rita
./scripts/deploy-local.sh --launch
```

### CLI & Headless Web Usage

```bash
# Inspect detected local coding agents & live quotas
rita agents
rita quota

# Authoritative workspace state engine (dump / dry-run patch / atomic undo)
rita state schema
rita state dump
rita state undo

# Launch the zero-dependency local Web frontend
rita web --port 4789
```

---

## Documentation

- [Security Policy](SECURITY.md)
- [Secret Security & Brokering](docs/SECRET_SECURITY.md)
- [Runtime Protocol](docs/PROTOCOL.md)
- [Architecture & Design System](docs/BRAND_AND_ARCHITECTURE.md)

## License

MIT © 2026 regrevia
