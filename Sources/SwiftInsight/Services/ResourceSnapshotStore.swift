import Combine
import Foundation

struct ResourceSnapshot: Codable, Sendable {
    let timestamp: Date
    let applications: [ResourceEntry]
    let groups: [ResourceEntry]
}

struct ResourceSnapshotDifference: Identifiable {
    enum Status: String, CaseIterable {
        case added, exited, changed

        var title: String { L("compare.\(rawValue)") }
    }

    let id: String
    let before: ResourceEntry?
    let after: ResourceEntry?

    var name: String { (after ?? before)?.name ?? "" }
    var status: Status {
        if before == nil { return .added }
        if after == nil { return .exited }
        return .changed
    }

    var memoryDelta: Int64? {
        let old = comparableMemory(before)
        let new = comparableMemory(after)
        guard let old, let new else { return nil }
        return Int64(clamping: new) - Int64(clamping: old)
    }

    private func comparableMemory(_ entry: ResourceEntry?) -> UInt64? {
        guard let entry else { return 0 }
        guard entry.usage.memorySampleCount == entry.usage.processCount else { return nil }
        return entry.usage.memory
    }

    static func compare(_ before: [ResourceEntry], _ after: [ResourceEntry]) -> [Self] {
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let new = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
        return Set(old.keys).union(new.keys).map { id in
            Self(id: id, before: old[id], after: new[id])
        }.filter { difference in
            difference.before?.usage.memory != difference.after?.usage.memory
                || difference.before?.usage.processCount != difference.after?.usage.processCount
                || difference.before?.usage.memorySampleCount != difference.after?.usage.memorySampleCount
        }.sorted { lhs, rhs in
            let left = lhs.memoryDelta ?? .min
            let right = rhs.memoryDelta ?? .min
            if left != right { return left > right }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

@MainActor
final class ResourceSnapshotStore: ObservableObject {
    enum Slot: String, CaseIterable, Codable, Sendable { case a = "A", b = "B" }

    @Published private(set) var snapshots: [Slot: ResourceSnapshot] = [:]
    @Published private(set) var pending: Slot?
    @Published private(set) var failed = false
    private let file: URL
    private var loaded = false

    init(file: URL = URL.applicationSupportDirectory.appending(path: "SwiftInsight/ComparisonSnapshots.json")) {
        self.file = file
    }

    func load() {
        guard !loaded else { return }
        do {
            snapshots = try JSONDecoder().decode([Slot: ResourceSnapshot].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            // 尚未保存过快照。
        } catch {
            failed = true
            return
        }
        loaded = true
        failed = false
    }

    func request(_ slot: Slot) {
        load()
        guard loaded else { return }
        pending = slot
        failed = false
    }

    func complete(_ snapshot: ResourceSnapshot?) {
        guard let slot = pending else { return }
        defer { pending = nil }
        guard let snapshot else {
            failed = true
            return
        }
        var updated = snapshots
        updated[slot] = snapshot
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
            snapshots = updated
            failed = false
        } catch {
            failed = true
        }
    }
}
