import Foundation
import RitaProtocol

/// A display-only snapshot. Never forward the tool payload or a partial JSON delta.
public struct AgentStep: Equatable, Sendable {
    public enum Status: String, Sendable { case pending, inProgress = "in_progress", completed }
    public let title: String
    public let status: Status

    static func snapshot(engine: EngineID, envelope: [String: Any]) -> [Self]? {
        let type = envelope["type"] as? String
        let rows: [[String: Any]]
        if engine == .codex {
            guard ["item.started", "item.updated", "item.completed"].contains(type),
                  let item = envelope["item"] as? [String: Any], item["type"] as? String == "todo_list",
                  let items = item["items"] as? [[String: Any]] else { return nil }
            rows = items
        } else {
            guard [.claude, .workbuddy, .antigravity].contains(engine), type == "assistant",
                  let message = envelope["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]],
                  let block = blocks.last(where: { $0["type"] as? String == "tool_use" && $0["name"] as? String == "TodoWrite" }),
                  let input = block["input"] as? [String: Any], let todos = input["todos"] as? [[String: Any]] else { return nil }
            rows = todos
        }
        guard rows.count <= 100 else { return nil }
        var steps: [Self] = []
        for row in rows {
            guard let text = row[engine == .codex ? "text" : "content"] as? String,
                  let title = text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty else { return nil }
            let status: Status
            if engine == .codex {
                guard let done = row["completed"] as? Bool else { return nil }
                status = done ? .completed : .pending
            } else {
                guard let raw = row["status"] as? String, let state = Status(rawValue: raw) else { return nil }
                status = state
            }
            steps.append(Self(title: String(title.prefix(180)), status: status))
        }
        return steps
    }
}

/// Only a known operation and a safe basename may reach the UI.
public struct ToolActivity: Sendable, Equatable {
    public enum Kind: Sendable { case read, edit, command, search, tool }
    public let id: String
    public let kind: Kind
    public let file: String?
    public let ended: Bool
    public let failed: Bool
    public let time: ContinuousClock.Instant

    static func extract(_ engine: EngineID, _ obj: [String: Any]) -> [Self] {
        func signal(_ id: Any?, _ kind: Kind, path: Any? = nil, ended: Bool = false, failed: Bool = false) -> [Self] {
            guard let id = id as? String, !id.isEmpty, id.utf8.count < 200 else { return [] }
            var file: String?
            if let path = path as? String, path.utf8.count <= 4096,
               let name = path.split(separator: "/").last, name.count <= 80,
               name.allSatisfy({ $0.isLetter || $0.isNumber || "._- ".contains($0) }) { file = String(name) }
            return [Self(id: id, kind: kind, file: file, ended: ended, failed: failed, time: .now)]
        }
        let type = obj["type"] as? String
        if engine == .dsh, type == "tool_call" || type == "tool_result" {
            let input = obj["input"] as? [String: Any]
            let kind: Kind = switch (obj["tool"] as? String)?.lowercased() {
            case "read", "read_file": .read
            case "write", "edit", "write_file": .edit
            case "bash", "shell": .command
            case "grep", "search": .search
            default: .tool
            }
            return signal(obj["callId"], kind, path: input?["path"] ?? input?["file_path"],
                          ended: type == "tool_result", failed: obj["status"] as? String == "error")
        }
        if engine == .codex, let item = obj["item"] as? [String: Any],
           type == "item.started" || type == "item.completed" {
            let kind: Kind
            switch item["type"] as? String {
            case "command_execution": kind = .command
            case "file_change": kind = .edit
            case "web_search": kind = .search
            case "mcp_tool_call": kind = .tool
            default: return []
            }
            return signal(item["id"], kind, path: (item["changes"] as? [[String: Any]])?.first?["path"],
                          ended: type == "item.completed", failed: item["status"] as? String == "failed" || (item["exit_code"] as? Int ?? 0) != 0)
        }
        guard [.claude, .workbuddy, .antigravity].contains(engine),
              type == "assistant" || type == "user",
              let message = obj["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] else { return [] }
        return blocks.prefix(64).flatMap { block -> [Self] in
            if type == "user", block["type"] as? String == "tool_result" {
                return signal(block["tool_use_id"], .tool, ended: true, failed: block["is_error"] as? Bool == true)
            }
            guard type == "assistant", block["type"] as? String == "tool_use" else { return [] }
            let input = block["input"] as? [String: Any]
            switch block["name"] as? String {
            case "Read": return signal(block["id"], .read, path: input?["file_path"])
            case "Edit", "Write", "MultiEdit": return signal(block["id"], .edit, path: input?["file_path"])
            case "Bash": return signal(block["id"], .command)
            case "Grep", "Glob", "WebSearch": return signal(block["id"], .search)
            default: return []
            }
        }
    }
}
