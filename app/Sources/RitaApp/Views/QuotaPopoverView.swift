import SwiftUI
import RitaProtocol
import RitaRuntime

struct QuotaPopoverView: View {
    @Bindable var store: AppStore
    @State private var locked = false
    @State private var showSources = false
    @Environment(\.openURL) private var openURL
    private let plansURL = URL(string: "https://www.workbuddy.cn/profile/plans-usage")!
    @State private var syncBalance = false
    @State private var refreshWorkBuddy = false
    @State private var showCredits = false
    @State private var credits = ""
    @State private var hoveredEngineID: EngineID?

    private var onlineEngines: [EngineRecord] {
        store.engines.filter { $0.status == .ready }
    }

    private var activeDetailQuota: EngineQuotaInfo? {
        guard let hoveredEngineID, store.providerBalances["engine:\(hoveredEngineID.rawValue)"] == nil,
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
                        showSources = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(.borderless)
                    .popover(isPresented: $showSources) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L10n.pick("额度来源", "Usage sources")).font(.headline)
                            Text(L10n.pick("在 sources.json 中为每个 Agent 指定插件或本地快照，保存后刷新用量。", "Map each agent to a plugin or local snapshot in sources.json, then refresh usage."))
                            Text(L10n.pick("WorkBuddy 示例", "WorkBuddy example")).font(.subheadline.weight(.medium))
                            Text("engine-workbuddy.json").font(.caption.monospaced())
                            Text(#"{ "credits": 120 }"#).font(.caption.monospacedDigit()).textSelection(.enabled)
                            Button(L10n.pick("打开配置文件夹", "Open Configuration Folder")) {
                                showSources = false
                                Task { await store.openUsageFolder() }
                            }
                        }
                        .frame(width: 250, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(RitaMetrics.popoverPadding)
                    }
                    .accessibilityLabel(L10n.pick("额度来源", "Usage sources"))
                    Button {
                        Task {
                            refreshWorkBuddy = store.providerBalances["engine:workbuddy"]?.source == "WorkBuddy"
                            await store.loadPlugins()
                            locked = false
                            await store.refreshBalances(force: true)
                            await store.probeEngines()
                        }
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
                            let usage = store.providerBalances["api:\(bot.id)"]
                            HStack(spacing: 10) {
                                if let usage { usageRing(usage) } else { unavailableIndicator(nil) }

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
                                if let usage { balance(usage) }
                            }
                            .padding(.horizontal, 8)
                            .frame(minHeight: RitaMetrics.rowMinHeight + 4)
                            .onHover { if $0 && !locked { hoveredEngineID = nil } }
                        }
                    }
                }

                if let err = store.usageError ?? store.lastErrorMessage {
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

                // Let the list alone set the popover height, even for long breakdowns.
                ScrollView {
                    detailPanel(for: quota)
                }
                .frame(width: 268)
            }
        }
        .fixedSize()
        .task {
            await store.refreshBalances()
            if let usage = store.providerBalances["engine:workbuddy"], usage.source == "WorkBuddy",
               Date().timeIntervalSince(usage.date) >= 300 {
                refreshWorkBuddy = true
            }
        }
        .background {
            if refreshWorkBuddy && !syncBalance {
                WorkBuddyBalanceView(url: plansURL, silent: true) { amount in
                    refreshWorkBuddy = false
                    Task { await store.recordCredits(amount, synced: true) }
                }
                .frame(width: 700, height: 530)
                .hidden()
                .task {
                    do { try await Task.sleep(for: .seconds(16)) } catch { return }
                    refreshWorkBuddy = false
                }
            }
        }
        .transaction(value: hoveredEngineID) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private func unavailableIndicator(_ engine: EngineRecord?) -> some View {
        let supported = engine?.id == .antigravity ||
            (engine?.id == .codex && engine?.codexChannelMode != .customRelay)
        let hint: String
        if engine?.id == .workbuddy {
            hint = L10n.pick("在 WorkBuddy 设置的「套餐与积分」中查看余额",
                             "Check Plan and Credits in WorkBuddy settings. This CLI does not report the balance.")
        } else if engine?.id == .claude {
            hint = L10n.pick("等待 Claude 返回订阅额度", "Waiting for Claude to report subscription usage")
        } else if supported {
            hint = store.isProbingEngines
                ? L10n.pick("正在查询额度", "Checking usage")
                : L10n.pick("暂未获取额度，点击刷新重试", "Usage unavailable. Refresh to retry.")
        } else {
            hint = L10n.pick("当前渠道暂不支持查询额度", "Usage queries are unavailable for this provider.")
        }
        return Circle()
            .strokeBorder(.quaternary, lineWidth: RitaTokens.Ring.stroke)
            .frame(width: RitaMetrics.ringMD, height: RitaMetrics.ringMD)
            .frame(width: RitaMetrics.indicatorColumnWidth, height: RitaMetrics.indicatorColumnWidth)
            .accessibilityElement()
            .accessibilityLabel(hint)
            .help(hint)
    }

    @ViewBuilder
    private func engineRow(_ engine: EngineRecord) -> some View {
        let usage = store.providerBalances["engine:\(engine.id.rawValue)"]
        let quota = usage == nil ? store.liveQuotas.first(where: { $0.engineID == engine.id }) : nil
        let hasDetails = !(quota?.groups.isEmpty ?? true)
        let isSelected = hoveredEngineID == engine.id && hasDetails

        HStack(spacing: 10) {
            if let usage {
                usageRing(usage)
            } else if let quota {
                miniRing(ratio: quota.remainingRatio, size: RitaMetrics.ringMD)
                    .frame(width: RitaMetrics.indicatorColumnWidth, height: RitaMetrics.indicatorColumnWidth)
            } else {
                unavailableIndicator(engine)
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
                        Image(systemName: locked && isSelected ? "pin.fill" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary.opacity(isSelected ? 0.9 : 0.45))
                    }
                }
            } else if engine.id == .workbuddy {
                if let usage { balance(usage) }
                Button { refreshWorkBuddy = false; syncBalance = true } label: {
                    if usage == nil, let cost = store.lastWorkBuddyCost {
                        let amount = cost.formatted(.number.precision(.fractionLength(0...6)))
                        Text(L10n.pick("上次用 \(amount) 积分", "Last used \(amount) credits"))
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.primary)
                    } else if usage == nil {
                        Label(L10n.pick("同步积分", "Sync credits"), systemImage: "arrow.clockwise").font(.subheadline)
                    } else {
                        Image(systemName: "arrow.up.right")
                    }
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L10n.pick("WorkBuddy 套餐与用量", "WorkBuddy plans and usage"))
                .help(L10n.pick("WorkBuddy 套餐与用量", "WorkBuddy plans and usage"))
                .contextMenu {
                    Button(L10n.pick("清除网页登录状态", "Clear website session")) {
                        refreshWorkBuddy = false
                        Task {
                            await WorkBuddyBalanceView.clearSession()
                            if usage?.source == "WorkBuddy" { await store.recordCredits(nil) }
                        }
                    }
                    if usage == nil || usage?.source == "manual" || usage?.source == "WorkBuddy" {
                        Button(L10n.pick("手动记录剩余积分", "Record remaining credits")) {
                            credits = usage?.remaining.formatted(.number.grouping(.never)) ?? ""
                            showCredits = true
                        }
                    }
                }
                .popover(isPresented: $syncBalance) {
                    VStack {
                        HStack {
                            Text(L10n.pick("登录后自动同步积分，登录状态由独立网页保留", "Sign in to sync credits. WebKit keeps this session separate."))
                            Spacer()
                            Button(L10n.pick("浏览器打开", "Open in browser")) { openURL(plansURL) }
                            Button(L10n.pick("关闭", "Close")) { syncBalance = false }
                        }.padding()
                        WorkBuddyBalanceView(url: plansURL) { amount in
                            syncBalance = false
                            Task { await store.recordCredits(amount, synced: true) }
                        }
                    }.frame(width: 700, height: 530)
                }
                .popover(isPresented: $showCredits) { creditsEditor }
            } else if let usage {
                balance(usage)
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
            guard hovering, !locked else { return }
            if hasDetails {
                hoveredEngineID = engine.id
            } else {
                hoveredEngineID = nil
            }
        }
        .onTapGesture {
            if hasDetails {
                locked = !(locked && hoveredEngineID == engine.id)
                hoveredEngineID = engine.id
            } else {
                locked = false
                hoveredEngineID = nil
            }
        }
    }

    private func usageRing(_ usage: ProviderUsage) -> some View {
        Group {
            if let ratio = usage.ratio {
                miniRing(ratio: ratio, size: RitaMetrics.ringMD)
            } else {
                Circle().strokeBorder(.quaternary, lineWidth: RitaTokens.Ring.stroke)
                    .frame(width: RitaMetrics.ringMD, height: RitaMetrics.ringMD)
            }
        }
        .frame(width: RitaMetrics.indicatorColumnWidth, height: RitaMetrics.indicatorColumnWidth)
    }

    private func balance(_ usage: ProviderUsage) -> some View {
        let manual = usage.source == "manual"
        let source = manual ? L10n.pick("手动记录", "Manual") : usage.source
        return HStack(spacing: 3) {
            if usage.source == "WorkBuddy" { Image(systemName: "clock").help(usage.date.formatted()) }
            if manual { Image(systemName: "pencil").accessibilityLabel(source) }
            Text(usage.remaining.formatted(.number.precision(.fractionLength(0...4))) + usage.unit)
        }
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(usage.remaining == 0 ? RitaPalette.statusError : .primary)
        .help(source + "  " + usage.date.formatted())
    }

    private var creditsEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.pick("手动记录剩余积分", "Record remaining credits")).font(.headline)
            TextField(L10n.pick("留空清除", "Leave blank to clear"), text: $credits)
            HStack {
                Link(L10n.pick("查看积分", "Check balance"), destination: plansURL)
                Spacer()
                let value = try? Double(credits, format: .number, lenient: false)
                Button(L10n.pick("保存", "Save")) {
                    Task { await store.recordCredits(value) }
                    showCredits = false
                }
                .disabled(!credits.isEmpty && value.map { $0 >= 0 && $0.isFinite } != true)
            }
        }
        .padding(RitaMetrics.popoverPadding)
        .frame(width: 240)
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
                    lineWidth: RitaTokens.Ring.stroke
                )
            if !exhausted {
                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(color, style: StrokeStyle(lineWidth: RitaTokens.Ring.stroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .padding(RitaTokens.Ring.stroke / 2)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
