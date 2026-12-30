import SwiftUI
import AppKit

private struct RitaScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

extension EnvironmentValues {
    var ritaScale: CGFloat {
        get { self[RitaScaleKey.self] }
        set { self[RitaScaleKey.self] = newValue }
    }
}

/// Rita's single source of truth Design Token System for native macOS 26/27.
/// Tuned for crisp legibility on Retina / 4K / 5K displays with dynamic `Control + Scroll` scaling.
enum RitaTokens {
    enum Icon {
        static let xs: CGFloat = 14   // inline mention pills, compact metadata
        static let sm: CGFloat = 16   // sidebar rows, menu items, composer capsule, message headers
        static let md: CGFloat = 18   // popover rows, command palette rows
        static let lg: CGFloat = 32   // empty state header brand mark
    }

    enum Ring {
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let stroke: CGFloat = 2
    }

    enum StatusDot {
        static let size: CGFloat = 7
        static let columnWidth: CGFloat = 22
    }

    enum Radius {
        static let sm: CGFloat = 8    // inspector tabs, subtle badges
        static let md: CGFloat = 12   // launcher rows, code blocks, hover cards
        static let lg: CGFloat = 16   // user bubbles, quota pills, banners
        static let xl: CGFloat = 20   // command palette
        static let dock: CGFloat = 24 // floating Liquid Glass composer
    }

    enum Space {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 6
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
    }

    enum Layout {
        static let readingColumnMaxWidth: CGFloat = 820
        static let composerMaxWidth: CGFloat = 760
        static let sidebarMin: CGFloat = 220
        static let sidebarIdeal: CGFloat = 244
        static let sidebarMax: CGFloat = 300
        static let inspectorMin: CGFloat = 300
        static let inspectorIdeal: CGFloat = 360
        static let inspectorMax: CGFloat = 520
        static let rowMinHeight: CGFloat = 32
        static let popoverWidth: CGFloat = 320
        static let menuPopoverWidth: CGFloat = 220
        static let paletteWidth: CGFloat = 580
    }

    enum Menu {
        static let outerPadding: CGFloat = 6
        static let rowHorizontalPadding: CGFloat = 10
        static let rowVerticalPadding: CGFloat = 6
        static let rowCornerRadius: CGFloat = Radius.sm
        static let rowSpacing: CGFloat = 2
    }

    enum Motion {
        static let hoverDuration: Double = 0.15
        static let scrollDuration: Double = 0.18
    }

    static func dynamicTypeSize(for scale: CGFloat) -> DynamicTypeSize {
        switch scale {
        case ..<0.90: return .small
        case 0.90..<0.98: return .medium
        case 0.98..<1.08: return .large
        case 1.08..<1.18: return .xLarge
        case 1.18..<1.30: return .xxLarge
        case 1.30..<1.42: return .xxxLarge
        default: return .accessibility1
        }
    }
}

enum RitaMetrics {
    static let iconSM: CGFloat = RitaTokens.Icon.sm
    static let iconMD: CGFloat = RitaTokens.Icon.md
    static let ringSM: CGFloat = RitaTokens.Ring.sm
    static let ringMD: CGFloat = RitaTokens.Ring.md
    static let indicatorColumnWidth: CGFloat = RitaTokens.StatusDot.columnWidth
    static let rowMinHeight: CGFloat = RitaTokens.Layout.rowMinHeight
    static let popoverPadding: CGFloat = RitaTokens.Space.lg
}

/// Semantic color namespace aligned with `brand/rita-icon.png` and UI-Guard rules:
/// - Read-only numbers NEVER use `Color.accentColor`.
/// - Errors ALWAYS use `statusError` (semantic red), never `.secondary`.
enum RitaPalette {
    static let slateIndigo = Color(red: 0.24, green: 0.30, blue: 0.48)
    static let pearlSilver = Color(red: 0.84, green: 0.85, blue: 0.88)

    static let statusReady = Color.green
    static let statusWarning = Color.orange
    static let statusError = Color.red
    static let statusMuted = Color.secondary
}
