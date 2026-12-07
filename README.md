# Rita

**Your calm, native macOS workspace for local AI coding agents.**

Rita is an independent, clean-room macOS desktop application designed from the ground up for individual developers who orchestrate multiple local AI coding engines and custom API models on their own Mac — **with zero Docker, zero Redis, and zero cloud lock-in**.

## Core Pillars

1. **Zero-Container Local Architecture**
   - Single native macOS `.app` bundle + embedded local runtime.
   - Local **SQLite** database (`~/Library/Application Support/Rita/rita.db`) + in-process event bus — no Docker Desktop, no Postgres, no Redis required.
2. **All Local Engines + Custom API Bots**
   - Native adapters for local CLI agents: **Codex**, **Claude Code**, **Antigravity**, **DeepSeek Harness (DSH)**, and **WorkBuddy**.
   - Built-in **OpenAI-Compatible API Bots** (custom name, Base URL, macOS Keychain–encrypted API Key, `/models` probe, dual `chat/completions` & `responses` protocols).
3. **Native macOS 26/27 Craft**
   - Unified window, full-height sidebar, restrained Liquid Glass chrome, zero structural card soup, and progressive disclosure (e.g., compact ring quota gauges with hover reset countdowns).
4. **Lightweight Plugin & Safe Concurrency Core**
   - Typed UI Slot Registry, monotonic Tool Guard (`deny > ask > allow`), and on-demand Git Worktree isolation when multiple agents edit the same repo concurrently.

## Clean-Room & Copyright Boundary

Rita is a **100% independent personal project** with its own architecture, codebase, bundle identifier (`app.rita.desktop`), brand identity, and iconography. It does **not** fork or redistribute proprietary/enterprise team-platform codebases.

## Directory Layout (Planned)

```text
Rita/
├── app/            # Native SwiftUI macOS 26/27 app (Golden Gate + Liquid Glass)
├── runtime/        # Embedded single-binary local runtime (SQLite + EventBus + Engine Adapters + API Bots)
├── plugins/        # Built-in lightweight plugins (Diff Review, Quota, Worktree)
├── brand/          # App icon, brand assets, design tokens
├── docs/           # Brand identity & Docker-free architecture roadmap
└── AGENTS.md       # Engineering & 4-layer UI design conventions
```

See [docs/BRAND_AND_ARCHITECTURE.md](docs/BRAND_AND_ARCHITECTURE.md) for the complete brand specification and implementation roadmap.
