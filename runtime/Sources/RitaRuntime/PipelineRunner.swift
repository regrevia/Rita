import Foundation
import RitaProtocol

public struct PipelineStepResult: Sendable, Equatable {
    public let output: String
    public let sessionID: String?

    public init(output: String, sessionID: String?) {
        self.output = output
        self.sessionID = sessionID
    }
}

public enum PipelineRunner {
    public static let defaultOutputCapBytes = 1_048_576
    public static let maxSteps = 32

    private static let writeRoleHints = [
        "implement", "build", "fix", "write", "refactor",
        "实现", "开发", "修复", "编写", "重构"
    ]

    public static func validate(_ config: PipelineConfig) throws -> PipelineValidationResult {
        guard !config.steps.isEmpty else {
            throw PipelineError.validation("steps 不能为空")
        }
        let all = config.allSteps
        guard all.count <= maxSteps else {
            throw PipelineError.validation("步骤最多 \(maxSteps) 个")
        }
        if let site = config.website {
            guard let url = URL(string: site),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme) else {
                throw PipelineError.validation("website 只支持 http 或 https")
            }
        }

        var warnings: [String] = []
        for (index, step) in all.enumerated() {
            let label = step.id ?? "step-\(index + 1)"
            guard !step.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PipelineError.validation("步骤 \(label) 的 prompt 不能为空")
            }
            if let timeout = step.timeoutSeconds, !(5...3600).contains(timeout) {
                throw PipelineError.validation("步骤 \(label) 的 timeoutSeconds 必须在 5 到 3600 之间")
            }
            if step.effectivePermission == .read,
               let role = step.role?.lowercased(),
               writeRoleHints.contains(where: { role.contains($0) }) {
                warnings.append("步骤 \(label) 的 role 为「\(step.role ?? "")」，但 permission 为 read（默认只读）；如需修改文件请显式设置 \"permission\": \"edit\"")
            }
        }
        return PipelineValidationResult(warnings: warnings)
    }

    public static func renderPrompt(_ prompt: String, website: String?, previous: String) -> String {
        var value = prompt.replacingOccurrences(of: "${previous}", with: String(previous.suffix(16_000)))
        if let website {
            value += "\n\n目标网站：\(website)"
        }
        return value
    }

    @discardableResult
    public static func execute(
        core: RitaRuntimeCore,
        config: PipelineConfig,
        unlimited: Bool = false,
        outputCapBytes: Int = defaultOutputCapBytes,
        timeoutOverrideSeconds: Double? = nil,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> String {
        _ = try validate(config)

        onEvent(PipelineEvent(
            type: "ready",
            text: config.name ?? "Rita pipeline",
            unlimited: unlimited
        ))
        if let website = config.website {
            onEvent(PipelineEvent(
                type: "context",
                text: "网站: \(website)",
                unlimited: unlimited
            ))
        }

        var previous = ""
        for (index, step) in config.allSteps.enumerated() {
            let label = step.id ?? "step-\(index + 1)"
            let prompt = renderPrompt(step.prompt, website: config.website, previous: previous)
            onEvent(PipelineEvent(
                type: "start",
                step: label,
                engine: step.engine.rawValue,
                model: step.model,
                text: step.role,
                unlimited: unlimited
            ))
            do {
                let result = try await runStep(
                    core: core,
                    step: step,
                    label: label,
                    prompt: prompt,
                    workingDirectory: config.workingDirectory,
                    unlimited: unlimited,
                    outputCapBytes: outputCapBytes,
                    timeoutOverrideSeconds: timeoutOverrideSeconds,
                    onEvent: onEvent
                )
                previous = result.output
            } catch {
                onEvent(PipelineEvent(
                    type: "error",
                    step: label,
                    engine: step.engine.rawValue,
                    model: step.model,
                    unlimited: unlimited,
                    error: error.localizedDescription
                ))
                throw error
            }
            onEvent(PipelineEvent(
                type: "complete",
                step: label,
                engine: step.engine.rawValue,
                model: step.model,
                text: previous,
                unlimited: unlimited
            ))
        }
        onEvent(PipelineEvent(type: "done", unlimited: unlimited))
        return previous
    }

    private static func runStep(
        core: RitaRuntimeCore,
        step: PipelineStep,
        label: String,
        prompt: String,
        workingDirectory: String?,
        unlimited: Bool,
        outputCapBytes: Int,
        timeoutOverrideSeconds: Double?,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> PipelineStepResult {
        let nominalTimeout = step.timeoutSeconds ?? (unlimited ? 1_800 : 180)
        let sleepSeconds = timeoutOverrideSeconds ?? Double(nominalTimeout)
        let permissionMode = step.effectivePermission.botPermissionMode

        return try await withThrowingTaskGroup(of: PipelineStepResult.self) { group in
            group.addTask {
                let stream = await core.streamEngineEvents(
                    engine: step.engine,
                    prompt: prompt,
                    workingDirectory: workingDirectory,
                    resumeSessionID: nil,
                    model: step.model,
                    permissionMode: permissionMode
                )
                var output = ""
                var sessionID: String?
                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .text(let chunk):
                        output.append(chunk)
                        if output.utf8.count > outputCapBytes {
                            throw PipelineError.outputCapExceeded(step: label, maxBytes: outputCapBytes)
                        }
                        onEvent(PipelineEvent(
                            type: "delta",
                            step: label,
                            engine: step.engine.rawValue,
                            model: step.model,
                            text: chunk
                        ))
                    case .error(let message):
                        throw PipelineError.stepFailed(step: label, message: message)
                    case .sessionID(let sid):
                        sessionID = sid
                    }
                }
                return PipelineStepResult(output: output, sessionID: sessionID)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(sleepSeconds))
                throw PipelineError.stepTimedOut(step: label, timeoutSeconds: nominalTimeout)
            }
            guard let result = try await group.next() else {
                throw PipelineError.stepNoResult(step: label)
            }
            group.cancelAll()
            return result
        }
    }
}
