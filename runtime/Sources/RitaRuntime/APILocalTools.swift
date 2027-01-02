import Foundation
import Darwin
import RitaProtocol

public enum APITool: String, CaseIterable, Codable, Sendable {
    case list_directory, read_file, shell

    var parameter: String { self == .shell ? "command" : "path" }

    func schema(_ format: APIBotProtocol) -> [String: Any] {
        let description = switch self {
        case .shell: "Run a non-interactive shell command in the workspace. Timeout 120 seconds."
        case .list_directory: "List a relative workspace directory. Use . for the root."
        case .read_file: "Read a UTF-8 file by relative workspace path."
        }
        let function: [String: Any] = ["name": rawValue, "description": description,
            "parameters": ["type": "object", "properties": [parameter: ["type": "string"]],
                           "required": [parameter], "additionalProperties": false] as [String: Any]]
        if format == .responses { return function.merging(["type": "function"]) { a, _ in a } }
        return ["type": "function", "function": function]
    }
}

public struct APIToolPolicy: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case chat, ask, automatic }
    public var mode: Mode = .chat
    public init() {}
    public var enabled: Set<APITool> {
        switch mode {
        case .chat: []
        case .ask, .automatic: Set(APITool.allCases)
        }
    }
}

public struct APILocalTools: Sendable {
    private var turnLease: WorkspaceLease?

    /// A parallel turn already owns its checkout. Reopening it for flock would wait on itself.
    public func sharing(_ lease: WorkspaceLease?) -> Self {
        var copy = self
        copy.turnLease = lease
        return copy
    }

    let enabled: Set<APITool>
    let directory: String
    let authorize: @Sendable (APITool, String) async -> Bool
    let activity: @Sendable (ToolActivity) async -> Void

    public init(policy: APIToolPolicy, directory: String, readOnly: Bool = false,
                authorize: @escaping @Sendable (APITool, String) async -> Bool,
                activity: @escaping @Sendable (ToolActivity) async -> Void) {
        self.enabled = readOnly ? policy.enabled.subtracting([.shell]) : policy.enabled
        self.directory = directory
        self.authorize = authorize
        self.activity = activity
    }

    func execute(name: String, arguments: String) async throws -> String {
        try Task.checkCancellation()
        guard let tool = APITool(rawValue: name), enabled.contains(tool),
              arguments.utf8.count <= 65536,
              let object = try? JSONDecoder().decode([String:String].self, from: Data(arguments.utf8)),
              object.count == 1, let value = object[tool.parameter], !value.isEmpty, !value.contains("\0"),
              directory.hasPrefix("/"), directory != "/" else { return "Tool or argument unavailable." }
        guard await authorize(tool, value) else { throw APIToolError.denied }
        try Task.checkCancellation()
        let id = UUID().uuidString
        func signal(_ ended: Bool, _ failed: Bool) async {
            let kind: ToolActivity.Kind = tool == .shell ? .command : .read
            await activity(ToolActivity(id: id, kind: kind, file: nil,
                command: tool == .shell ? ToolActivity.preview(value) : nil,
                ended: ended, failed: failed, time: .now))
        }
        await signal(false, false)
        do {
            let result: String
            if tool == .shell {
                let lease = try await WorkspaceLease.acquire(directory: directory, engine: nil, resumeSessionID: nil, permissionMode: .full, existing: turnLease)
                defer { withExtendedLifetime(lease) {} }
                result = try await shell(value)
            } else {
                result = try read(value, list: tool == .list_directory)
            }
            await signal(true, tool == .shell && !result.hasPrefix("exit 0\n"))
            return result
        } catch {
            await signal(true, true)
            try Task.checkCancellation()
            return error is APIToolError ? "Command timed out. Do not retry." : "Local tool failed or path not allowed."
        }
    }

    // Resolve each component relative to an open directory. Never follow links or open devices.
    private func read(_ path: String, list: Bool) throws -> String {
        var fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard !path.hasPrefix("/"), !parts.contains(where: { $0.hasPrefix(".") }) else { throw CocoaError(.fileReadNoPermission) }
        for (index, part) in parts.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | ((list || index < parts.count - 1) ? O_DIRECTORY : 0)
            let next = openat(fd, String(part), flags)
            guard next >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
            close(fd)
            fd = next
        }
        if list {
            guard let dir = fdopendir(dup(fd)) else { throw CocoaError(.fileReadNoPermission) }
            defer { closedir(dir) }
            var names: [String] = []
            while let entry = readdir(dir), names.count < 256 {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                if !name.hasPrefix(".") { names.append(name) }
            }
            return String(names.sorted().joined(separator: "\n").prefix(16000))
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw CocoaError(.fileReadNoPermission) }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 32768) ?? Data()
        guard !data.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
        return String(decoding: data, as: UTF8.self) + (info.st_size > data.count ? "\n[truncated]" : "")
    }

    private func shell(_ command: String) async throws -> String {
        try Task.checkCancellation()
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.environment = CLIRunner.sanitizedEnvironment(from: ProcessInfo.processInfo.environment)
            .filter { !$0.key.lowercased().hasSuffix("_proxy") }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw CocoaError(.fileReadUnknown) }
        try process.run()
        let pid = process.processIdentifier
        let group = getpgid(pid) == pid
        defer {
            if group && process.isRunning { killpg(pid, SIGKILL) }
            else if process.isRunning { kill(pid, SIGKILL) }
            try? pipe.fileHandleForReading.close()
        }
        let deadline = ContinuousClock.now + .seconds(120)
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw APIToolError.timeout }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                data.append(contentsOf: buffer.prefix(min(n, 32768 - data.count)))
            } else if !process.isRunning { break }
            else { try await Task.sleep(for: .milliseconds(25)) }
        }
        return "exit \(process.terminationStatus)\n" + String(decoding: data, as: UTF8.self) + (data.count == 32768 ? "\n[truncated]" : "")
    }
}

enum APIToolError: LocalizedError {
    case denied, timeout, invalidResponse, limit
    var errorDescription: String? {
        switch self {
        case .denied: "本次工具调用未获允许，已停止。"
        case .timeout: "命令超时。"
        case .invalidResponse: "模型未返回完整的工具调用或回复，请检查模型是否支持工具。"
        case .limit: "本次工具调用过多，已停止。"
        }
    }
}
