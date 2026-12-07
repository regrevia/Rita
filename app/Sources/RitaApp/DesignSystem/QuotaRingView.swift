import SwiftUI
import RitaProtocol

/// Compact circular quota ring following UI-Guard & OpenAI Plugins progressive disclosure:
/// - Read-only numeric percentage uses `.primary` (never `accentColor`) with `.monospacedDigit()`.
/// - Ring stroke reflects semantic health (green / orange / red).
/// - Secondary reset countdown is revealed smoothly on hover (respecting `accessibilityReduceMotion`).
struct QuotaRingView: View {
    let engine: EngineID?
    let title: String
    let remainingRatio: Double // 0.0 ... 1.0
    let resetCountdown: String?
    let subtitle: String?
    let compact: Bool

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        engine: EngineID? = nil,
        title: String,
        remainingRatio: Double,
        resetCountdown: String? = nil,
        subtitle: String? = nil,
        compact: Bool = false
    ) {
        self.engine = engine
        self.title = title
        self.remainingRatio = max(0, min(1, remainingRatio))
        self.resetCountdown = resetCountdown
        self.subtitle = subtitle
        self.compact = compact
    }

    private var percentageText: String {
        "\(Int((remainingRatio * 100).rounded()))%"
    }

    private var ringColor: Color {
        if remainingRatio <= 0.15 {
            return RitaPalette.statusError
        } else if remainingRatio <= 0.35 {
            return RitaPalette.statusWarning
        } else {
            return RitaPalette.statusReady
        }
    }

    private var isExhausted: Bool {
        remainingRatio <= 0.005
    }

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            ZStack {
                Circle()
                    .stroke(
                        isExhausted ? RitaPalette.statusError.opacity(0.32) : Color.primary.opacity(0.10),
                        lineWidth: compact ? 2.5 : 3
                    )
                if !isExhausted {
                    Circle()
                        .trim(from: 0, to: remainingRatio)
                        .stroke(ringColor, style: StrokeStyle(lineWidth: compact ? 2.5 : 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: compact ? 18 : 22, height: compact ? 18 : 22)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    if let engine {
                        EngineIconView(engine: engine, size: compact ? 14 : 16)
                    }

                    Text(title)
                        .font(compact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(percentageText)
                        .font(compact ? .caption.monospacedDigit() : .subheadline.monospacedDigit())
                        .foregroundStyle(isExhausted ? RitaPalette.statusError : .primary)
                }

                if isHovered, let resetCountdown, !resetCountdown.isEmpty {
                    Text(resetCountdown)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                } else if let subtitle, !subtitle.isEmpty, !compact {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovered = hovering
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(percentageText)")
    }
}
