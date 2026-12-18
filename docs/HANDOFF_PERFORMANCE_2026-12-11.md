# Rita — Performance Foundation Handoff

Updated: 2026-12-11
Project root on the user's Mac: `/Users/apple/Desktop/2027/Rita`
Base commit: `b2a1d4e62742cc032764eb48b1457f5303381d94`
Working tree: uncommitted performance implementation plus this handoff.

## Read this first

Continue development from this document. Your first job is to verify and install the current performance changes on macOS, not to redesign Rita or start a second rewrite. Read `AGENTS.md`, this handoff, and inspect `git status --short` and `git diff` before making changes.

Preserve existing user changes. Do not run `git reset --hard`, `git clean`, checkout over these files, or discard unrelated work. The implementation is currently not committed or pushed. The current installed app may still be an older build because this session did not have a macOS Swift toolchain.

## Delivery status — exact claims permitted

Implemented in source: startup restructuring, streaming UI coalescing, stable message pagination, history loading UI, and background filesystem/Git work for the inspector. Two static review passes were performed, followed by targeted fixes. UI-Guard and `git diff --check` passed at handoff time.

Not performed in this session: Swift compilation, XCTest execution, AppKit/SwiftUI runtime testing, macOS screenshots, performance benchmarks, code signing, installation, launch, or real provider conversations. The tools available to the previous session exposed a Linux command environment without `swift` or the macOS SDK. Do not claim the current tree is deployable until all checks below pass.

There are currently 33 `func test` occurrences in the runtime test file and five in the new app test files. This count is informational, not a passing test claim. README's old `32 tests` comment is not an up-to-date source of truth.

## Product and architecture decisions to preserve

Rita is a light, fast, aesthetically restrained, AI-native, Apple-first workbench. Prefer group collaboration and direct conversations as the main interaction, not a dashboard full of task concepts. The runtime may model work internally, but do not expose worktrees, leases, DAGs, revisions, or routing machinery as default user concepts.

The direction for plugins is to make the application deeply extensible, not to implement DSH plugin source compatibility. Core UI/agent capabilities should progressively move to the same extension interfaces used by third parties. Do not advertise full DSH compatibility or an already-complete secure plugin platform. Native SwiftUI should remain the primary interface; web/cross-platform functionality should not force a web-style macOS UI.

Do not rewrite the entire application as plugins in this branch. Stabilize and publish this performance foundation first.

## Git's role — do not confuse these responsibilities

Conversations, shared thread state, and relay coordination connect agents; Git does not transmit agent messages.

For ordinary conversations, Git checkpoints support turn diffs and attempted tracked-file rollback. For the current serial relay, participants share an isolated worktree and Git supports handoff diffs, checkpoints, review, and merge-back. For true parallel writers, separate worktrees prevent concurrent directory writes before conflict preflight and merge.

`rita state undo` handles workspace metadata and its audit/revision model. It is not a complete source-code undo facility. `WorktreeManager.restoreCheckpoint` currently uses `git checkout <checkpoint> -- .`; it does not guarantee exact removal of agent-created untracked files. `rita state undo` and `rollbackTurn` must not be described as the same operation. This performance branch deliberately does not change worktree, checkpoint, or merge semantics.

## Changed files and intent

| Area | Files | Current implementation |
| --- | --- | --- |
| Startup and streaming integration | `app/Sources/RitaApp/State/AppStore.swift` | Builds `RitaRuntimeCore` in a detached task; installs EventBus subscription before proceeding; restores recent visible thread before control-plane/plugin/probe work. Probes are idempotent while in flight. |
| Stream batcher | `app/Sources/RitaApp/State/StreamingMessageBatcher.swift` | `@MainActor`, 16 ms coalescing, immediate first fragment, buffered-character escape hatch, mandatory final flush. Used by normal, parallel-mentioned, and relay reply paths. |
| Message contracts | `runtime/Sources/RitaProtocol/Models.swift` | Adds `MessageHistoryCursor` and `MessageHistoryPage`. |
| Database/API | `runtime/Sources/RitaRuntime/SQLiteStore.swift`, `runtime/Sources/RitaRuntime/RitaRuntimeCore.swift` | Adds `idx_messages_history_page(thread_id, created_at DESC, id DESC)`, bounded page reads and exclusive keyset pagination. Existing full-history `listMessages` remains available to other clients. |
| Desktop history | `AppStore.swift`, `app/Sources/RitaApp/Views/ConversationView.swift` | Initial limit 160; explicit “加载更早的消息” button; preserve retained older pages on reload; do not auto-scroll after prepending multiple old messages. |
| Background IO | `app/Sources/RitaApp/State/InspectorWorkspaceIO.swift`, `InspectorView.swift`, `CommandPaletteView.swift` | Background file enumeration/preview and Git status/diff execution. Generations discard stale results after rapid selection changes. File previews read at most 60,000 bytes. |
| Tests/build | `Package.swift`, `app/Tests/RitaAppTests/**`, `runtime/Tests/RitaRuntimeTests/RitaRuntimeTests.swift` | Adds an app test target and focused tests for batching, Unicode preview truncation, file exclusion, and timestamp-tied message pages. |

