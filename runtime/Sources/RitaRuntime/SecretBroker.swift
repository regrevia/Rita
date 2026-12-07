import Foundation

public enum SecretBrokerError: Error, LocalizedError, Sendable, Equatable {
    case userCancelled
    case timedOut
    case emptyInput
    case invalidReference(String)
    case invalidSecretFormat(String)
    case promptUnavailable

    public var errorDescription: String? {
        switch self {
        case .userCancelled:
            return "USER_CANCELLED"
        case .timedOut:
            return "TIMEOUT"
        case .emptyInput:
            return "EMPTY_INPUT"
        case .invalidReference(let ref):
            return "INVALID_REFERENCE(\(ref))"
        case .invalidSecretFormat(let reason):
            return "FORMAT_INVALID(\(reason))"
        case .promptUnavailable:
            return "PROMPT_UNAVAILABLE"
        }
    }
}

public struct SecretBindingReceipt: Codable, Sendable, Equatable {
    public let ok: Bool
    public let reference: String
    public let masked: String
    public let timestamp: Date

    public init(ok: Bool = true, reference: String, masked: String, timestamp: Date = Date()) {
        self.ok = ok
        self.reference = reference
        self.masked = masked
        self.timestamp = timestamp
    }
}

public protocol SecretPromptProvider: Sendable {
    func promptHiddenSecret(kind: SecretBroker.SecretPromptKind) async throws -> String
}

public struct MacOSSecretPromptProvider: SecretPromptProvider {
    public init() {}

    public func promptHiddenSecret(kind: SecretBroker.SecretPromptKind) async throws -> String {
        try SecretBroker.promptHiddenSecret(kind: kind)
    }
}

