import Combine
import Foundation
import UserNotifications

struct ResourceWatchAlert: Codable, Equatable {
    var cpuPercent: Double?
    var memoryGiB: Double?
    var seconds = 15

    var isEnabled: Bool { cpuPercent != nil || memoryGiB != nil }
}

struct ResourceWatchTarget: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case group, application }

    let kind: Kind
    let key: String
    let name: String

    var id: String { "\(kind.rawValue):\(key)" }

    static func application(for process: MonitoredProcess) -> ResourceWatchTarget? {
        let path = ProcessAggregator.appBundlePath(from: process.path, outermost: true)
        guard let bundleID = path.flatMap(ProcessClassifier.bundleIdentifier(forPath:)) ?? process.bundleIdentifier,
              !bundleID.isEmpty else { return nil }
        let name = path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? process.name
        return ResourceWatchTarget(kind: .application, key: bundleID.lowercased(), name: name)
    }

    static func values(
        for targets: [ResourceWatchTarget],
        processes: [MonitoredProcess],
        memberships: [UUID: Set<Int32>]
    ) -> [String: ResourceUsage] {
        let groupTargets = targets.filter { $0.kind == .group }
        let appTargets = Set(targets.filter { $0.kind == .application }.map(\.key))
        var apps: [String: ResourceUsage] = [:]
        if !appTargets.isEmpty {
            var bundleIDsByPath: [String: String?] = [:]
            for process in processes {
                var bundleID = process.bundleIdentifier
                if let appPath = ProcessAggregator.appBundlePath(from: process.path, outermost: true) {
                    if bundleIDsByPath.index(forKey: appPath) == nil {
                        bundleIDsByPath[appPath] = .some(ProcessClassifier.bundleIdentifier(forPath: appPath))
                    }
                    bundleID = bundleIDsByPath[appPath].flatMap { $0 } ?? bundleID
                }
                if let key = bundleID?.lowercased(), appTargets.contains(key) {
                    apps[key, default: ResourceUsage()].add(process)
                }
            }
        }
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        let absent = ResourceUsage(cpu: 0, memory: 0, cpuSampleCount: 0, memorySampleCount: 0)
        var result: [String: ResourceUsage] = [:]
        for target in groupTargets {
            guard let id = UUID(uuidString: target.key) else { continue }
            var usage = ResourceUsage()
            for pid in memberships[id, default: []] {
                if let process = byPID[pid] { usage.add(process) }
            }
            result[target.id] = usage.processCount == 0 ? absent : usage
        }
        for target in targets where target.kind == .application {
            result[target.id] = apps[target.key] ?? absent
        }
        return result
    }
}

@MainActor
final class ResourceWatchStore: ObservableObject {
    struct Sample {
        let date: Date
        let usage: ResourceUsage
    }

    static let interval: TimeInterval = 5
    static let historyLength: TimeInterval = 300
    private static let defaultsKey = "resourceWatchTargets"
    private static let alertsKey = "resourceWatchAlerts"
    nonisolated static let notificationTargetKey = "watchTarget"
    private let defaults: UserDefaults
    @Published private(set) var targets: [ResourceWatchTarget]
    @Published private(set) var history: [String: [Sample]] = [:]
    @Published private(set) var alerts: [String: ResourceWatchAlert]
    @Published private(set) var lastAlerts: [String: Date] = [:]
    private var alertStates: [String: AlertState] = [:]

    private struct AlertState {
        var cpu = ThresholdState()
        var memory = ThresholdState()