## Important corrected review findings

Earlier intermediate code contained a nested `loadGitDiff`, a relay `flush` called without `MainActor.run`, an async XCTest autoclosure, and a batcher scheduling bug. These were addressed. EventBus subscription now occurs before creating its consumer Task, not inside an unawaited startup consumer.

The message reload logic preserves the furthest already-loaded cursor when older pages are retained. Resetting it to the newest page's cursor would duplicate pages and make older history unreachable. Preserve that invariant.

`pauseCurrentRelay` and relay teardown flush pending streaming text. Keep final-flush behavior on all success, failure, empty-output, and cancellation paths, including thrown stream errors. `isStreaming` state and session lifecycle semantics should not be changed incidentally by batching work.

## Required macOS verification — in this order

Run in the user's actual macOS Terminal with Xcode command-line tools and Swift 6 available. The project requires macOS 15 or later and Apple Silicon for the intended release.

```bash
cd /Users/apple/Desktop/2027/Rita
git status --short
git diff --check
./scripts/ui-guard-lint.sh
swift --version
swift test
```

If compilation fails, fix concrete errors in the current implementation rather than reverting the whole performance branch. Pay particular attention to Swift 6 actor isolation, `@MainActor` TaskGroup closures, `StreamingMessageBatcher` clock tasks, app executable imports in app tests, and the `RitaAppTests` target dependency on the `RitaApp` executable.

Useful targeted runs after the full suite:

```bash
swift test --filter StreamingMessageBatcherTests
swift test --filter InspectorWorkspaceIOTests
swift test --filter testMessageHistoryPagingIsBoundedAndStableWithEqualTimestamps
./scripts/ui-guard-lint.sh
git diff --check
```

Perform these smoke checks before installing, or immediately after a test-only debug launch:

1. Launch a working copy with no previous terminal control-plane process masquerading as the new runtime. Confirm recent projects/threads appear, agents become available after delayed probing, and the local Web/CLI connection still works when it is actually used.
2. Create a temporary test thread and run a normal reply. Confirm the first text arrives, no later final fragment is missing, Stop ends the spinner, and an eventual completed reply preserves its content. Test `@` mentioned parallel agents and the serial relay if configured providers are available; skip using live credentialed accounts without user approval.
3. Use a scratch repository with more than 160 messages. Load older pages, trigger a normal completion/reload, and continue loading. Verify no duplicate message IDs, no lost oldest messages, and no jump to the bottom when prepending. Test a thread with equal message timestamps if fixtures are available.
4. Rapidly change projects, files, and Diff selections. Confirm old previews do not overwrite new selections, empty Git status stays empty, and the UI remains responsive on a large repository.
5. Check normal/dark appearance, accessibility reduce-transparency and reduce-motion behavior, and Chinese/English resources. Do not regress the zero-structural-card and restrained Liquid Glass rules in `AGENTS.md`.

Record machine model, macOS version, Xcode/Swift version, repository scale, cold/warm cache status, and test results. No trustworthy performance baseline was measured in the previous session. Do not reuse estimated numbers from design discussions as measured results.

## Installation — user-approved scope

Only deploy after the above verification and ensure no important Rita task is running. `scripts/deploy-local.sh --launch` executes UI-Guard, builds Release `RitaApp` and `rita`, generates an icon, assembles and signs an app bundle, calls `pkill -x Rita`, replaces `~/Applications/Rita.app`, replaces `~/.local/bin/rita`, and opens the app. It does not intentionally delete Rita's application-support database and does not commit or push source changes.

