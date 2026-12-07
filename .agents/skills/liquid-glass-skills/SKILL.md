---
name: liquid-glass-skills
description: SDK-verified, availability-pinned Apple Liquid Glass implementation guide for SwiftUI and AppKit (macOS 26 Tahoe / macOS 27). Prevents hallucinated APIs, enforces #available gates, accessibilityReduceTransparency fallbacks, and clean motion feel. Use whenever adding or auditing glass materials, popovers, toolbars, or transitions in app/.
---

# Liquid Glass Skills (SDK-Verified SwiftUI / AppKit)

Adapted from `https://github.com/YordiLorenzo/liquid-glass-skills` for Rita (`app/`).

## 1. Availability-Pinned Rules (严禁无门控调用新 API)

- Always check the project's deployment target before calling macOS 26+ Liquid Glass APIs (`.glassEffect(...)`, `GlassEffectContainer`, `.interactive()`, `.glassEffectID(...)`).
- Wrap every macOS 26+ glass modifier in an explicit `if #available(macOS 26, *)` helper modifier with a clean fallback (`.ultraThinMaterial` / `.regularMaterial` + hairline `Color.primary.opacity(0.08)` border) so `swiftc` builds cleanly across SDK versions and older macOS releases.
- Never invent or hallucinate unverified modifier names or parameters; verify compilation with:
  ```bash
  swiftc -typecheck app/PersonalAPI.swift app/SymatePersonal.swift
  ```

## 2. Accessibility & Legibility Guardrails (UI-Guard 协同)

- Read `@Environment(\.accessibilityReduceTransparency) private var reduceTransparency` in every custom glass surface.
- When `reduceTransparency` is `true`, fall back immediately to an opaque native surface (`Color(nsColor: .windowBackgroundColor)` or `.controlBackgroundColor`) with a crisp 1px separator border.
- Never apply glass directly behind dense body text, tables, or error messages.

## 3. Restrained Placement & Motion Feel

- **Allowed surfaces** (aligned with `macos-golden-gate-design`):
  - Floating popovers (e.g. quota ring popover, model picker, assistant selector).
  - Compact toolbar pill controls and floating composer docks.
  - System sidebar / chrome chrome layers.
- **Forbidden surfaces**:
  - Primary conversation transcript rows, code/diff panels, long forms, or stacked cards inside cards.
- **Motion**:
  - Prefer crisp, short Apple-native springs or `.easeInOut(duration: 0.15)` for hover reveals (e.g. quota reset countdown) and popover state transitions.
  - Respect `@Environment(\.accessibilityReduceMotion)` — disable spatial slide transitions when reduced motion is enabled.
  - Be careful with `.glassEffectID` across conditional `if/else` branches; keep stable view identity inside `GlassEffectContainer` to avoid visual snaps.

## 4. Verification Checklist
- [ ] Every macOS 26+ glass API is gated with `#available(macOS 26, *)` + clean fallback.
- [ ] `accessibilityReduceTransparency` switches glass to an opaque native surface.
- [ ] `swiftc -typecheck` passes with 0 errors.
- [ ] No glass is applied to primary reading/content panes.
