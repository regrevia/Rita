import Foundation

/// Some providers serialize their internal protocol into public text deltas.
/// Hold the opening sentence (a stray closing think tag may follow) and incomplete tag names.
struct WorkBuddyReply {
    static let invalid = "WorkBuddy 返回了内部工具标记，已拦截。"
    private static let tags = ["think", "tool_call", "tool_calls", "arg_key", "arg_value"]
        .flatMap { ["<" + $0, "</" + $0] }
    private var buffer = ""
    private var started = false
    private(set) var rejected = false

    static func contaminated(_ text: String) -> Bool {
        text.contains("<") && text.range(of: #"</?(?:think|tool_calls?|arg_key|arg_value)(?=[:>\s])"#,
                                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    mutating func consume(_ delta: String, final: Bool = false) -> String {
        guard !rejected else { return "" }
        buffer += delta
        if Self.contaminated(buffer) {
            rejected = true
            buffer = ""
            return ""
        }
        if !final && !started && buffer.utf8.count < 192 && !buffer.contains("\n") { return "" }
        var end = buffer.endIndex
        if !final, let i = buffer.suffix(14).lastIndex(of: "<") {
            let partial = buffer[i...].lowercased()
            if Self.tags.contains(where: { $0.hasPrefix(partial) }) { end = i }
        }
        let output = String(buffer[..<end])
        buffer = String(buffer[end...])
        if !output.isEmpty { started = true }
        return output
    }
}
