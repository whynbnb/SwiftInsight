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

        var name: String { groupName ?? L("map.other") }
    }

    let metric: ResourceMapMetric
    let entries: [Entry]
    let total: Double
    let processCount: Int
    let sampledProcessCount: Int
    let entryCount: Int

    init(metric: ResourceMapMetric, processes: [MonitoredProcess]) {
        self.metric = metric
        processCount = processes.count

        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        let groups = Dictionary(grouping: processes) {
            ProcessAggregator.groupKey(for: $0, all: byPID, outermostApp: true)
        }

        var measured = 0
        var ranked: [Entry] = []
        for (key, members) in groups {
            var value = 0.0
            var sampledCount = 0
            for process in members {
                guard let reading = metric.value(in: process) else { continue }
                value += reading
                sampledCount += 1
            }
            measured += sampledCount
            guard value > 0 else { continue }

            let primary = ProcessAggregator.pickPrimary(members)
            let name = key.hasPrefix("app:")
                ? URL(fileURLWithPath: String(key.dropFirst(4))).deletingPathExtension().lastPathComponent
                : primary.name
            ranked.append(Entry(id: key, groupName: name, process: primary, value: value,
                                sampledCount: sampledCount, count: members.count))
        }
        ranked.sort { $0.value == $1.value ? $0.id < $1.id : $0.value > $1.value }
        sampledProcessCount = measured
        entryCount = ranked.count
        total = ranked.reduce(0) { $0 + $1.value }

        // Bound the number of interactive tiles while keeping the tail's share of the map.
        let tileLimit = 80
        if ranked.count > tileLimit {
            let tail = ranked.dropFirst(tileLimit - 1)
            let remainder = Entry(id: "remainder", groupName: nil, process: nil,
                                  value: tail.reduce(0) { $0 + $1.value },
                                  sampledCount: tail.reduce(0) { $0 + $1.sampledCount },
                                  count: tail.reduce(0) { $0 + $1.count })
            entries = Array(ranked.prefix(tileLimit - 1)) + [remainder]
        } else {
            entries = ranked
        }
    }

    func rectangles(in size: CGSize) -> [CGRect] {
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
