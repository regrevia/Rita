import Foundation
import RitaProtocol

/// Fetches live Codex usage quota from `https://chatgpt.com/backend-api/wham/usage`
/// using the active `~/.codex/auth.json` OAuth credentials (including `ccswitch` accounts
/// configured with `model_provider = "custom"` pointing to official ChatGPT).
public struct CodexQuotaFetcher: Sendable {
    private let homeDirectory: String

    public init(homeDirectory: String = NSHomeDirectory()) {
        self.homeDirectory = homeDirectory
    }

    public func fetchLiveQuota(channelMode: CodexChannelMode?) async -> EngineQuotaInfo? {
        // Only query official ChatGPT endpoint when using official default or ccswitch official custom mode
        if channelMode == .customRelay {
            return nil
        }

        let authPath = (homeDirectory as NSString).appendingPathComponent(".codex/auth.json")
        guard let authData = try? Data(contentsOf: URL(fileURLWithPath: authPath)),
              let authJSON = try? JSONSerialization.jsonObject(with: authData) as? [String: Any] else {
            return nil
        }

        let tokens = authJSON["tokens"] as? [String: Any]
        let accessToken = (tokens?["access_token"] as? String) ?? (authJSON["access_token"] as? String)
        let accountID = (tokens?["account_id"] as? String) ?? (authJSON["account_id"] as? String)

        guard let accessToken, !accessToken.isEmpty else {
            return nil
        }

        guard let url = URL(string: "https://chatgpt.com/backend-api/wham/usage") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return Self.parseUsageResponse(data: data, channelMode: channelMode)
        } catch {
            return nil
        }
    }

    public static func parseUsageResponse(data: Data, channelMode: CodexChannelMode?) -> EngineQuotaInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let email = root["email"] as? String
        let planType = root["plan_type"] as? String
        let rateLimit = root["rate_limit"] as? [String: Any]
        let limitReached = (rateLimit?["limit_reached"] as? Bool) ?? false
        let allowed = (rateLimit?["allowed"] as? Bool) ?? true

        let primary = parseWindow(rateLimit?["primary_window"] as? [String: Any])
        let secondary = parseWindow(rateLimit?["secondary_window"] as? [String: Any])

        // Choose the most constrained active window for the summary ring
        let windows = [primary, secondary].compactMap { $0 }
        let constrained = windows.min(by: { $0.remainingRatio < $1.remainingRatio })

        let remainingRatio: Double
        if limitReached || !allowed {
            remainingRatio = constrained?.remainingRatio ?? 0.0
        } else {
            remainingRatio = constrained?.remainingRatio ?? 1.0
        }

        let isExhausted = limitReached || !allowed || remainingRatio <= 0.001
        let channelNote: String? = (channelMode == .officialChatGPTViaCustom) ? "ccswitch" : nil

        var codexBuckets: [QuotaBucketDetail] = []
        if let primary {
            let label = primary.limitWindowSeconds >= 86400 ? "每周限额" : "窗口限额"
            codexBuckets.append(QuotaBucketDetail(
                id: "codex-primary",
                label: label,
                remainingRatio: isExhausted ? 0.0 : primary.remainingRatio,
                resetAfterSeconds: primary.resetAfterSeconds
            ))
        }
        if let secondary {
            let label = secondary.limitWindowSeconds >= 86400 ? "每周限额" : "5 小时限额"
            codexBuckets.append(QuotaBucketDetail(
                id: "codex-secondary",
                label: label,
                remainingRatio: secondary.remainingRatio,
                resetAfterSeconds: secondary.resetAfterSeconds
            ))
        }
        let groups = codexBuckets.isEmpty ? [] : [QuotaGroupDetail(name: email ?? "Codex", buckets: codexBuckets)]

        return EngineQuotaInfo(
            engineID: .codex,
            accountLabel: email,
            planType: planType,
            remainingRatio: isExhausted ? 0.0 : remainingRatio,
            isExhausted: isExhausted,
            resetAfterSeconds: constrained?.resetAfterSeconds,
            resetAt: constrained?.resetAt,
            primaryWindow: primary,
            secondaryWindow: secondary,
            groups: groups,
            channelNote: channelNote,
            fetchedAt: Date()
        )
    }

    private static func parseWindow(_ dict: [String: Any]?) -> QuotaWindow? {
        guard let dict else { return nil }
        let used: Double
        if let d = dict["used_percent"] as? Double {
            used = d
        } else if let i = dict["used_percent"] as? Int {
            used = Double(i)
        } else {
            return nil
        }
        let windowSecs = (dict["limit_window_seconds"] as? Int) ?? 0
        let resetAfter = (dict["reset_after_seconds"] as? Int) ?? 0
        let resetAt: Date? = (dict["reset_at"] as? TimeInterval).map { Date(timeIntervalSince1970: $0) }
        return QuotaWindow(
            usedPercent: used,
            limitWindowSeconds: windowSecs,
            resetAfterSeconds: resetAfter,
            resetAt: resetAt
        )
    }
}
