import Foundation

/// Discussion members share a snapshot. Writers take turns in the same checkout.
public struct RoundWorkflow: Sendable {
    public let readers: [RelayParticipant]
    public let writers: [RelayParticipant]
    public let discussions: Int
    public let builds: Int
    public var steps: Int { discussions + builds * writers.count }

    public init?(_ members: [RelayParticipant]) {
        guard let first = members.first?.rounds, let last = members.last?.rounds,
              (1...9).contains(first), (1...9).contains(last), members.count == 4,
              Set(members.map(\.participantKey)).count == 4,
              members.prefix(2).allSatisfy({ $0.rounds == first && $0.allowsEdits == false }),
              members.suffix(2).allSatisfy({ $0.rounds == last && $0.allowsEdits == true }) else { return nil }
        readers = Array(members.prefix(2))
        writers = Array(members.suffix(2))
        discussions = first
        builds = last
    }

    public func members(at step: Int) -> [RelayParticipant] {
        guard (1...steps).contains(step) else { return [] }
        return step <= discussions ? readers : [writers[(step - discussions - 1) % writers.count]]
    }

    public func label(at step: Int) -> String {
        step <= discussions ? "讨论 \(step)/\(discussions)" : "开发 \((step - discussions - 1) / writers.count + 1)/\(builds)"
    }

    public static func parse(_ text: String) -> RelayIntentPlan? {
        guard text.contains("轮"), text.contains("讨论"),
              !["不开发", "不要", "先确认", "只讨论", "是否", "比如", "如何", "？", "?"].contains(where: text.contains) else { return nil }
        let normalized = text.lowercased().replacingOccurrences(of: "antigravtity", with: "antigravity")
        let names: [String: EngineID] = ["claude": .claude, "claude code": .claude, "antigravity": .antigravity,
                                         "agy": .antigravity, "gpt": .codex, "chatgpt": .codex, "codex": .codex, "workbuddy": .workbuddy]
        let matches = normalized.matches(of: /(?:claude code|claude|antigravity|agy|chatgpt|gpt|codex|workbuddy)(?![a-z0-9_-])/)
        let ids = matches.compactMap { names[String($0.output)] }
        guard ids.count == 4, Set(ids).count == 4, matches.allSatisfy({ normalized[..<$0.range.lowerBound].last.map { !$0.isASCII || !$0.isLetter } ?? true }) else { return nil }
        let split = matches[2].range.lowerBound
        let left = normalized[..<split], right = normalized[split...]
        func count(_ clause: Substring) -> Int? {
            let numbers = clause.matches(of: /([0-9一二两三四五六七八九十]+)\s*轮/)
            guard numbers.count == 1, numbers[0].1.count == 1, let digit = numbers[0].1.first, digit != "0", digit != "十" else { return nil }
            return digit == "两" ? 2 : digit.wholeNumberValue
        }
        guard left.contains("讨论"), !left.contains("开发"), let n = count(left), let m = count(right),
              normalized[matches[2].range.upperBound..<matches[3].range.lowerBound].wholeMatch(of: /[\s、和与及@,，+]*/) != nil,
              normalized[matches[3].range.upperBound...].range(of: #"^\s*(?:负责|各)?\s*(?:开发|实现)\s*[1-9一二两三四五六七八九]\s*轮"#, options: .regularExpression) != nil else { return nil }
        let members = ids.enumerated().map { i, id in
            var member = RelayParticipant(engineID: id, role: i < 2 ? "讨论" : "开发实现", allowsEdits: i >= 2)
            member.rounds = i < 2 ? n : m
            return member
        }
        return RelayIntentPlan(goal: text, participants: members, maxRounds: n + 2 * m)
    }
}
