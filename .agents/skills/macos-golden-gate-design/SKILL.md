---
name: macos-golden-gate-design
description: Native macOS 26/27 ("Golden Gate") desktop UI layout and architecture guide for Rita (SwiftUI / AppKit). Enforces unified windows, full-height sidebars, native toolbars, zero structural card budget, and restrained Liquid Glass to eliminate web-app feel. Use when designing, reviewing, or refactoring Rita macOS views or desktop shell layouts.
---

# macOS Golden Gate Design (Rita桌面布局规范)

Adapted from `https://github.com/gambadio/macos-golden-gate-design` for Rita (`app/`).

## Core Principles

1. **Structural Card Budget = Zero (零结构卡片预算)**
   - The main application window *is* the primary container.
   - Never wrap primary content areas, settings lists, or detail panes in nested rounded cards or dashboard-style box grids.
   - Establish hierarchy through native split panes (`NavigationSplitView`), full-height sidebars, typographic weight, section spacing, and subtle dividers rather than decorative card borders.

2. **Native macOS Window Anatomy (原生一体化窗口)**
   - Use unified window chrome with full-height sidebar extending under the titlebar/toolbar area.
   - Place window-level actions in native toolbars or compact top controls; avoid redundant web-style hero headers, marketing banners, or oversized footers.
   - Design for resizable windows, keyboard shortcuts (`⌘`), and seamless Light/Dark Mode adaptation using semantic system colors (`Color.primary`, `Color.secondary`, system background/control materials).

3. **Restrained Liquid Glass Scope (克制的液态玻璃作用域)**
   - Liquid Glass belongs **only** to navigation chrome (sidebar, toolbar), transient overlays (popovers, floating menus, composer dock), and compact interactive controls.
   - Keep primary reading, conversation timeline, code/diff, and form content on clean, high-contrast solid or subtle native surfaces.

4. **Conflict Resolution with Symate's Other Design Layers**
   - **vs. UI-Guard (Hard Gatekeeper)**: UI-Guard always wins on zero `·`/`|`/`/` metadata separators, strict color namespace isolation (no `Color.accentColor` on read-only numbers; no `.secondary` for errors), `.monospacedDigit()`, and `accessibilityReduceTransparency` fallbacks.
   - **vs. OpenAI Plugins (`openai/plugins`)**: Use Golden Gate for window/pane/settings layout (zero structural cards); allow single-layer lightweight inline surfaces *only* for dynamic plugin artifacts inside the conversation stream (cards/summaries), never nested.
   - **vs. YordiLorenzo Liquid Glass Skills**: Golden Gate defines *where* glass is allowed; Liquid Glass Skills defines *how* to implement it safely with SDK availability gates.

## Review Checklist (Before Shipping macOS UI)
- [ ] Does the screen feel like a native macOS app rather than a wrapped web dashboard?
- [ ] Are there zero unnecessary nested rounded cards in main panes or settings?
- [ ] Are sidebar, toolbar, and split panes full-height and cleanly bounded?
- [ ] Are secondary details collapsed or revealed on hover rather than cluttering the resting view?
- [ ] Do all numbers use `.monospacedDigit()` and avoid `·`/`|`/`/` separators?
