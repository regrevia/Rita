# Rita Local Communication & Plugin Protocol (v1)

Rita separates **UI presentation** (`app/`) from **local orchestration** (`runtime/`) through a clean, language-agnostic contract. On macOS, `Rita.app` embeds `RitaRuntime` directly in-process for zero-copy latency while also supporting an optional local Unix Domain Socket / Loopback HTTP+SSE control plane for CLI debugging, automation, and future cross-platform clients (Linux/Windows).

## 1. Transport & Authentication

| Mode | Address / Path | Auth |
| --- | --- | --- |
| **In-Process (Default for macOS `Rita.app`)** | Direct Swift `actor` calls (`RitaRuntimeCore`) | Same process memory space |
| **Unix Domain Socket (Local IPC)** | `~/Library/Application Support/Rita/runtime.sock` (permissions `0600`) | `Authorization: Bearer <token>` |
| **Loopback Debug Mode** | `RITA_RUNTIME_ADDR=127.0.0.1:0` (ephemeral port) | `Authorization: Bearer <token>` |

### Startup Handshake (`rita-runtime` CLI)
When launched as a standalone helper process, `rita-runtime` emits a single JSON line to `stdout`:

```json
{
  "protocol_version": "1",
  "pid": 12345,
  "socket": "/Users/<user>/Library/Application Support/Rita/runtime.sock",
  "addr": "127.0.0.1:54321",
  "token": "<256-bit hex token>",
  "db_path": "/Users/<user>/Library/Application Support/Rita/rita.db"
}
```

When `--watch-stdin` is enabled, `rita-runtime` exits cleanly upon `stdin` EOF to prevent orphan helper processes.

## 2. Environment Variables (`RITA_*`)

| Variable | Description | Default |
| --- | --- | --- |
| `RITA_DATA_DIR` | Root data directory | `~/Library/Application Support/Rita` |
| `RITA_DB_PATH` | SQLite database file path | `$RITA_DATA_DIR/rita.db` |
| `RITA_SOCKET_PATH` | Unix Domain Socket path | `$RITA_DATA_DIR/runtime.sock` |
| `RITA_RUNTIME_ADDR` | Optional TCP loopback bind (`127.0.0.1:0` or `127.0.0.1:PORT`) | unset (UDS only) |
| `RITA_RUNTIME_TOKEN` | Pre-shared bearer token (auto-generated if omitted) | 32-byte random hex |
| `RITA_CLI_CODEX_PATH` | Override path for `codex` binary | auto-detected |
| `RITA_CLI_CLAUDE_PATH` | Override path for `claude` binary | auto-detected |
| `RITA_CLI_ANTIGRAVITY_PATH` | Override path for `agy` binary | auto-detected |
| `RITA_CLI_DSH_PATH` | Override path for `dsh` binary | auto-detected |
| `RITA_CLI_WORKBUDDY_PATH` | Override path for `workbuddy` binary | auto-detected |

## 3. REST Control Plane (`/v1/...`)

All responses use `Content-Type: application/json; charset=utf-8` and ISO-8601 UTC timestamps.

### `GET /v1/health`
Returns runtime status, SQLite WAL status, uptime, and engine summary counts.

### `GET /v1/engines`
Returns cached discovery & health status for all 5 local CLI engines (`codex`, `claude`, `antigravity`, `dsh`, `workbuddy`), including Codex `ccswitch` official-channel detection (`official_chatgpt_via_custom`).

### `POST /v1/engines/probe`
Triggers a fresh concurrent probe of all 5 local CLI engines, persists snapshots to SQLite `agents`, emits `engine.status` events on the EventBus, and returns the updated list.

### `GET /v1/projects` / `POST /v1/projects`
Lists or registers local workspace repositories.

### `GET /v1/threads?project_id=...` / `POST /v1/threads`
Lists or creates conversation threads bound to a project and engine/API bot.

### `GET /v1/api-bots` / `POST /v1/api-bots`
Lists or registers OpenAI-compatible API bots (`chat_completions` or `responses` protocol). API keys are stored exclusively in macOS Keychain (`app.rita.desktop`) and never returned or persisted in SQLite.

## 4. Real-Time Event Stream (SSE)

### `GET /v1/events?topics=engine.status,run.delta,quota.updated`
- `Content-Type: text/event-stream`
- Monotonically increasing numeric `id:` per event
- `event:` matches the topic name
- `data:` is a JSON-encoded `RuntimeEvent` envelope:

```json
{
  "id": 42,
  "topic": "engine.status",
  "thread_id": null,
  "timestamp": "2026-12-07T03:20:00Z",
  "payload": {}
}
```

## 5. Plugin & Typed UI Slot Contract (v1)

- **Built-in Plugins**: Compiled into `RitaRuntime` via Swift protocols, zero IPC overhead.
- **External Plugins (Phase 3)**: Out-of-process JSON-RPC 2.0 over `stdio` or UDS for crash isolation.
- **Typed UI Slots**: Plugins emit declarative descriptors (`metric`, `ringGauge`, `statusBadge`, `diffPreview`, `actionButton`, `stack`) targeting host slots (`sidebar.footer`, `toolbar.trailing`, `composer.accessory`, `message.inline`, `inspector.pane`). The native SwiftUI host renders all UI to guarantee compliance with Rita's 4-layer UI specification.
- **Monotonic Tool Guard**: Every tool invocation evaluates policies strictly in order `deny > ask > allow`.
