import Foundation
import Combine
import UserNotifications

struct AnomalyCapture: Codable, Identifiable, Sendable {
    enum Trigger: String, Codable, Hashable, Sendable {
        case cpu, memory

        var label: String { L("anomaly.trigger.\(rawValue)") }
    }

    struct Frame: Codable, Identifiable, Sendable {
        let id: UUID
        let timestamp: Date
        let cpu: Double
        let pressure: Int
        let appsByCPU: [ResourceEntry]
        let appsByMemory: [ResourceEntry]
        let groups: [ResourceEntry]

        init(timestamp: Date, metrics: SystemMetrics, apps: [ResourceEntry], groups: [ResourceEntry]) {
            id = UUID()
            self.timestamp = timestamp
            cpu = metrics.cpuUsed
            pressure = metrics.memoryPressureLevel
            appsByCPU = Array(apps.filter { ($0.usage.cpu ?? 0) > 0 }.sorted {
                ($0.usage.cpu ?? 0) > ($1.usage.cpu ?? 0)
            }.prefix(8))
            appsByMemory = Array(apps.filter { $0.usage.memory != nil }.sorted {
                ($0.usage.memory ?? 0) > ($1.usage.memory ?? 0)
            }.prefix(8))
            self.groups = groups.filter { $0.usage.processCount > 0 }
        }
    }

    struct SystemSample: Codable, Sendable {
        let timestamp: Date
        let cpu: Double
        let memoryPressure: Double
    }

    var id = UUID()
    let startedAt: Date
    let triggers: [Trigger]
    var frames: [Frame] = []
    var leadUp: [SystemSample]?

    struct Summary {
        let peak: Frame
        let maximumCPU: Double
        let maximumPressure: Int
        let topCPU: (name: String, average: Double)?
        let topGrowth: (name: String, bytes: UInt64)?
    }

    var summary: Summary? {
        guard let cpuPeak = frames.max(by: { $0.cpu < $1.cpu }),
              let pressurePeak = frames.max(by: {
                  ($0.pressure, $0.cpu) < ($1.pressure, $1.cpu)
              }) else { return nil }
        var cpu: [String: (name: String, total: Double, count: Int)] = [:]
        var memory: [String: (name: String, first: UInt64, last: UInt64, count: Int)] = [:]
        for frame in frames {
            for app in frame.appsByCPU {
                guard let value = app.usage.cpu else { continue }
                var stats = cpu[app.id] ?? (app.name, 0, 0)
                stats.total += value
                stats.count += 1
                cpu[app.id] = stats
            }
            for app in frame.appsByMemory {
                guard let value = app.usage.memory,
                      app.usage.memorySampleCount == app.usage.processCount else { continue }
                var stats = memory[app.id] ?? (app.name, value, value, 0)
                stats.last = value
                stats.count += 1
                memory[app.id] = stats
            }
        }
        let topCPU = cpu.values.map { (name: $0.name, average: $0.total / Double($0.count)) }
            .max { ($0.average, $0.name) < ($1.average, $1.name) }
        let topGrowth = memory.values.filter { $0.count > 1 && $0.last > $0.first }
            .map { (name: $0.name, bytes: $0.last - $0.first) }
            .max { ($0.bytes, $0.name) < ($1.bytes, $1.name) }
        return Summary(peak: triggers.contains(.cpu) ? cpuPeak : pressurePeak,
                       maximumCPU: cpuPeak.cpu, maximumPressure: pressurePeak.pressure,
                       topCPU: topCPU, topGrowth: topGrowth)
    }
}

struct AnomalyLeadUp {
    private var samples: [AnomalyCapture.SystemSample] = []
    private var lastUptime: TimeInterval?

    mutating func record(timestamp: Date, uptime: TimeInterval, metrics: SystemMetrics) {
        if let lastUptime {
            let elapsed = uptime - lastUptime
            let wallElapsed = samples.last.map { timestamp.timeIntervalSince($0.timestamp) } ?? elapsed
            if elapsed > 15 || elapsed < 0 || abs(wallElapsed - elapsed) > 15 {
                samples.removeAll(keepingCapacity: true)
            } else if elapsed < 0.95 {
                return
            }
        }
        lastUptime = uptime
        samples.removeAll { timestamp.timeIntervalSince($0.timestamp) > 120 }
        samples.append(.init(timestamp: timestamp, cpu: metrics.cpuUsed, memoryPressure: metrics.memoryPressure))
    }

