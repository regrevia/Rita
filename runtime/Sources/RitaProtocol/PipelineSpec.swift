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

public enum PipelineIsolation: String, Codable, Sendable, CaseIterable, Equatable {
    case worktree
    case inPlace = "in_place"
}

public enum PipelineRunStatus: String, Codable, Sendable, CaseIterable, Equatable {
    case running
    case completed
    case failed
    case cancelled
    case needsHuman = "needs_human"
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

public struct PipelineVerification: Codable, Sendable, Equatable {
    public let plugin: String
    public let tool: String
    public let artifact: String

    public init(plugin: String, tool: String, artifact: String) {
        self.plugin = plugin
        self.tool = tool
        self.artifact = artifact
    }
}

public struct PipelineConfig: Codable, Sendable, Equatable {
    public let name: String?
    public let workingDirectory: String?
    public let isolation: PipelineIsolation?
    public let website: String?
    public let threadID: String?
    public let evaluator: PipelineStep?
    public let verify: PipelineVerification?
    public let steps: [PipelineStep]

    public var effectiveIsolation: PipelineIsolation {
        isolation ?? .worktree
    }

    public var allSteps: [PipelineStep] {
        steps + (evaluator.map { [$0] } ?? [])
    }

    public init(
        name: String? = nil,
        workingDirectory: String? = nil,
        isolation: PipelineIsolation? = nil,
        website: String? = nil,
        threadID: String? = nil,
        evaluator: PipelineStep? = nil,
        verify: PipelineVerification? = nil,
        steps: [PipelineStep]
    ) {
        self.name = name
        self.workingDirectory = workingDirectory
        self.isolation = isolation
        self.website = website
        self.threadID = threadID
        self.evaluator = evaluator
        self.verify = verify
        self.steps = steps
    }

    public func overriding(website: String? = nil, isolation: PipelineIsolation? = nil) -> PipelineConfig {
        PipelineConfig(
            name: name,
            workingDirectory: workingDirectory,
            isolation: isolation ?? self.isolation,
            website: website ?? self.website,
            threadID: threadID,
            evaluator: evaluator,
            verify: verify,
            steps: steps
        )
    }

