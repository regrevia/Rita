import Foundation
import RitaProtocol

/// Display-only. A balance without a denominator is never an exhaustion signal.
public struct ProviderUsage: Sendable, Equatable {
    public let remaining: Double
    public let total: Double?
    public let unit: String
    public let source: String
    public let date: Date
    public var ratio: Double? { total.map { min(1, remaining / $0) } }

    public init?(remaining: Double, total: Double?, unit: String, source: String, date: Date = Date()) {
        guard remaining.isFinite, remaining >= 0, !unit.isEmpty, unit.count <= 12,
              unit.allSatisfy({ $0.isLetter || "%¥$€".contains($0) }) else { return nil }
        if let total, !total.isFinite || total <= 0 || remaining > total { return nil }
        self.remaining = remaining
        self.total = total
        self.unit = unit
        self.source = source
        self.date = date
    }
}

struct UsageSource: Decodable, Sendable {
    let plugin: String?
    let remaining: String
    let total: String?
    let unit: String

    func read(_ value: JSONValue, source: String, date: Date) -> ProviderUsage? {
        func number(_ path: String) -> Double? {
            var current = value
            for key in path.split(separator: ".") {
                guard case .object(let fields) = current, let field = fields[String(key)] else { return nil }
                current = field
            }
            switch current {
            case .double(let n): return n
            case .int(let n): return Double(n)
            case .string(let s): return Double(s)
            default: return nil
            }
        }
        guard let balance = number(remaining) else { return nil }
        let limit = total.flatMap(number)
        guard total == nil || limit != nil else { return nil }
        return ProviderUsage(remaining: balance, total: unit == "%" ? 100 : limit,
                             unit: unit, source: source, date: date)
    }
}

extension RitaRuntimeCore {
    public func usageDirectory() throws -> URL {
        let folder = config.dataDir.appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("sources.json")
        if !FileManager.default.fileExists(atPath: file.path) {
            let template = #"{ "engine:workbuddy": { "remaining": "credits", "unit": "积分" } }"#
            try Data(template.utf8).write(to: file, options: .withoutOverwriting)
        }
        return folder
    }

    public func recordWorkBuddyCredits(_ credits: Double?, synced: Bool = false) throws {
        let file = try usageDirectory().appendingPathComponent("workbuddy-manual.json")
        if let credits {
            guard credits.isFinite, credits >= 0 else { throw CocoaError(.fileWriteUnknown) }
            try JSONEncoder().encode(["credits": credits, "synced": synced ? 1 : 0]).write(to: file, options: .atomic)
        } else if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// The configuration selects enabled plugins or local, non-secret snapshots only.
    public func providerUsage() async throws -> [String: ProviderUsage] {
        let folder = config.dataDir.appendingPathComponent("usage")
        let file = folder.appendingPathComponent("sources.json")
        var result: [String: ProviderUsage] = [:]
        if let observed = await cliRunner.claudeUsage.latest() { result["engine:claude"] = observed }
        let manual = folder.appendingPathComponent("workbuddy-manual.json")
        if let data = try? Data(contentsOf: manual),
           let record = try? JSONDecoder().decode([String: Double].self, from: data), let balance = record["credits"],
           let date = try? manual.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            result["engine:workbuddy"] = ProviderUsage(remaining: balance, total: nil, unit: "积分", source: record["synced"] == 1 ? "WorkBuddy" : "manual", date: date)
        }
        let sources: [String: UsageSource]
        if FileManager.default.fileExists(atPath: file.path) {
            sources = try JSONDecoder().decode([String: UsageSource].self, from: Data(contentsOf: file))
        } else {
            sources = ["engine:workbuddy": UsageSource(plugin: nil, remaining: "credits", total: nil, unit: "积分")]
        }
        let enabled = await pluginHost.listPlugins().filter { $0.enabled && $0.manifest.hooks.contains(.quota) }
        var responses: [String: JSONValue] = [:]
        await withTaskGroup(of: (String, JSONValue?).self) { group in
            for plugin in enabled where sources.values.contains(where: { $0.plugin == plugin.id }) {
                group.addTask { [pluginHost] in
                    (plugin.id, try? await pluginHost.invokeRPC(pluginID: plugin.id, method: "hook/quota", timeoutSeconds: 3))
                }
            }
            for await (id, response) in group { responses[id] = response }
        }
        for (key, spec) in sources {
            guard key.hasPrefix("engine:") || key.hasPrefix("api:"),
                  key.allSatisfy({ $0.isLetter || $0.isNumber || ":-_".contains($0) }) else { continue }
            if key != "engine:workbuddy" { result[key] = nil }
            if let plugin = spec.plugin {
                if let value = responses[plugin], let usage = spec.read(value, source: plugin, date: Date()) { result[key] = usage }
            } else {
                let snapshot = folder.appendingPathComponent(key.replacingOccurrences(of: ":", with: "-") + ".json")
                guard let info = try? snapshot.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                      info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? 0) <= 262144,
                      let date = info.contentModificationDate, let data = try? Data(contentsOf: snapshot),
                      let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
                if let usage = spec.read(value, source: snapshot.lastPathComponent, date: date) { result[key] = usage }
            }
        }
        return result
    }
}

/// Only explicit utilization from Claude's structured rate-limit event, never token cost.
actor ClaudeUsage {
    private var windows: [String: (ProviderUsage, Date)] = [:]

    func record(_ line: String) {
        struct Event: Decodable {
            struct Info: Decodable {
                let utilization: Double
                let rateLimitType: String
                let resetsAt: Double
            }
            let type: String
            let rate_limit_info: Info
        }
        guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)),
              event.type == "rate_limit_event" else { return }
        let info = event.rate_limit_info
        guard (0...1).contains(info.utilization), ["five_hour", "seven_day"].contains(info.rateLimitType),
              let usage = ProviderUsage(remaining: (1 - info.utilization) * 100, total: 100, unit: "%",
                                        source: info.rateLimitType == "five_hour" ? "Claude 5h" : "Claude 7d") else { return }
        windows[info.rateLimitType] = (usage, Date(timeIntervalSince1970: info.resetsAt))
    }

    func latest() -> ProviderUsage? {
        windows.values.filter { $0.1 > Date() && $0.0.date.timeIntervalSinceNow > -900 }
            .map(\.0).min { $0.remaining < $1.remaining }
    }
}

/// CodeBuddy reports the cost of one turn, never an account balance.
final class WorkBuddyMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var credits: Double?
    var lastCost: Double? { lock.withLock { credits } }

    func record(_ line: String) {
        struct Event: Decodable {
            struct Metadata: Decodable {
                struct Turn: Decodable {
                    struct Total: Decodable { let credits: Double?; let creditStatus: String? }
                    let scope: String
                    let total: Total
                }
                enum CodingKeys: String, CodingKey { case turn = "codebuddy.ai/turnUsage" }
                let turn: Turn?
            }
            let type: String
            let _meta: Metadata?
        }
        guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)),
              event.type == "result" else { return }
        let turn = event._meta?.turn
        lock.withLock {
            guard turn?.scope == "turn", turn?.total.creditStatus == "known",
                  let amount = turn?.total.credits, amount.isFinite, amount >= 0 else {
                credits = nil
                return
            }
            credits = amount
        }
    }
}
