import Combine
import Foundation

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
        let absent = ResourceUsage(cpu: 0, memory: 0)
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
    private let defaults: UserDefaults
    @Published private(set) var targets: [ResourceWatchTarget]
    @Published private(set) var history: [String: [Sample]] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        targets = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([ResourceWatchTarget].self, from: $0) } ?? []
    }

    func add(_ target: ResourceWatchTarget) {
        guard !targets.contains(where: { $0.id == target.id }) else { return }
        targets.append(target)
        persist()
    }

    func remove(_ target: ResourceWatchTarget) {
        targets.removeAll { $0.id == target.id }
        history.removeValue(forKey: target.id)
        persist()
    }

    func record(_ values: [String: ResourceUsage], at date: Date) {
        var updated = history
        for target in targets {
            guard let usage = values[target.id] else { continue }
            var samples = updated[target.id, default: []]
            samples.removeAll { date.timeIntervalSince($0.date) > Self.historyLength }
            samples.append(Sample(date: date, usage: usage))
            if samples.count > 65 { samples.removeFirst(samples.count - 65) }
            updated[target.id] = samples
        }
        history = updated
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
