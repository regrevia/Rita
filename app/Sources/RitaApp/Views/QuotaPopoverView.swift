import SwiftUI
import RitaProtocol

/// Minimal, subtraction-first Quota Popover:
/// - Shows ONLY currently connected/ready engines (no uninstalled items, no CLI version noise).
/// - Displays live ring quota when supported (e.g. Codex official / ccswitch),
///   and a calm "供应商不支持" label for connected engines without a quota API.
struct QuotaPopoverView: View {
    @Bindable var store: AppStore

    private var onlineEngines: [EngineRecord] {
        store.engines.filter { $0.status == .ready }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("额度")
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
                .help("刷新")
            }

            if onlineEngines.isEmpty && store.apiBots.isEmpty {
                Text("暂无已接入的在线引擎")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(onlineEngines) { engine in
                        if let quota = store.liveQuotas.first(where: { $0.engineID == engine.id }) {
                            VStack(alignment: .leading, spacing: 4) {
                                QuotaRingView(
                                    engine: engine.id,
                                    title: engine.displayName,
                                    remainingRatio: quota.remainingRatio,
                                    resetCountdown: quota.formattedResetCountdown,
                                    subtitle: quota.accountLabel,
                                    compact: false
                                )

                                if quota.isExhausted, let reset = quota.formattedResetCountdown {
                                    HStack(spacing: 6) {
                                        Text("已用完")
                                            .font(.caption2)
                                            .foregroundStyle(RitaPalette.statusError)
                                        Spacer()
                                        Text(reset)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.leading, 32)
                                }
                            }
                        } else {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(RitaPalette.statusReady)
                                    .frame(width: 7, height: 7)
                                    .frame(width: 22, height: 22)

                                EngineIconView(engine: engine.id, size: 15)

                                Text(engine.displayName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)

                                Spacer()

                                Text("官方在线")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    ForEach(store.apiBots) { bot in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(RitaPalette.statusReady)
                                .frame(width: 7, height: 7)
                                .frame(width: 22, height: 22)

                            EngineIconView(engine: nil, size: 14)

                            Text(bot.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer()

                            Text("已接入")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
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
        .padding(16)
        .frame(width: 300)
    }
}