    public func overridingWebsite(_ website: String) -> PipelineConfig {
        overriding(website: website)
    }
}

public struct PipelineRunRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let threadID: String
    public let repoPath: String?
    public let name: String
    public var status: PipelineRunStatus
    public var currentStepIndex: Int
    public let totalSteps: Int
    public var currentStepID: String?
    public var worktreePath: String?
    public var branchName: String?
    public var lastOutput: String
    public let specJSON: String
    public var errorMessage: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        threadID: String,
        repoPath: String? = nil,
        name: String,
        status: PipelineRunStatus = .running,
        currentStepIndex: Int = 0,
        totalSteps: Int,
        currentStepID: String? = nil,
        worktreePath: String? = nil,
        branchName: String? = nil,
        lastOutput: String = "",
        specJSON: String,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.repoPath = repoPath
        self.name = name
        self.status = status
        self.currentStepIndex = currentStepIndex
        self.totalSteps = totalSteps
        self.currentStepID = currentStepID
        self.worktreePath = worktreePath
        self.branchName = branchName
        self.lastOutput = lastOutput
        self.specJSON = specJSON
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, status
        case threadID = "thread_id"
        case repoPath = "repo_path"
        case currentStepIndex = "current_step_index"
        case totalSteps = "total_steps"
        case currentStepID = "current_step_id"
        case worktreePath = "worktree_path"
        case branchName = "branch_name"
        case lastOutput = "last_output"
        case specJSON = "spec_json"
        case errorMessage = "error_message"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct PipelineEvent: Codable, Sendable, Equatable {
    public let type: String
    public let runID: String?
    public let threadID: String?
    public let step: String?
    public let engine: String?
    public let model: String?
    public let text: String?
    public let unlimited: Bool?
    public let error: String?

    public init(
        type: String,
        runID: String? = nil,
        threadID: String? = nil,
        step: String? = nil,
        engine: String? = nil,
        model: String? = nil,
        text: String? = nil,
        unlimited: Bool? = nil,
        error: String? = nil
    ) {
        self.type = type
        self.runID = runID
        self.threadID = threadID
        self.step = step
        self.engine = engine
        self.model = model
        self.text = text
        self.unlimited = unlimited
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case type, step, engine, model, text, unlimited, error
        case runID = "run_id"
        case threadID = "thread_id"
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
    case notFound(String)
    case stepTimedOut(step: String, timeoutSeconds: Int)
    case stepNoResult(step: String)
    case outputCapExceeded(step: String, maxBytes: Int)
    case stepFailed(step: String, message: String)
    case cancelled

    public var exitCode: Int32 {
        switch self {
        case .usage, .validation: return 64
        case .notFound: return 3
        case .stepTimedOut: return 4
        case .stepNoResult, .outputCapExceeded, .stepFailed: return 3
        case .cancelled: return 130
        }
    }

    public var errorDescription: String? {
        switch self {
        case .usage(let msg), .validation(let msg):
            return msg
        case .notFound(let id):
            return "未找到管线运行记录：\(id)"
        case .stepTimedOut(let step, let timeoutSeconds):
            return "步骤 \(step) 超时（\(timeoutSeconds)s）"
        case .stepNoResult(let step):
            return "步骤 \(step) 未产生结果"
        case .outputCapExceeded(let step, let maxBytes):
            let mib = max(1, maxBytes / 1_048_576)
            return "步骤 \(step) 输出超过 \(mib) MiB 上限"
        case .stepFailed(let step, let message):
            return "步骤 \(step) 失败：\(message)"
        case .cancelled:
            return "管线已取消"
        }
    }
}

public enum PipelineCLICommand: Sendable, Equatable {
    case run(configPath: String, unlimited: Bool, json: Bool, websiteOverride: String?, inPlaceOverride: Bool)
    case validate(configPath: String, json: Bool, websiteOverride: String?, inPlaceOverride: Bool)
    case initSample(outputPath: String)
    case status(runID: String?, json: Bool)
    case cancel(runID: String)
    case resume(runID: String, unlimited: Bool, json: Bool)
    case merge(runID: String, json: Bool)

    public static func parse(arguments args: [String]) throws -> PipelineCLICommand {
        guard let first = args.first else {
            throw PipelineError.usage("用法: rita run --config pipeline.json [--unlimited] [--json] [--in-place] | rita run init | status | resume <id> | cancel <id> | merge <id>")
        }
        switch first {
        case "init":
            var outputPath = "pipeline.json"
            let rest = Array(args.dropFirst())
            if rest.count > 1 {
                throw PipelineError.usage("未知参数: \(rest[1])")
            }
            if let path = rest.first {
                if path.hasPrefix("-") { throw PipelineError.usage("未知参数: \(path)") }
                outputPath = path
            }
            return .initSample(outputPath: outputPath)
        case "status":
            var runID: String?
            var json = false
            for arg in args.dropFirst() {
                if arg == "--json" { json = true }
                else if arg.hasPrefix("-") { throw PipelineError.usage("未知参数: \(arg)") }
                else if runID == nil { runID = arg }
                else { throw PipelineError.usage("未知参数: \(arg)") }
            }
            return .status(runID: runID, json: json)
        case "cancel":
            let rest = Array(args.dropFirst())
            guard rest.count == 1, !rest[0].hasPrefix("-") else {
                throw PipelineError.usage("用法: rita run cancel <run_id>")
            }
            return .cancel(runID: rest[0])
        case "resume":
            var runID: String?
            var unlimited = false
            var json = false
            for arg in args.dropFirst() {
                switch arg {
                case "--unlimited": unlimited = true
                case "--json": json = true
                default:
                    if arg.hasPrefix("-") { throw PipelineError.usage("未知参数: \(arg)") }
                    if runID == nil { runID = arg }
                    else { throw PipelineError.usage("未知参数: \(arg)") }
                }
            }
            guard let runID else { throw PipelineError.usage("用法: rita run resume <run_id> [--unlimited] [--json]") }
            return .resume(runID: runID, unlimited: unlimited, json: json)
        case "merge":
            var runID: String?
            var json = false
            for arg in args.dropFirst() {
                if arg == "--json" { json = true }
                else if arg.hasPrefix("-") { throw PipelineError.usage("未知参数: \(arg)") }
                else if runID == nil { runID = arg }
                else { throw PipelineError.usage("未知参数: \(arg)") }
            }
            guard let runID else { throw PipelineError.usage("用法: rita run merge <run_id> [--json]") }
            return .merge(runID: runID, json: json)
        default:
            let opts = try PipelineCLIOptions.parse(arguments: args)
            if opts.validateOnly {
                return .validate(
                    configPath: opts.configPath,
                    json: opts.json,
                    websiteOverride: opts.websiteOverride,
                    inPlaceOverride: opts.inPlaceOverride
                )
            }
            return .run(
                configPath: opts.configPath,
                unlimited: opts.unlimited,
                json: opts.json,
                websiteOverride: opts.websiteOverride,
                inPlaceOverride: opts.inPlaceOverride
            )
        }
    }
}

public struct PipelineCLIOptions: Sendable, Equatable {
    public let configPath: String
    public let unlimited: Bool
    public let json: Bool
    public let validateOnly: Bool
    public let websiteOverride: String?
    public let inPlaceOverride: Bool

    public init(
        configPath: String,
        unlimited: Bool = false,
        json: Bool = false,
        validateOnly: Bool = false,
        websiteOverride: String? = nil,
        inPlaceOverride: Bool = false
    ) {
        self.configPath = configPath
        self.unlimited = unlimited
        self.json = json
        self.validateOnly = validateOnly
        self.websiteOverride = websiteOverride
        self.inPlaceOverride = inPlaceOverride
    }

    public static func parse(arguments args: [String]) throws -> PipelineCLIOptions {
        var configPath: String?
        var unlimited = false
        var json = false
        var validateOnly = false
        var websiteOverride: String?
        var inPlaceOverride = false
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
            case "--in-place":
                inPlaceOverride = true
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
            websiteOverride: websiteOverride,
            inPlaceOverride: inPlaceOverride
        )
    }
}