    func samples(before trigger: Date) -> [AnomalyCapture.SystemSample] {
        samples.filter { $0.timestamp < trigger && trigger.timeIntervalSince($0.timestamp) <= 120 }
    }
}

struct AnomalyDetector {
    static let duration: TimeInterval = 30
    static let sampleInterval: TimeInterval = 2
    private var since: [AnomalyCapture.Trigger: TimeInterval] = [:]
    private var lastSample: TimeInterval?
    private var recoveredAt: TimeInterval?
    private(set) var captureUntil: TimeInterval?
    private var latched = false

    mutating func observe(_ metrics: SystemMetrics, at uptime: TimeInterval) -> [AnomalyCapture.Trigger] {
        if let lastSample, uptime - lastSample > 15 {
            since.removeAll()
            recoveredAt = nil
        }
        lastSample = uptime
        if latched {
            if metrics.cpuUsed < 80, metrics.memoryPressureLevel < 2 {
                let recovery = recoveredAt ?? uptime
                recoveredAt = recovery
                if uptime - recovery >= 10, uptime >= (captureUntil ?? 0) {
                    latched = false
                    captureUntil = nil
                    recoveredAt = nil
                }
            } else {
                recoveredAt = nil
            }
            return []
        }

        let conditions: [(AnomalyCapture.Trigger, Bool)] = [
            (.cpu, metrics.cpuUsed >= 90), (.memory, metrics.memoryPressureLevel >= 2),
        ]
        var triggered: [AnomalyCapture.Trigger] = []
        for (trigger, isHigh) in conditions {
            if isHigh {
                let start = since[trigger] ?? uptime
                since[trigger] = start
                if uptime - start >= 10 { triggered.append(trigger) }
            } else {
                since[trigger] = nil
            }
        }
        if !triggered.isEmpty {
            latched = true
            captureUntil = uptime + Self.duration
            since.removeAll()
        }
        return triggered
    }
}

@MainActor
final class AnomalyCaptureStore: ObservableObject {
    @Published private(set) var captures: [AnomalyCapture] = []
    @Published private(set) var storageFailed = false
    private var loaded = false
    private let file: URL
    private let diskQueue = DispatchQueue(label: "com.swiftinsight.anomaly-storage", qos: .utility)

    init(file: URL = URL.applicationSupportDirectory.appending(path: "SwiftInsight/Anomalies.json")) {
        self.file = file
    }

    func load() {
        guard !loaded else { return }
        do {
            let saved = try JSONDecoder().decode([AnomalyCapture].self, from: Data(contentsOf: file))
            let currentIDs = Set(captures.map(\.id))
            captures = Array((captures + saved.filter { !currentIDs.contains($0.id) })
                .sorted { $0.startedAt > $1.startedAt }.prefix(30))
        } catch CocoaError.fileReadNoSuchFile {
            // 尚未创建历史文件，可以正常开始保存。
        } catch {
            storageFailed = true
            return
        }
        loaded = true
        storageFailed = false
    }

    func publish(_ capture: AnomalyCapture) {
        if let index = captures.firstIndex(where: { $0.id == capture.id }) {
            captures[index] = capture
        } else {
            captures.insert(capture, at: 0)
            if captures.count > 30 { captures.removeLast(captures.count - 30) }
        }
    }

    func save(_ capture: AnomalyCapture) {
        load()
        publish(capture)
        // 保留会话内的新记录，但不要用它覆盖无法读取的旧历史。
        guard loaded else { return }
        let entries = captures
        let file = file
        diskQueue.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(entries).write(to: file, options: .atomic)
                DispatchQueue.main.async { self?.storageFailed = false }
            } catch {
                DispatchQueue.main.async { self?.storageFailed = true }
            }
        }
    }

    func flush() {
        diskQueue.sync {}
    }

    static func requestNotifications() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        }
    }

    static func notify(_ capture: AnomalyCapture) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = L("anomaly.title")
        content.body = String(format: L("anomaly.notification"), capture.triggers.map(\.label).joined(separator: " · "))
        let request = UNNotificationRequest(identifier: capture.id.uuidString, content: content, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(request) }
    }
}
