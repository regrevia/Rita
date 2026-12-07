import Foundation
import RitaProtocol

/// Fetches live official Antigravity quota via `agy usage --json`.
public struct AntigravityQuotaFetcher: Sendable {
    private let prober: EngineProber

    public init(prober: EngineProber = EngineProber()) {
        self.prober = prober
    }

    public func fetchLiveQuota() async -> EngineQuotaInfo? {
        guard let agyPath = prober.resolveExecutable(for: .antigravity) else {
            return nil
        }

        let outputData: Data? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: agyPath)
                proc.arguments = ["usage", "--json"]
                proc.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = FileHandle.nullDevice

                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }

                final class DataBox: @unchecked Sendable {
                    var data = Data()
                }
                let box = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }

                let deadline = Date().addingTimeInterval(8.0)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.03)
                }
                if proc.isRunning {
                    proc.terminate()
                    continuation.resume(returning: nil)
                    return
                }
                _ = group.wait(timeout: .now() + 1.0)
                continuation.resume(returning: proc.terminationStatus == 0 ? box.data : nil)
            }
        }

        guard let outputData else { return nil }
        return Self.parseUsageJSON(outputData)
    }

    public static func parseUsageJSON(_ data: Data, now: Date = Date()) -> EngineQuotaInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let cmdData = command["data"] as? [String: Any],
              let groups = cmdData["groups"] as? [[String: Any]] else {
            return nil
        }

        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()

        var parsedBuckets: [(groupName: String, id: String, window: String, remaining: Double, resetAt: Date?)] = []
        for group in groups {
            let groupName = (group["name"] as? String) ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for b in buckets {
                let id = (b["id"] as? String) ?? ""
                let window = (b["window"] as? String) ?? ""
                let rem: Double
                if let d = b["remaining_fraction"] as? Double {
                    rem = d
                } else if let i = b["remaining_fraction"] as? Int {
                    rem = Double(i)
                } else {
                    continue
                }
                var resetDate: Date? = nil
                if let rawReset = b["reset_time"] as? String, !rawReset.hasPrefix("1970-01-01") {
                    resetDate = isoWithFrac.date(from: rawReset) ?? isoPlain.date(from: rawReset)
                }
                parsedBuckets.append((groupName, id, window, max(0, min(1, rem)), resetDate))
            }
        }

        guard !parsedBuckets.isEmpty else { return nil }

        // Prefer Gemini Models group as primary summary, picking the most constrained bucket
        let geminiBuckets = parsedBuckets.filter { $0.groupName.localizedCaseInsensitiveContains("gemini") }
        let candidates = geminiBuckets.isEmpty ? parsedBuckets : geminiBuckets
        guard let constrained = candidates.min(by: { $0.remaining < $1.remaining }) else {
            return nil
        }

        let resetSeconds: Int? = constrained.resetAt.map { max(0, Int($0.timeIntervalSince(now))) }
        let primaryWindow = QuotaWindow(
            usedPercent: (1.0 - constrained.remaining) * 100.0,
            limitWindowSeconds: constrained.window == "weekly" ? 604800 : 18000,
            resetAfterSeconds: resetSeconds ?? 0,
            resetAt: constrained.resetAt
        )

        return EngineQuotaInfo(
            engineID: .antigravity,
            accountLabel: constrained.groupName,
            planType: constrained.window,
            remainingRatio: constrained.remaining,
            isExhausted: constrained.remaining <= 0.005,
            resetAfterSeconds: resetSeconds,
            resetAt: constrained.resetAt,
            primaryWindow: primaryWindow,
            secondaryWindow: nil,
            channelNote: "官方",
            fetchedAt: now
        )
    }
}
