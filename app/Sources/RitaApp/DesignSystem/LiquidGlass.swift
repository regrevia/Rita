import SwiftUI
import AppKit

/// Availability-pinned Apple Liquid Glass surface modifier (Layer 1 + Layer 3).
/// - Uses native macOS 26+ `.glassEffect(...)` with optional soft elevation shadow.
/// - Falls back to `.ultraThinMaterial` + crisp hairline border on macOS 15.
/// - Switches immediately to an opaque native surface when `accessibilityReduceTransparency` is enabled.
/// - Allowed ONLY on floating docks, popovers, and compact controls (never primary reading panes).
struct RitaGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let elevated: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    shape
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(
                            shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                        )
                )
                .shadow(color: elevated ? Color.black.opacity(0.08) : .clear, radius: elevated ? 12 : 0, y: elevated ? 4 : 0)
        } else if #available(macOS 26, *) {
            Group {
                if interactive {
                    content.glassEffect(.regular.interactive(), in: shape)
                } else {
                    content.glassEffect(.regular, in: shape)
                }
            }
            .shadow(color: elevated ? Color.black.opacity(0.10) : .clear, radius: elevated ? 20 : 0, y: elevated ? 8 : 0)
        } else {
            content
                .background(
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(
                            shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                        )
                )
                .shadow(color: elevated ? Color.black.opacity(0.08) : .clear, radius: elevated ? 16 : 0, y: elevated ? 6 : 0)
        }
    }
}

/// Availability-gated `GlassEffectContainer` so adjacent Liquid Glass controls
/// share native specular lensing and morphing on macOS 26+.
struct RitaGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 10, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

struct RitaSoftScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            content
        }
    }
}

extension View {
    func ritaGlass<S: InsettableShape>(
        in shape: S = RoundedRectangle(cornerRadius: 18, style: .continuous),
        interactive: Bool = false,
        elevated: Bool = false
    ) -> some View {
        modifier(RitaGlassModifier(shape: shape, interactive: interactive, elevated: elevated))
    }

    func ritaGlassCapsule(interactive: Bool = true) -> some View {
        modifier(RitaGlassModifier(shape: Capsule(), interactive: interactive, elevated: false))
    }

    func ritaSoftScrollEdge() -> some View {
        modifier(RitaSoftScrollEdgeModifier())
    }
}

/// Brand palette tokens aligned with `brand/rita-icon.jpg` (Deep Slate-Indigo + Warm Pearl-Silver)
/// while honoring UI-Guard semantic color isolation.
enum RitaPalette {
    static let slateIndigo = Color(red: 0.24, green: 0.30, blue: 0.48)
    static let pearlSilver = Color(red: 0.84, green: 0.85, blue: 0.88)

    static let statusReady = Color.green
    static let statusWarning = Color.orange
    static let statusError = Color.red
    static let statusMuted = Color.secondary
}
