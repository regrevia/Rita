import SwiftUI
import RitaRuntime

struct ToolLine {
    let start: ToolActivity
    var end: ToolActivity?

    var failed: Bool { end?.failed == true }
    var purpose: String? {
        switch start.command {
        case "rg", "grep", "find", "git grep": L10n.pick("搜索", "Search")
        case "cat", "head", "tail": L10n.pick("读取", "Read")
        case "git diff": L10n.pick("查看改动", "Changes")
        case "git status": L10n.pick("工作区状态", "Workspace")
        case "git log": L10n.pick("提交记录", "History")
        case "swift test", "go test", "cargo test", "npm test", "pnpm test", "pytest": L10n.pick("测试", "Test")
        case "swift build", "go build", "cargo build", "pnpm build": L10n.pick("构建", "Build")
        case "ls", "pwd": L10n.pick("查看目录", "Directory")
        default: nil
        }
    }

    var symbol: String {
        switch start.kind {
        case .read: "doc.text"
        case .edit: "pencil"
        case .search: "magnifyingglass"
        case .command: "terminal"
        case .tool: "wrench.and.screwdriver"
        }
    }

    var label: String {
        switch start.kind {
        case .read: L10n.pick("读取", "Read")
        case .edit: L10n.pick("修改", "Edit")
        case .command: start.command ?? end?.command ?? L10n.pick("终端命令", "Shell command")
        case .search: L10n.pick("搜索", "Search")
        case .tool: L10n.pick("工具调用", "Tool")
        }
    }
    var duration: String? {
        guard !start.ended, let end else { return nil }
        let elapsed = start.time.duration(to: end.time).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        return ms < 1 ? "<1 ms" : "\(ms) ms"
    }
}

struct ToolTimeline: View {
    let rows: [ToolLine]
    let running: Bool
    var compact = false
    @State private var expanded = false

    // Keep outstanding work visible even when a faster parallel call finishes first.
    static func grouped(_ rows: [ToolLine], running: Bool) -> [(row: ToolLine, count: Int)] {
        var result: [(row: ToolLine, count: Int)] = []
        for row in rows.reversed() where !running || row.end != nil {
            if let last = result.last?.row, !last.failed, !row.failed, last.end != nil, row.end != nil,
               row.start.kind == .command, let command = row.start.command, last.start.command == command {
                result[result.count - 1].count += 1
            } else {
                result.append((row, 1))
            }
        }
        guard running else { return result }
        return rows.reversed().filter { $0.end == nil }.map { ($0, 1) } + result
    }

    var body: some View {
        let groups = Self.grouped(rows, running: running)
        let visible = !compact && expanded ? groups : groups.enumerated().compactMap { index, item in
            index < (compact ? 1 : 3) || (!compact && (item.row.failed || (running && item.row.end == nil))) ? item : nil
        }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(visible, id: \.row.start.id) { item in
                let row = item.row
                let active = running && row.end == nil
                HStack(spacing: 6) {
                    if !compact {
                        VStack(spacing: 0) {
                            Rectangle().frame(width: 1).opacity(row.start.id == visible.first?.row.start.id ? 0 : 0.25)
                            Circle().frame(width: 5, height: 5)
                            Rectangle().frame(width: 1).opacity(row.start.id == visible.last?.row.start.id ? 0 : 0.25)
                        }.foregroundStyle(row.failed ? RitaPalette.statusError : RitaPalette.slateIndigo)
                    }
                    Image(systemName: row.symbol).frame(width: 15)
                        .foregroundStyle(row.failed ? RitaPalette.statusError : RitaPalette.slateIndigo)
                    if let purpose = row.purpose { Text(purpose).foregroundStyle(.secondary) }
                    Text(row.label)
                        .font(row.start.kind == .command ? .caption.monospaced() : .caption)
                        .fontWeight(active ? .semibold : .regular)
                        .foregroundStyle(active || row.start.command != nil ? .primary : .secondary)
                    if let file = row.start.file { Text(verbatim: file).truncationMode(.middle) }
                    if item.count > 1 { Text("×\(item.count)").monospacedDigit().foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                    if row.failed || (compact && rows.contains(where: \.failed)) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(RitaPalette.statusError)
                            .help(L10n.pick("有操作失败", "An action failed"))
                    }
                    if active { ProgressView().controlSize(.mini) }
                    else if let duration = row.duration {
                        Text(duration).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    }
                }
                .lineLimit(1).frame(height: 25)
                .help([row.label, row.start.file, item.count > 1 ? L10n.pick("显示最近一次耗时", "Latest duration") : nil].compactMap { $0 }.joined(separator: " "))
            }
            if !compact && (expanded || visible.count < groups.count) {
                Button {
                    expanded.toggle()
                } label: {
                    Label(expanded ? L10n.pick("收起", "Collapse") : L10n.pick("更早的操作", "Earlier actions"),
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                }.buttonStyle(.plain).foregroundStyle(.secondary).frame(height: 24)
            }
        }.font(.caption).padding(.leading, compact ? 22 : 4)
    }
}
