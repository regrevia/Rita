import SwiftUI
import AppKit
import RitaProtocol

/// Resolves and caches authentic macOS `.app` icons from `/Applications` and `~/Applications`
/// rendered at an exact Retina size so native `NSMenu`, Liquid Glass capsules, sidebar rows,
/// and popovers display crisp, authentic brand trademarks at uniform proportions.
@MainActor
final class EngineAppIconStore {
    static let shared = EngineAppIconStore()
    private var appIconCache: [EngineID: NSImage] = [:]
    private var resolvedEngines: Set<EngineID> = []
    private var sizedCache: [String: NSImage] = [:]

    private init() {}

    func sizedIcon(for engine: EngineID?, size: CGFloat) -> NSImage {
        let key = "\(engine?.rawValue ?? "api")_\(Int(size.rounded()))"
        if let cached = sizedCache[key] {
            return cached
        }

        if let engine, let rawAppIcon = resolveAppIcon(for: engine) {
            let resized = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
                rawAppIcon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
                return true
            }
            resized.isTemplate = false
            sizedCache[key] = resized
            return resized
        }

        // Crisp fallback for custom API Bots or uninstalled engines
        let symbolName: String
        switch engine {
        case nil: symbolName = "sparkles"
        case .codex: symbolName = "bubble.left.and.text.bubble.right"
        case .claude: symbolName = "sun.max"
        case .antigravity: symbolName = "a.circle"
        case .dsh: symbolName = "cpu"
        case .workbuddy: symbolName = "person.2"
        }
        let fallback = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            ?? NSImage(size: NSSize(width: size, height: size))
        fallback.size = NSSize(width: size, height: size)
        sizedCache[key] = fallback
        return fallback
    }

    private func resolveAppIcon(for engine: EngineID) -> NSImage? {
        if resolvedEngines.contains(engine) {
            return appIconCache[engine]
        }
        resolvedEngines.insert(engine)

        let searchDirs = [
            "/Applications",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
        ]

        let prefixes: [String]
        switch engine {
        case .codex:
            prefixes = ["Codex", "ChatGPT"]
        case .claude:
            prefixes = ["Claude"]
        case .antigravity:
            prefixes = ["Antigravity"]
        case .dsh:
            prefixes = ["DSH", "DeepSeek"]
        case .workbuddy:
            prefixes = ["WorkBuddy"]
        }

        let fm = FileManager.default
        for prefix in prefixes {
            for dir in searchDirs {
                guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                let matches = entries
                    .filter { $0.hasSuffix(".app") && $0.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil }
                    .sorted(by: >)
                if let match = matches.first {
                    let fullPath = (dir as NSString).appendingPathComponent(match)
                    let icon = NSWorkspace.shared.icon(forFile: fullPath)
                    appIconCache[engine] = icon
                    return icon
                }
            }
        }
        return nil
    }
}

struct EngineIconView: View {
    let engine: EngineID?
    let customAvatar: String?
    let size: CGFloat
    @Environment(\.ritaScale) private var scale

    init(engine: EngineID?, customAvatar: String? = nil, size: CGFloat = RitaTokens.Icon.sm) {
        self.engine = engine
        self.customAvatar = customAvatar
        self.size = size
    }

    private var effectiveSize: CGFloat {
        (size * scale).rounded()
    }

    var body: some View {
        Group {
            if let customAvatar, !customAvatar.isEmpty {
                if customAvatar.hasPrefix("file://") || customAvatar.hasPrefix("/") {
                    let path = customAvatar.hasPrefix("file://")
                        ? (URL(string: customAvatar)?.path ?? customAvatar)
                        : customAvatar
                    if let img = NSImage(contentsOfFile: path) {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: effectiveSize, height: effectiveSize)
                            .clipShape(RoundedRectangle(cornerRadius: effectiveSize * 0.24, style: .continuous))
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: effectiveSize * 0.82, weight: .medium))
                            .foregroundStyle(.primary)
                    }
                } else {
                    Image(systemName: customAvatar)
                        .font(.system(size: effectiveSize * 0.82, weight: .medium))
                        .foregroundStyle(RitaPalette.slateIndigo)
                }
            } else {
                Image(nsImage: EngineAppIconStore.shared.sizedIcon(for: engine, size: effectiveSize))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: effectiveSize, height: effectiveSize)
            }
        }
        .frame(width: effectiveSize, height: effectiveSize)
        .accessibilityHidden(true)
    }
}

/// Platform-wide uniform SF Symbol icon component.
/// Rule: All same-level SF Symbols (sidebar actions, command palette rows, popover menu rows)
/// MUST use `RitaSymbolIcon` with the exact same `slotSize` as sibling `EngineIconView`s
/// so optical weight, vertical center, and `Control + Scroll` scaling stay 100% aligned.
struct RitaSymbolIcon: View {
    let systemName: String
    let slotSize: CGFloat
    let weight: Font.Weight
    let color: Color
    @Environment(\.ritaScale) private var scale

    init(
        _ systemName: String,
        slotSize: CGFloat = RitaTokens.Icon.sm,
        weight: Font.Weight = .regular,
        color: Color = .secondary
    ) {
        self.systemName = systemName
        self.slotSize = slotSize
        self.weight = weight
        self.color = color
    }

    private var effectiveSlot: CGFloat {
        (slotSize * scale).rounded()
    }

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: (effectiveSlot * 0.80).rounded(), weight: weight))
            .foregroundStyle(color)
            .frame(width: effectiveSlot, height: effectiveSlot, alignment: .center)
            .accessibilityHidden(true)
    }
}

/// Tactile pressable button style with subtle macOS hover pill & gentle press-down scale.
struct RitaTactileIconButtonStyle: ButtonStyle {
    let isHovered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed
                    ? Color.primary.opacity(0.14)
                    : (isHovered ? Color.primary.opacity(0.08) : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
    }
}

/// Generous 24×24pt tactile icon button for sidebar headers, workspace rows, and inline chrome.
/// Eliminates cramped hard-to-click tiny `+` / `📝` targets and gives crisp hover + press feedback.
struct RitaIconButton: View {
    let systemName: String
    let helpText: String
    let action: () -> Void
    @State private var isHovered = false

    init(_ systemName: String, help: String, action: @escaping () -> Void) {
        self.systemName = systemName
        self.helpText = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 24, height: 24, alignment: .center)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(RitaTactileIconButtonStyle(isHovered: isHovered))
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(helpText)
        .help(helpText)
    }
}
