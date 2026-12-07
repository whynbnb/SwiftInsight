import Foundation

enum ResourceMapMetric: String, CaseIterable, Identifiable {
    case cpu, memory

    var id: Self { self }
    var title: String { self == .cpu ? "CPU" : L("metric.memory") }

    func value(in process: MonitoredProcess) -> Double? {
        switch self {
        case .cpu:
            guard process.cpuAvailable, process.hasCPUDelta, process.cpuPercent.isFinite else { return nil }
            return max(0, process.cpuPercent)
        case .memory:
            return process.memoryAvailable ? Double(process.memoryBytes) : nil
        }
    }

    func formatted(_ value: Double) -> String {
        switch self {
        case .cpu:
            if value > 0, value < 0.01 { return "<0.01%" }
            return String(format: value < 1 ? "%.2f%%" : "%.1f%%", value)
        case .memory:
            return ByteCountFormatter.string(fromByteCount: Int64(exactly: value) ?? .max, countStyle: .memory)
        }
    }
}

struct ResourceMap: Sendable {
    struct Entry: Identifiable, Sendable {
        let id: String
        let groupName: String?
        let process: MonitoredProcess?
        let value: Double
        let sampledCount: Int
        let count: Int
        var children: [Entry] = []

        var name: String { groupName ?? process?.name ?? L("map.other") }
    }

    let metric: ResourceMapMetric
    let entries: [Entry]
    let total: Double
    let processCount: Int
    let sampledProcessCount: Int
    let entryCount: Int

    static func groupKeys(for processes: [MonitoredProcess]) -> [Int32: String] {
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        var appKeys: [Int32: String] = [:]
        for process in processes {
            if let path = ProcessAggregator.appBundlePath(from: process.path, outermost: true) {
                appKeys[process.pid] = "app:" + path
            } else if process.kind == .app, let bundleID = process.bundleIdentifier, !bundleID.isEmpty {
                appKeys[process.pid] = "bid:" + ProcessAggregator.familyBundleID(bundleID)
            }
        }

        // Resolve ownership before filtering, so a hidden parent still identifies its helpers.
        var resolved = appKeys
        var withoutApp = Set<Int32>()
        for process in processes where resolved[process.pid] == nil && !withoutApp.contains(process.pid) {
            var chain = Set<Int32>()
            var current = process
            while resolved[current.pid] == nil, !withoutApp.contains(current.pid), chain.insert(current.pid).inserted,
                  let parent = parent(of: current, in: byPID) {
                current = parent
            }
            if let key = resolved[current.pid] {
                for pid in chain { resolved[pid] = key }
            } else {
                withoutApp.formUnion(chain)
            }
        }
        for process in processes where resolved[process.pid] == nil {
            resolved[process.pid] = ProcessAggregator.groupKey(for: process, all: byPID, outermostApp: true)
        }
        return resolved
    }

    private static func parent(of process: MonitoredProcess, in byPID: [Int32: MonitoredProcess]) -> MonitoredProcess? {
        guard process.ppid > 1, process.ppid != process.pid, let parent = byPID[process.ppid] else { return nil }
        if let childStart = process.startTime, let parentStart = parent.startTime, parentStart > childStart { return nil }
        return parent
    }

    init(metric: ResourceMapMetric, processes: [MonitoredProcess], groupKeys: [Int32: String],
         includesHierarchy: Bool = true) {
        self.metric = metric
        processCount = processes.count

        let groups = Dictionary(grouping: processes) { groupKeys[$0.pid] ?? "pid:\($0.pid)" }

        var measured = 0
        var ranked: [Entry] = []
        for (key, members) in groups {
            let forest = includesHierarchy ? Self.processEntries(in: members, metric: metric) : []
            var value = forest.reduce(0) { $0 + $1.value }
            var sampledCount = forest.reduce(0) { $0 + $1.sampledCount }
            if !includesHierarchy {
                for process in members {
                    guard let reading = metric.value(in: process) else { continue }
                    value += reading
                    sampledCount += 1
                }
            }
            measured += sampledCount
            guard value > 0 else { continue }
            let primary = ProcessAggregator.pickPrimary(members)
            let name = key.hasPrefix("app:")
                ? URL(fileURLWithPath: String(key.dropFirst(4))).deletingPathExtension().lastPathComponent
                : primary.name
            var children: [Entry] = []
            if includesHierarchy, members.count > 1 {
                // The app header already represents the primary process's subtree.
                let pieces = forest.flatMap { node -> [Entry] in
                    guard node.value > 0 else { return [] }
                    if node.process?.pid == primary.pid, !node.children.isEmpty { return node.children }
                    return [node]
                }
                children = Self.rankedTiles(pieces, in: key)
            }
            ranked.append(Entry(id: key, groupName: name, process: primary, value: value,
                                sampledCount: sampledCount, count: members.count, children: children))
        }
        sampledProcessCount = measured
        entryCount = ranked.count
        total = ranked.reduce(0) { $0 + $1.value }
        entries = Self.rankedTiles(ranked, in: "map", limit: includesHierarchy ? 80 : 18,
                                   keepsRemainderChildren: includesHierarchy)
    }

