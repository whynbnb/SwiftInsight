import Foundation

struct ResourceUsage: Codable, Equatable, Sendable {
    var cpu: Double?
    var memory: UInt64?
    var processCount = 0
    // Optional so old captures and snapshots retain their saved totals with unknown coverage.
    var cpuSampleCount: Int?
    var memorySampleCount: Int?

    mutating func add(_ process: MonitoredProcess) {
        let hasCPU = process.cpuAvailable && process.hasCPUDelta
        cpuSampleCount = (cpuSampleCount ?? 0) + (hasCPU ? 1 : 0)
        memorySampleCount = (memorySampleCount ?? 0) + (process.memoryAvailable ? 1 : 0)
        if hasCPU { cpu = (cpu ?? 0) + process.cpuPercent }
        if process.memoryAvailable { memory = (memory ?? 0) + process.memoryBytes }
        processCount += 1
    }

    var summary: String {
        let cpuText = cpu.map { String(format: "%.1f%%", $0) } ?? "—"
        let memoryText = memory.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .memory) } ?? "—"
        return "CPU \(cpuText) \(coverage(cpuSampleCount)) · \(L("metric.memory")) \(memoryText) \(coverage(memorySampleCount))"
    }

    func coverage(_ measured: Int?) -> String {
        "(\(measured.map(String.init) ?? "?")/\(processCount))"
    }
}

struct ResourceEntry: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    var usage: ResourceUsage
}

enum ResourceBreakdown {
    static func applications(in processes: [MonitoredProcess]) -> [ResourceEntry] {
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        var entries: [String: ResourceEntry] = [:]
        var appIDs: [String: String] = [:]
        for process in processes {
            var key = ProcessAggregator.groupKey(for: process, all: byPID, outermostApp: true)
            let name: String
            if key.hasPrefix("app:") {
                let path = String(key.dropFirst(4))
                name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                if let cached = appIDs[path] {
                    key = cached
                } else {
                    key = ProcessClassifier.bundleIdentifier(forPath: path).map { "bid:" + $0.lowercased() } ?? key
                    appIDs[path] = key
                }
            } else {
                name = process.name
            }
            entries[key, default: ResourceEntry(id: key, name: name, usage: ResourceUsage())].usage.add(process)
        }
        return Array(entries.values)
    }

    static func groups(
        in processes: [MonitoredProcess],
        definitions: [ProcessFilterGroup],
        memberships: [UUID: Set<Int32>]
    ) -> [ResourceEntry] {
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        return definitions.map { group in
            var usage = ResourceUsage()
            for pid in memberships[group.id, default: []] {
                if let process = byPID[pid] { usage.add(process) }
            }
            if usage.processCount == 0 { usage = ResourceUsage(cpu: 0, memory: 0) }
            return ResourceEntry(id: group.id.uuidString, name: group.name, usage: usage)
        }
    }
}
