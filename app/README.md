# Rita macOS App (`app/`)

Phase 2 will add the native SwiftUI + AppKit `RitaApp` target here, directly importing `RitaProtocol` and `RitaRuntime` from the root `Package.swift` for zero-copy in-process runtime orchestration while enforcing Rita's 4-layer UI specification (UI-Guard, Golden Gate Design, SDK-gated Liquid Glass, and OpenAI Plugins progressive disclosure).