/// Zero-leak cross-platform secret collector & broker:
/// - Delegates OS-native hidden collection to `SecretPromptProvider` (macOS osascript, Windows WinForms, Linux zenity).
/// - Delegates encrypted storage to `SecretStore` (macOS Keychain, Windows DPAPI, Linux libsecret).
/// - Never logs or returns raw secret values; only returns masked receipts and redacts accidental leaks.
public actor SecretBroker {
    private let secretStore: SecretStore
    private let promptProvider: SecretPromptProvider

    public init(
        secretStore: SecretStore = MacOSKeychainStore(),
        promptProvider: SecretPromptProvider = MacOSSecretPromptProvider()
    ) {
        self.secretStore = secretStore
        self.promptProvider = promptProvider
    }

    public func bindFromHiddenPrompt(
        reference: String,
        kind: SecretPromptKind,
        allowedHosts: Set<String>? = nil
    ) async throws -> SecretBindingReceipt {
        try Self.validateReference(reference)
        let raw = try await promptProvider.promptHiddenSecret(kind: kind)
        return try await bindInMemory(
            reference: reference,
            rawSecret: raw,
            requireHTTPSURL: (kind == .webhookURL),
            allowedHosts: allowedHosts
        )
    }

    public func bindInMemory(
        reference: String,
        rawSecret: String,
        requireHTTPSURL: Bool = false,
        allowedHosts: Set<String>? = nil
    ) async throws -> SecretBindingReceipt {
        try Self.validateReference(reference)
        let trimmed = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SecretBrokerError.emptyInput }
        guard !trimmed.contains("\n"), !trimmed.contains("\r") else {
            throw SecretBrokerError.invalidSecretFormat("multiline_not_allowed")
        }
        guard trimmed.count <= 2048 else {
            throw SecretBrokerError.invalidSecretFormat("too_long")
        }

        if requireHTTPSURL {
            try Self.validateHTTPSWebhookURL(trimmed, allowedHosts: allowedHosts)
        }

        try await secretStore.setSecret(trimmed, account: reference)
        return SecretBindingReceipt(
            ok: true,
            reference: reference,
            masked: Self.maskSecret(trimmed)
        )
    }

    public func hasSecret(reference: String) async throws -> Bool {
        let val = try await secretStore.getSecret(account: reference)
        return val != nil && !(val?.isEmpty ?? true)
    }

    public func deleteSecret(reference: String) async throws {
        try await secretStore.deleteSecret(account: reference)
    }

    // MARK: - Static Prompts & Validation (Zero User-Controlled Script Interpolation)

    public enum SecretPromptKind: Sendable {
        case apiKey
        case webhookURL
        case accessToken

        fileprivate var staticAppleScript: String {
            switch self {
            case .apiKey:
                return #"set r to (display dialog "请粘贴 API Key（将直接存入 macOS 钥匙串，不会进入聊天记录）。" default answer "" with hidden answer with title "Rita 本机密钥配置" buttons {"取消", "保存"} default button "保存" giving up after 120)"#
                    + "\n"
                    + #"if gave up of r then return "__RITA_TIMEOUT__""#
                    + "\n"
                    + #"return text returned of r"#
            case .webhookURL:
                return #"set r to (display dialog "请粘贴完整的 HTTPS Webhook 地址（将直接存入 macOS 钥匙串，不会进入聊天记录）。" default answer "" with hidden answer with title "Rita 本机 Webhook 配置" buttons {"取消", "保存"} default button "保存" giving up after 120)"#
                    + "\n"
                    + #"if gave up of r then return "__RITA_TIMEOUT__""#
                    + "\n"
                    + #"return text returned of r"#
            case .accessToken:
                return #"set r to (display dialog "请粘贴访问令牌（将直接存入 macOS 钥匙串，不会进入聊天记录）。" default answer "" with hidden answer with title "Rita 本机凭据配置" buttons {"取消", "保存"} default button "保存" giving up after 120)"#
                    + "\n"
                    + #"if gave up of r then return "__RITA_TIMEOUT__""#
                    + "\n"
                    + #"return text returned of r"#
            }
        }
    }

    public static func promptHiddenSecret(kind: SecretPromptKind) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", kind.staticAppleScript]
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        process.standardOutput = outPipe
        // Discard stderr to ensure no accidental secret leakage in error streams
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw SecretBrokerError.promptUnavailable
        }
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw SecretBrokerError.userCancelled
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let raw = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw == "__RITA_TIMEOUT__" {
            throw SecretBrokerError.timedOut
        }
        guard !raw.isEmpty else {
            throw SecretBrokerError.emptyInput
        }
        return raw
    }

    public static func validateReference(_ ref: String) throws {
        // Strict safe identifier: e.g. `api-bot:uuid`, `webhook:wecom_ops`
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ":-_."))
        guard !ref.isEmpty, ref.count <= 128,
              ref.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              !ref.contains("..") else {
            throw SecretBrokerError.invalidReference(ref)
        }
    }

    public static func validateHTTPSWebhookURL(_ raw: String, allowedHosts: Set<String>?) throws {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            throw SecretBrokerError.invalidSecretFormat("https_required")
        }
        guard url.user == nil, url.password == nil, url.fragment == nil else {
            throw SecretBrokerError.invalidSecretFormat("disallowed_url_components")
        }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" {
            throw SecretBrokerError.invalidSecretFormat("loopback_disallowed")
        }
        if let allowedHosts, !allowedHosts.isEmpty, !allowedHosts.contains(host) {
            throw SecretBrokerError.invalidSecretFormat("host_not_allowed")
        }
    }

    public static func maskSecret(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let host = url.host {
            let tail = String(trimmed.suffix(4))
            return "\(host)/***\(tail)"
        }
        if trimmed.count <= 8 {
            return "****"
        }
        let prefix = String(trimmed.prefix(3))
        let suffix = String(trimmed.suffix(4))
        return "\(prefix)***\(suffix)"
    }

    public static func redact(_ text: String, secrets: [String]) -> String {
        var result = text
        for secret in secrets where secret.count >= 6 {
            result = result.replacingOccurrences(of: secret, with: maskSecret(secret))
        }
        return result
    }
}
