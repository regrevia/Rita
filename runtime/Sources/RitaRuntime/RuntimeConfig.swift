import Foundation
import Security

public struct RuntimeConfig: Sendable {
    public let dataDir: URL
    public let dbPath: String
    public let socketPath: String?
    public let tcpAddress: String?
    public let authToken: String
    public let keychainService: String

    public init(
        dataDir: URL,
        dbPath: String,
        socketPath: String?,
        tcpAddress: String?,
        authToken: String,
        keychainService: String = "app.rita.desktop"
    ) {
        self.dataDir = dataDir
        self.dbPath = dbPath
        self.socketPath = socketPath
        self.tcpAddress = tcpAddress
        self.authToken = authToken
        self.keychainService = keychainService
    }

    public static func fromEnvironment(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> RuntimeConfig {
        let defaultDataDir: URL = {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            return appSupport.appendingPathComponent("Rita", isDirectory: true)
        }()

        let dataDir: URL
        if let customDir = env["RITA_DATA_DIR"], !customDir.isEmpty {
            dataDir = URL(fileURLWithPath: (customDir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            dataDir = defaultDataDir
        }

        let dbPath: String
        if let customDB = env["RITA_DB_PATH"], !customDB.isEmpty {
            dbPath = (customDB as NSString).expandingTildeInPath
        } else {
            dbPath = dataDir.appendingPathComponent("rita.db").path
        }

        let socketPath: String?
        if let customSock = env["RITA_SOCKET_PATH"] {
            socketPath = customSock.isEmpty ? nil : (customSock as NSString).expandingTildeInPath
        } else {
            socketPath = dataDir.appendingPathComponent("runtime.sock").path
        }

        let tcpAddress: String?
        if let addr = env["RITA_RUNTIME_ADDR"], !addr.isEmpty {
            tcpAddress = addr
        } else {
            tcpAddress = nil
        }

        let token: String
        if let provided = env["RITA_RUNTIME_TOKEN"], !provided.isEmpty {
            token = provided
        } else {
            token = Self.generateSecureToken()
        }

        return RuntimeConfig(
            dataDir: dataDir,
            dbPath: dbPath,
            socketPath: socketPath,
            tcpAddress: tcpAddress,
            authToken: token
        )
    }

    public static func generateSecureToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }
}
