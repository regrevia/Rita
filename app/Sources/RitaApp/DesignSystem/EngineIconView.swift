import SwiftUI
import AppKit
import RitaProtocol

import ImageIO

// LaunchServices can block for minutes resolving an installed app. Read
// bundled artwork directly off the UI thread and share it across all sizes.
actor EngineArtwork {
    static let shared = EngineArtwork()
    private var catalog: [URL]?
    private var resolved: Set<EngineID> = []
    private var icons: [EngineID: CGImage] = [:]
    private let avatars = NSCache<NSString, CGImage>()

    func image(engine: EngineID?, path: String?) -> CGImage? {
        if let path {
            let url = URL(fileURLWithPath: path)
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let key = "\(path):\(modified?.timeIntervalSince1970 ?? 0)" as NSString
            if let cached = avatars.object(forKey: key) { return cached }
            let image = thumbnail(url)
            avatars.countLimit = 64
            if let image { avatars.setObject(image, forKey: key) }
            return image
        }
        guard let engine else { return nil }
        guard resolved.insert(engine).inserted else { return icons[engine] }
        if catalog == nil {
            catalog = ["/Applications", NSHomeDirectory() + "/Applications"].flatMap { dir in
                let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
                return names.filter { $0.hasSuffix(".app") && !$0.localizedCaseInsensitiveContains("backup") }
                    .sorted(by: >).map { URL(fileURLWithPath: dir + "/" + $0, isDirectory: true) }
            }
        }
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


        for prefix in prefixes {
            for app in catalog ?? [] where app.lastPathComponent.lowercased().hasPrefix(prefix.lowercased()) {
                let contents = app.appendingPathComponent("Contents", isDirectory: true)
                guard let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      let name = plist["CFBundleIconFile"] as? String, !name.isEmpty, !name.contains("/") else { continue }
                let file = name.hasSuffix(".icns") ? name : name + ".icns"
                if let image = thumbnail(contents.appendingPathComponent("Resources/" + file)) {
                    icons[engine] = image
                    return image
                }
            }
        }
        return nil
    }

    func phoneIcons() -> [String: Data] {
        var result: [String: Data] = [:]
        for engine in EngineID.allCases {
            guard let icon = image(engine: engine, path: nil),
                  let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            context.interpolationQuality = .high
            context.draw(icon, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            if let small = context.makeImage() {
                result[engine.displayName] = NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:])
            }
        }
        return result
    }

    private func thumbnail(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 192,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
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

    @State private var artwork: CGImage?

    private var fallback: String {
        switch engine {
        case nil: "sparkles"
        case .codex: "bubble.left.and.text.bubble.right"
        case .claude: "sun.max"
        case .antigravity: "a.circle"
        case .dsh: "cpu"
        case .workbuddy: "person.2"
        }
    }

    var body: some View {
        let avatar = customAvatar ?? ""
        let path = avatar.hasPrefix("file://") ? URL(string: avatar)?.path : (avatar.hasPrefix("/") ? avatar : nil)
        Group {
            if !avatar.isEmpty && path == nil {
                Image(systemName: avatar)
                    .font(.system(size: effectiveSize * 0.82, weight: .medium))
                    .foregroundStyle(RitaPalette.slateIndigo)
            } else if let artwork {
                Image(decorative: artwork, scale: 2)
                    .resizable().interpolation(.high)
                    .aspectRatio(contentMode: path == nil ? .fit : .fill)
                    .frame(width: effectiveSize, height: effectiveSize)
                    .clipShape(RoundedRectangle(cornerRadius: path == nil ? 0 : effectiveSize * 0.24, style: .continuous))
            } else {
                Image(systemName: fallback)
                    .font(.system(size: effectiveSize * 0.82, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: effectiveSize, height: effectiveSize)
        .accessibilityHidden(true)
        .task(id: avatar.isEmpty ? engine?.rawValue : avatar) {
            artwork = nil
            guard path != nil || avatar.isEmpty, !Task.isCancelled else { return }
            let result = await EngineArtwork.shared.image(engine: engine, path: path)
            if !Task.isCancelled { artwork = result }
        }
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

extension View {
    func actionHint(_ title: String) -> some View {
        accessibilityLabel(title).help(title)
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
        .actionHint(helpText)
    }
}
