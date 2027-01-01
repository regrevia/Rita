import SwiftUI
import RitaRuntime

struct ToolLine {
    let start: ToolActivity
    var end: ToolActivity?

    var label: String {
        switch start.kind {
        case .read: L10n.pick("读取", "Read")
        case .edit: L10n.pick("修改", "Edit")
        case .command: L10n.pick("运行命令", "Command")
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
    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { i in
                let row = rows[i]
                let failed = row.end?.failed == true
                HStack(spacing: 8) {
                    VStack(spacing: 0) {
                        Rectangle().opacity(i == 0 ? 0 : 0.25).frame(width: 1)
                        Circle().frame(width: 6, height: 6)
                        Rectangle().opacity(i == rows.count - 1 ? 0 : 0.25).frame(width: 1)
                    }
                    .foregroundStyle(failed ? RitaPalette.statusError : RitaPalette.slateIndigo)
                    Text(row.label).foregroundStyle(.secondary)
                    if let file = row.start.file { Text(verbatim: file).truncationMode(.middle) }
                    Spacer(minLength: 0)
                    if failed { Image(systemName: "exclamationmark.circle").foregroundStyle(RitaPalette.statusError) }
                    if let duration = row.duration { Text(duration).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
                    else if row.end == nil { Text(running ? "…" : "—").foregroundStyle(.secondary) }
                }
                .lineLimit(1).frame(height: 25)
            }
        }.font(.caption).padding(.leading, 4)
    }
}
