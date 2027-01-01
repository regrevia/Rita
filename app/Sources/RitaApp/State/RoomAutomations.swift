import Foundation
import Observation
import RitaProtocol

struct RoomAutomation: Codable, Identifiable, Equatable {
    enum Frequency: String, Codable, CaseIterable {
        case once, hourly, daily, weekdays, weekly
        var title: String {
            switch self {
            case .once: L10n.pick("仅一次", "Once")
            case .hourly: L10n.pick("每小时", "Hourly")
            case .daily: L10n.pick("每天", "Daily")
            case .weekdays: L10n.pick("周一至周五", "Weekdays")
            case .weekly: L10n.pick("每周", "Weekly")
            }
        }
    }
    enum Result: String, Codable {
        case sent, busy, offline, missing, unavailable, interrupted
        var title: String {
            switch self {
            case .sent: L10n.pick("已发送", "Sent")
            case .busy: L10n.pick("群聊忙，本次未发送", "Room busy, not sent")
            case .offline: L10n.pick("执行成员离线", "Member offline")
            case .missing: L10n.pick("群聊不可用", "Room unavailable")
            case .unavailable: L10n.pick("发送失败", "Send failed")
            case .interrupted: L10n.pick("发送中断，请检查群聊", "Interrupted, check chat")
            }
        }
    }
    var id = UUID()
    var name = ""
    var prompt = ""
    var project = ""
    var thread = ""
    var engine: EngineID?
    var frequency = Frequency.daily
    var start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(9 * 3600)
    var enabled = true
    var last: Date?
    var result: Result?

    func next(after now: Date, calendar: Calendar = .current) -> Date? {
        if frequency == .once { return start > now ? start : nil }
        var components = calendar.dateComponents([.hour, .minute], from: start)
        if frequency == .hourly { components.hour = nil }
        if frequency == .weekly { components.weekday = calendar.component(.weekday, from: start) }
        var next = calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTime)
        if frequency == .weekdays {
            while let day = next, [1, 7].contains(calendar.component(.weekday, from: day)) {
                next = calendar.nextDate(after: day, matching: components, matchingPolicy: .nextTime)
            }
        }
        return next
    }
    var due: Date?
}

@MainActor @Observable
final class RoomAutomations {
    private(set) var jobs: [RoomAutomation] = []
    private(set) var sending: Set<UUID> = []
    private(set) var error: String?
    private var file: URL?
    private var dispatch: ((RoomAutomation) async -> RoomAutomation.Result)?
    private var timer: Task<Void, Never>?

    func start(file: URL, dispatch: @escaping (RoomAutomation) async -> RoomAutomation.Result) {
        self.dispatch = dispatch
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                jobs = try JSONDecoder().decode([RoomAutomation].self, from: Data(contentsOf: file))
            }
            self.file = file
            arm()
        } catch {
            self.error = L10n.pick("无法读取自动化任务", "Could not load automations")
        }
    }

    private func arm() {
        timer?.cancel()
        guard let first = jobs.filter({ $0.enabled && !sending.contains($0.id) }).compactMap(\.due).min() else { return }
        timer = Task { [weak self] in
            // Recheck wall time after sleep or clock changes.
            while first > Date() {
                do { try await Task.sleep(for: .seconds(min(60, max(0, first.timeIntervalSinceNow)))) }
                catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            let due = self.jobs.filter { $0.enabled && ($0.due ?? .distantFuture) <= Date() }
            for item in due { Task { await self.run(item, scheduled: true) } }
        }
    }

    @discardableResult
    private func commit(_ values: [RoomAutomation]) -> Bool {
        guard let file else { return false }
        do {
            try JSONEncoder().encode(values).write(to: file, options: .atomic)
            jobs = values
            error = nil
            arm()
            return true
        } catch {
            self.error = L10n.pick("无法保存自动化任务", "Could not save automations")
            return false
        }
    }

    func save(_ item: RoomAutomation, now: Date = Date()) -> Bool {
        guard !sending.contains(item.id) else { return false }
        var value = item
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.prompt = value.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.name.isEmpty, !value.prompt.isEmpty, !value.thread.isEmpty, !value.project.isEmpty else { return false }
        value.due = value.enabled ? value.next(after: now) : nil
        guard !value.enabled || value.due != nil else { return false }
        return commit(jobs.filter { $0.id != value.id } + [value])
    }

    func remove(_ item: RoomAutomation) {
        guard !sending.contains(item.id) else { return }
        commit(jobs.filter { $0.id != item.id })
    }

    func run(_ item: RoomAutomation, scheduled: Bool = false, now: Date = Date()) async {
        guard let dispatch, jobs.contains(item), !sending.contains(item.id) else { return }
        let due = item.enabled && (item.due ?? .distantFuture) <= now
        guard !scheduled || due else { return }
        sending.insert(item.id)
        defer { sending.remove(item.id); arm() }
        var value = item
        if due {
            value.due = item.next(after: now)
            value.enabled = value.due != nil
        }
        // Persist the claim before sending so a restart cannot replay it.
        value.last = now
        value.result = .interrupted
        guard commit(jobs.map { $0.id == item.id ? value : $0 }) else {
            jobs = jobs.map { job in
                var copy = job
                if job.id == item.id { copy.enabled = false }
                return copy
            }
            return
        }
        value.result = await dispatch(item)
        commit(jobs.map { $0.id == item.id ? value : $0 })
    }
}