        mutating func evaluate(_ rule: ResourceWatchAlert, usage: ResourceUsage, at uptime: TimeInterval) -> [String] {
            var reasons: [String] = []
            let cpuValue = usage.cpuSampleCount == usage.processCount ? usage.cpu : nil
            if let threshold = rule.cpuPercent, let value = cpu.crossed(by: cpuValue, threshold: threshold, duration: rule.seconds, at: uptime) {
                reasons.append(String(format: "CPU %.1f%%", value))
            }
            let memoryGiB = usage.memorySampleCount == usage.processCount ? usage.memory.map { Double($0) / 1_073_741_824 } : nil
            if let threshold = rule.memoryGiB, let value = memory.crossed(by: memoryGiB, threshold: threshold, duration: rule.seconds, at: uptime) {
                reasons.append(String(format: "%@ %.2f GiB", L("metric.memory"), value))
            }
            return reasons
        }
    }

    private struct ThresholdState {
        var exceededSince: TimeInterval?
        var recoveredSince: TimeInterval?
        var lastSample: TimeInterval?
        var notified = false

        mutating func crossed(by value: Double?, threshold: Double, duration: Int, at uptime: TimeInterval) -> Double? {
            if let lastSample, uptime - lastSample > 15 {
                exceededSince = nil
                recoveredSince = nil
            }
            lastSample = uptime
            if notified {
                if let value, value < threshold * 0.9 {
                    let start = recoveredSince ?? uptime
                    recoveredSince = start
                    if uptime - start >= 10 { notified = false }
                } else {
                    recoveredSince = nil
                }
                return nil
            }
            guard let value, value >= threshold else {
                exceededSince = nil
                return nil
            }
            let start = exceededSince ?? uptime
            exceededSince = start
            guard uptime - start >= Double(duration) else { return nil }
            notified = true
            exceededSince = nil
            recoveredSince = nil
            return value
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        targets = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([ResourceWatchTarget].self, from: $0) } ?? []
        alerts = defaults.data(forKey: Self.alertsKey)
            .flatMap { try? JSONDecoder().decode([String: ResourceWatchAlert].self, from: $0) } ?? [:]
        if alerts.values.contains(where: \.isEnabled) { AnomalyCaptureStore.requestNotifications() }
    }

    func add(_ target: ResourceWatchTarget) {
        guard !targets.contains(where: { $0.id == target.id }) else { return }
        targets.append(target)
        persist()
    }

    func remove(_ target: ResourceWatchTarget) {
        targets.removeAll { $0.id == target.id }
        history.removeValue(forKey: target.id)
        setAlert(nil, for: target)
        persist()
    }

    func setAlert(_ alert: ResourceWatchAlert?, for target: ResourceWatchTarget) {
        guard alerts[target.id] != alert else { return }
        alerts[target.id] = alert
        alertStates[target.id] = nil
        lastAlerts[target.id] = nil
        if let data = try? JSONEncoder().encode(alerts) { defaults.set(data, forKey: Self.alertsKey) }
        if alert?.isEnabled == true { AnomalyCaptureStore.requestNotifications() }
    }

    func resetAlertStates() {
        alertStates.removeAll()
    }

    func record(_ values: [String: ResourceUsage], at date: Date, uptime: TimeInterval) {
        var updated = history
        for target in targets {
            guard let usage = values[target.id] else { continue }
            var samples = updated[target.id, default: []]
            samples.removeAll { date.timeIntervalSince($0.date) > Self.historyLength }
            samples.append(Sample(date: date, usage: usage))
            if samples.count > 65 { samples.removeFirst(samples.count - 65) }
            updated[target.id] = samples
            if let alert = alerts[target.id], alert.isEnabled {
                let reasons = alertStates[target.id, default: AlertState()].evaluate(alert, usage: usage, at: uptime)
                if !reasons.isEmpty {
                    lastAlerts[target.id] = date
                    notify(target, reasons: reasons)
                }
            }
        }
        history = updated
    }

    private func notify(_ target: ResourceWatchTarget, reasons: [String]) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = String(format: L("watch.alert_notification"), target.name)
        content.body = reasons.joined(separator: " · ")
        content.userInfo[Self.notificationTargetKey] = target.id
        let request = UNNotificationRequest(identifier: "watch-alert:\(UUID())", content: content, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(request) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