    private static func processEntries(in members: [MonitoredProcess], metric: ResourceMapMetric) -> [Entry] {
        let byPID = Dictionary(uniqueKeysWithValues: members.map { ($0.pid, $0) })
        var roots: [MonitoredProcess] = []
        var childrenByPID: [Int32: [MonitoredProcess]] = [:]
        for process in members {
            if let parent = parent(of: process, in: byPID) {
                childrenByPID[parent.pid, default: []].append(process)
            } else {
                roots.append(process)
            }
        }

        var visited = Set<Int32>()
        func build(_ process: MonitoredProcess) -> Entry? {
            guard visited.insert(process.pid).inserted else { return nil }
            let reading = metric.value(in: process)
            let own = Entry(id: "process:\(process.pid)", groupName: nil, process: process,
                            value: reading ?? 0, sampledCount: reading == nil ? 0 : 1, count: 1)
            let children = (childrenByPID[process.pid] ?? []).compactMap(build)
            guard !children.isEmpty else { return own }

            // A parent tile represents its entire subtree; inside it, the parent's own reading
            // is a separate leaf so siblings are always sized by disjoint usage.
            let pieces = ([own] + children).filter { $0.value > 0 }
            let branchID = "branch:\(process.pid)"
            return Entry(id: branchID, groupName: nil, process: process,
                         value: own.value + children.reduce(0) { $0 + $1.value },
                         sampledCount: own.sampledCount + children.reduce(0) { $0 + $1.sampledCount },
                         count: 1 + children.reduce(0) { $0 + $1.count },
                         children: rankedTiles(pieces, in: branchID))
        }

        let forest = roots.compactMap(build)
        // A parent can exit or be re-used during enumeration. Keep even cyclic entries exactly once.
        return forest + members.compactMap(build)
    }

    private static func rankedTiles(_ entries: [Entry], in parentID: String, limit: Int = 80,
                                    keepsRemainderChildren: Bool = true) -> [Entry] {
        let ranked = entries.sorted { $0.value == $1.value ? $0.id < $1.id : $0.value > $1.value }

        // Bound the number of interactive tiles while keeping the tail's share of the map.
        guard ranked.count > limit else { return ranked }
        let tail = ranked.dropFirst(limit - 1)
        let remainderID = "remainder:" + parentID
        let remainder = Entry(id: remainderID, groupName: nil, process: nil,
                              value: tail.reduce(0) { $0 + $1.value },
                              sampledCount: tail.reduce(0) { $0 + $1.sampledCount },
                              count: tail.reduce(0) { $0 + $1.count },
                              children: keepsRemainderChildren ? rankedTiles(Array(tail), in: remainderID) : [])
        return Array(ranked.prefix(limit - 1)) + [remainder]
    }

    static func rectangles(for entries: [Entry], in size: CGSize) -> [CGRect] {
        let total = entries.reduce(0) { $0 + $1.value }
        guard total > 0, size.width > 0, size.height > 0 else { return [] }
        let scale = size.width * size.height / total
        let areas = entries.map { $0.value * scale }
        var remaining = CGRect(origin: .zero, size: size)
        var rectangles: [CGRect] = []
        rectangles.reserveCapacity(areas.count)

        // Greedily add to each strip while the worst tile aspect ratio improves.
        var start = 0
        while start < areas.count {
            let isColumn = remaining.width >= remaining.height
            let side = isColumn ? remaining.height : remaining.width
            guard side > 0 else { break }
            var end = start + 1
            var sum = areas[start]
            var largest = sum
            var smallest = sum
            func worstRatio(sum: CGFloat, largest: CGFloat, smallest: CGFloat) -> CGFloat {
                let thickness = sum / side
                let ratio = thickness * thickness
                return max(largest / ratio, ratio / smallest)
            }
            while end < areas.count {
                let area = areas[end]
                let nextLargest = max(largest, area)
                let nextSmallest = min(smallest, area)
                guard worstRatio(sum: sum + area, largest: nextLargest, smallest: nextSmallest)
                        <= worstRatio(sum: sum, largest: largest, smallest: smallest) else { break }
                sum += area
                largest = nextLargest
                smallest = nextSmallest
                end += 1
            }

            let depth = isColumn ? remaining.width : remaining.height
            let thickness = end == areas.count ? depth : min(depth, sum / side)
            var offset: CGFloat = 0
            for index in start..<end {
                let length = index == end - 1 ? side - offset : min(side - offset, side * areas[index] / sum)
                let rect = isColumn
                    ? CGRect(x: remaining.minX, y: remaining.minY + offset, width: thickness, height: length)
                    : CGRect(x: remaining.minX + offset, y: remaining.minY, width: length, height: thickness)
                rectangles.append(rect)
                offset += length
            }
            if isColumn {
                remaining.origin.x += thickness
                remaining.size.width -= thickness
            } else {
                remaining.origin.y += thickness
                remaining.size.height -= thickness
            }
            start = end
        }
        return rectangles
    }
}
