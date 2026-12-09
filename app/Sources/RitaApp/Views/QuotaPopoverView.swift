import SwiftUI
import RitaProtocol

/// Subtraction-first Quota Popover with uniform `RitaMetrics` sizing and right-side hover breakdown:
/// - Left column: fixed-height list of all online engines & custom API Agents (never shifts or clips).
/// - Right column: appears smoothly to the right when hovering an engine with grouped quota details
///   (e.g. Antigravity's Gemini + Claude/GPT windows, or Codex's weekly/5h windows).
struct QuotaPopoverView: View {
    @Bindable var store: AppStore
    @State private var hoveredEngineID: EngineID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var onlineEngines: [EngineRecord] {
        store.engines.filter { $0.status == .ready }
    }

    private var activeDetailQuota: EngineQuotaInfo? {
        guard let hoveredEngineID,
              let quota = store.liveQuotas.first(where: { $0.engineID == hoveredEngineID }),
              !quota.groups.isEmpty else {
            return nil
        }
        return quota
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // MARK: - Left Column: Engine Overview List
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L10n.t("quota.title"))
                        .font(.headline)
                    Spacer()
                    Button {
                        Task { await store.probeEngines() }
                    } label: {
                        if store.isProbingEngines {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline)
                        }
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.t("toolbar.refresh"))
                }

                if onlineEngines.isEmpty && store.apiBots.isEmpty {
                    Text(L10n.t("quota.empty"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(onlineEngines) { engine in
                            engineRow(engine)
                        }

                        ForEach(store.apiBots) { bot in
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(RitaPalette.statusReady)
                                    .frame(width: 7, height: 7)
                                    .frame(width: RitaMetrics.indicatorColumnWidth, height: RitaMetrics.indicatorColumnWidth)

                                EngineIconView(
                                    engine: nil,
                                    customAvatar: store.agentAvatars["api:\(bot.id)"] ?? "sparkles",
                                    size: RitaMetrics.iconMD
                                )

                                Text(bot.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Spacer()

                                Text(L10n.t("quota.connected"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .frame(minHeight: RitaMetrics.rowMinHeight + 4)
                        }
                    }
                }

                if let err = store.lastErrorMessage {
                    Divider()
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(RitaPalette.statusError)
                }
            }
            .padding(RitaMetrics.popoverPadding)
            .frame(width: 304)

            // MARK: - Right Column: Hovered Engine Detailed Breakdown
            if let quota = activeDetailQuota {
                Divider()
                    .opacity(0.45)
                    .padding(.vertical, 10)

                detailPanel(for: quota)
                    .frame(width: 268)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .leading)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: activeDetailQuota?.engineID)
    }

    @ViewBuilder
    private func engineRow(_ engine: EngineRecord) -> some View {
        let quota = store.liveQuotas.first(where: { $0.engineID == engine.id })
        let hasDetails = !(quota?.groups.isEmpty ?? true)
        let isSelected = hoveredEngineID == engine.id && hasDetails

        HStack(spacing: 10) {
            if let quota {
                miniRing(ratio: quota.remainingRatio, size: RitaMetrics.ringMD)
                    .frame(width: RitaMetrics.indicatorColumnWidth, height: RitaMetrics.indicatorColumnWidth)
            } else {
                Circle()
                    .fill(RitaPalette.statusReady)
                    .frame(width: 7, height: 7)
                    .frame(width: RitaMetrics.indicatorColumnWidth, height: RitaMetrics.indicatorColumnWidth)
            }

            EngineIconView(engine: engine.id, size: RitaMetrics.iconMD)

            VStack(alignment: .leading, spacing: 1) {
                Text(engine.displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let quota, quota.isExhausted, let reset = quota.formattedResetCountdown {
                    Text(reset)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if let quota {
                let pct = Int((quota.remainingRatio * 100).rounded())
                HStack(spacing: 4) {
                    Text("\(pct)%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(quota.isExhausted ? RitaPalette.statusError : .primary)

                    if hasDetails {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary.opacity(isSelected ? 0.9 : 0.45))
                    }
                }
            } else {
                Text(L10n.t("quota.official_online"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(minHeight: RitaMetrics.rowMinHeight + 4)
        .background(
            isSelected ? Color.primary.opacity(0.075) : Color.clear,
            in: RoundedRectangle(cornerRadius: RitaTokens.Radius.sm, style: .continuous)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            guard hovering else { return }
            if hasDetails {
                hoveredEngineID = engine.id
            } else {
                hoveredEngineID = nil
            }
        }
        .onTapGesture {
            if hasDetails {
                hoveredEngineID = (hoveredEngineID == engine.id) ? nil : engine.id
            }
        }
    }

    private func detailPanel(for quota: EngineQuotaInfo) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                EngineIconView(engine: quota.engineID, size: RitaMetrics.iconSM)
                Text(quota.engineID.displayName)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(quota.groups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(group.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)

                        ForEach(group.buckets) { bucket in
                            HStack(alignment: .center, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bucket.label)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let reset = bucket.formattedResetCountdown {
                                        Text(reset)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary.opacity(0.85))
                                    }
                                }

                                Spacer()

                                let pct = Int((bucket.remainingRatio * 100).rounded())
                                Text(L10n.fmt("quota.remaining", pct))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(bucket.remainingRatio <= 0.005 ? RitaPalette.statusError : .secondary)

                                miniRing(ratio: bucket.remainingRatio, size: RitaMetrics.ringSM)
                            }
                        }
                    }
                }
            }
        }
        .padding(RitaMetrics.popoverPadding)
    }

    private func miniRing(ratio: Double, size: CGFloat) -> some View {
        let clamped = max(0, min(1, ratio))
        let exhausted = clamped <= 0.005
        let color: Color = exhausted
            ? RitaPalette.statusError
            : (clamped <= 0.35 ? RitaPalette.statusWarning : RitaPalette.statusReady)

        return ZStack {
            Circle()
                .stroke(
                    exhausted ? RitaPalette.statusError.opacity(0.32) : Color.primary.opacity(0.12),
                    lineWidth: 2.5
                )
            if !exhausted {
                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
