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
    let size: CGFloat

    init(engine: EngineID?, size: CGFloat = 15) {
        self.engine = engine
        self.size = size
    }

    var body: some View {
        Image(nsImage: EngineAppIconStore.shared.sizedIcon(for: engine, size: size))
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
