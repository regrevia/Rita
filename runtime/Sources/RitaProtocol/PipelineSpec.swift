import Foundation

public enum PipelinePermission: String, Codable, Sendable, CaseIterable, Equatable {
    case read
    case edit
    case full

    public var botPermissionMode: BotPermissionMode {
        switch self {
        case .read: return .ask
        case .edit: return .acceptEdits
        case .full: return .full
        }
    }
}

public struct PipelineStep: Codable, Sendable, Equatable {
    public let id: String?
    public let engine: EngineID
    public let model: String?
    public let role: String?
    public let permission: PipelinePermission?
    public let prompt: String
    public let timeoutSeconds: Int?

    public var effectivePermission: PipelinePermission {
        permission ?? .read
    }

    public init(
        id: String? = nil,
        engine: EngineID,
        model: String? = nil,
        role: String? = nil,
        permission: PipelinePermission? = nil,
        prompt: String,
        timeoutSeconds: Int? = nil
    ) {
        self.id = id
        self.engine = engine
        self.model = model
        self.role = role
        self.permission = permission
        self.prompt = prompt
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct PipelineConfig: Codable, Sendable, Equatable {
    public let name: String?
    public let workingDirectory: String?
    public let website: String?
    public let threadID: String?
    public let evaluator: PipelineStep?
    public let steps: [PipelineStep]

    public var allSteps: [PipelineStep] {
        steps + (evaluator.map { [$0] } ?? [])
    }

    public init(
        name: String? = nil,
        workingDirectory: String? = nil,
        website: String? = nil,
        threadID: String? = nil,
        evaluator: PipelineStep? = nil,
        steps: [PipelineStep]
    ) {
        self.name = name
        self.workingDirectory = workingDirectory
        self.website = website
        self.threadID = threadID
        self.evaluator = evaluator
        self.steps = steps
    }

    public func overridingWebsite(_ website: String) -> PipelineConfig {
        PipelineConfig(
            name: name,
            workingDirectory: workingDirectory,
            website: website,
            threadID: threadID,
            evaluator: evaluator,
            steps: steps
        )
    }
}

public struct PipelineEvent: Codable, Sendable, Equatable {
    public let type: String
    public let step: String?
    public let engine: String?
    public let model: String?
    public let text: String?
    public let unlimited: Bool?
    public let error: String?

    public init(
        type: String,
        step: String? = nil,
        engine: String? = nil,
        model: String? = nil,
        text: String? = nil,
        unlimited: Bool? = nil,
        error: String? = nil
    ) {
        self.type = type
        self.step = step
        self.engine = engine
        self.model = model
        self.text = text
        self.unlimited = unlimited
        self.error = error
    }
}

public struct PipelineValidationResult: Sendable, Equatable {
    public let warnings: [String]

    public init(warnings: [String] = []) {
        self.warnings = warnings
    }
}

public enum PipelineError: Error, LocalizedError, Sendable, Equatable {
    case usage(String)
    case validation(String)
    case stepTimedOut(step: String, timeoutSeconds: Int)
    case stepNoResult(step: String)
    case outputCapExceeded(step: String, maxBytes: Int)
    case stepFailed(step: String, message: String)

    public var exitCode: Int32 {
        switch self {
        case .usage, .validation: return 64
        case .stepTimedOut: return 4
        case .stepNoResult, .outputCapExceeded, .stepFailed: return 3
        }
    }

    public var errorDescription: String? {
        switch self {
        case .usage(let msg), .validation(let msg):
            return msg
        case .stepTimedOut(let step, let timeoutSeconds):
            return "步骤 \(step) 超时（\(timeoutSeconds)s）"
        case .stepNoResult(let step):
            return "步骤 \(step) 未产生结果"
        case .outputCapExceeded(let step, let maxBytes):
            let mib = max(1, maxBytes / 1_048_576)
            return "步骤 \(step) 输出超过 \(mib) MiB 上限"
        case .stepFailed(let step, let message):
            return "步骤 \(step) 失败：\(message)"
        }
    }
}

public struct PipelineCLIOptions: Sendable, Equatable {
    public let configPath: String
    public let unlimited: Bool
    public let json: Bool
    public let validateOnly: Bool
    public let websiteOverride: String?

    public init(
        configPath: String,
        unlimited: Bool = false,
        json: Bool = false,
        validateOnly: Bool = false,
        websiteOverride: String? = nil
    ) {
        self.configPath = configPath
        self.unlimited = unlimited
        self.json = json
        self.validateOnly = validateOnly
        self.websiteOverride = websiteOverride
    }

    public static func parse(arguments args: [String]) throws -> PipelineCLIOptions {
        var configPath: String?
        var unlimited = false
        var json = false
        var validateOnly = false
        var websiteOverride: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--config", "-f":
                guard i + 1 < args.count else {
                    throw PipelineError.usage("缺少 --config 文件")
                }
                configPath = args[i + 1]
                i += 2
            case "--unlimited":
                unlimited = true
                i += 1
            case "--json":
                json = true
                i += 1
            case "--website":
                guard i + 1 < args.count else {
                    throw PipelineError.usage("缺少 --website 地址")
                }
                websiteOverride = args[i + 1]
                i += 2
            case "validate":
                validateOnly = true
                i += 1
            default:
                throw PipelineError.usage("未知参数: \(args[i])")
            }
        }
        guard let configPath else {
            throw PipelineError.usage("用法: rita run --config pipeline.json [--unlimited] [--json]")
        }
        return PipelineCLIOptions(
            configPath: configPath,
            unlimited: unlimited,
            json: json,
            validateOnly: validateOnly,
            websiteOverride: websiteOverride
        )
    }
}
