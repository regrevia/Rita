import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(Security)
import Security
#endif

/// Cross-platform OS primitives so RitaRuntime & `rita web` stay portable across macOS, Linux, and Windows.
public enum PlatformCompat {
    public static func secureRandomHex(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: max(1, byteCount))
        #if canImport(Security)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        #endif
        var rng = SystemRandomNumberGenerator()
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func setOwnerOnlyPermissions(path: String) {
        #if canImport(Darwin) || canImport(Glibc)
        _ = chmod(path, 0o600)
        #endif
    }
}

/// Owner-only (`0600`) file-backed `SecretStore` for Linux / Windows (or headless environments without macOS Keychain).
public actor FileBackedSecretStore: SecretStore {
    private let fileURL: URL

    public init(directory: URL, filename: String = ".secrets.json") {
        self.fileURL = directory.appendingPathComponent(filename)
    }

    public func setSecret(_ value: String, account: String) async throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var map = loadMap()
        map[account] = value
        try persistMap(map)
    }

    public func getSecret(account: String) async throws -> String? {
        loadMap()[account]
    }

    public func deleteSecret(account: String) async throws {
        var map = loadMap()
        map.removeValue(forKey: account)
        try persistMap(map)
    }

    private func loadMap() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func persistMap(_ map: [String: String]) throws {
        let data = try JSONEncoder().encode(map)
        try data.write(to: fileURL, options: [.atomic])
        PlatformCompat.setOwnerOnlyPermissions(path: fileURL.path)
    }
}