```bash
cd /Users/apple/Desktop/2027/Rita
./scripts/ui-guard-lint.sh
swift test
./scripts/deploy-local.sh --launch
```

The default code signing identity is `-`, meaning local/ad-hoc signing, not Apple Developer ID notarization. `RITA_CODESIGN_IDENTITY` can override it when an appropriate configured identity is intended. Do not treat installation as public-release notarization. Deploy is fail-fast on script errors, but report what happened rather than silently retrying over a user's app process.

After launch, check new startup behavior, session switching, stream start/stop/completion, history loading, and inspector Git/File views. Keep the current worktree uncommitted unless the user specifically requests a commit. If adding a docs test-count update, reconcile it with the actual inventory rather than copying this document's counts indefinitely.

## Next performance phase, after green macOS verification

The next meaningful runtime work is persistent plugin process lifecycle: on-demand start, stdin/stdout request multiplexing, cancellation, heartbeat, idle sleep, and quarantine/restart policy. The present `PluginHost.invokeRPC` still spawns a process for each call and was intentionally left out of this first foundation. Static declarative plugin UI should not launch unnecessary processes.

Remaining hot paths include full accumulated-string handling and Markdown reparsing per coalesced publish, checkpoint/diff work on some execution paths, N+1 relay-state reads during startup, synchronous command palette Git usage if introduced again, and unbounded/new-file Diff text reads. Measure before choosing binary IPC, shared memory, Rust, or a new persistence engine. Do not remove SQLite transactions, locking, or crash protections to create a superficial benchmark win.

Add Instruments `os_signpost` only with a focused measurement plan and a repeatable benchmark harness. Separate Rita overhead from provider/model latency. Track cold start to usable recent conversation, stream UI update cost, stale suppression, page SQL time, and plugin process overhead. A fast host must remain fast with plugins installed.

## Plugin direction for later work

“Everything is a plugin” means progressively moving model/runtime adapters, tools, command/UI contributions, hooks, context strategies, and workflow pieces into stable extension points. A minimal trustworthy kernel must remain responsible for state consistency, event ordering, permissions, lifecycle, and process management. Do not let arbitrary third-party plugins bypass this layer.

Current `PluginPermissionGuard.assertAllowed` has test references, but production RPC paths do not establish the claimed full OS capability boundary. Registered tools are not yet a complete agent tool-loop integration, declarative action buttons are not fully functional, and the static marketplace UI has status-copy issues. Process separation currently helps crash containment, not comprehensive sandboxing. Do not market these as completed capabilities.

The desired plugin UX is native contribution into group collaboration: commands, tools, message artifacts, inspectors, and contextual actions, not automatic top-level sidebar clutter. Start with a versioned host protocol, actual permission enforcement, and two or three excellent first-party external plugins before a broad marketplace.

## Handoff completion report

When handing off again, report actual commands run and their outcomes, distinct macOS smoke results, measured environment and numbers, files changed since this document, exact installed app/CLI paths, and remaining known defects. Distinguish source verification, device verification, and release readiness. Do not infer launch speed from binary size or publish unmeasured comparisons against other products.

## Follow-up verification on the user's Mac — 2026-12-11

A later session performed the required macOS build and smoke work, fixed the concrete Swift 6 compilation issues, and installed the Release app/CLI. Read [VERIFICATION_2026-12-11.md](VERIFICATION_2026-12-11.md) for exact commands, evidence, paths and remaining limits. The current source passes 38 XCTest tests (33 runtime and 5 app), UI-Guard, Release signing, and isolated launch checks. Native click/screenshot and live provider smoke remain unverified; the earlier "not performed" notes above are the handoff's original historical status, not the new final result.

## Reliability follow-up — 2026-12-12

The next session propagated SQLite stepping errors so failed history reads remain retryable, added actual offline-CLI tests for single/parallel stop and valid persisted watermarks, and bounded untracked-file Diff previews by both lines and bytes. Full verification now passes 43 XCTest tests (33 runtime and 10 app). The Release app/CLI were rebuilt, ad-hoc signed and installed again; isolated Debug/installed-Release windows and control-plane authorization were checked. Native click/screenshot and live provider behavior remain unverified. Read [VERIFICATION_2026-12-12.md](VERIFICATION_2026-12-12.md) for exact results and limits. Do not reopen the already completed first performance installation unless a specific failure is found; the next larger development area remains the deliberately deferred persistent plugin lifecycle and actual capability enforcement.
