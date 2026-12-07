import SwiftUI

struct ResourceComparisonView: View {
    @ObservedObject var store: ResourceSnapshotStore
    let capture: (ResourceSnapshotStore.Slot) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showGroups = false
    @State private var status: ResourceSnapshotDifference.Status?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("compare.title")).font(.headline)
                Spacer()
                Button(L("diagnostics.done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 14) {
                ForEach(ResourceSnapshotStore.Slot.allCases, id: \.self) { slot in
                    snapshotCard(slot)
                }
            }
            if store.failed {
                Text(L("compare.failed")).foregroundStyle(.orange)
            }
            Divider()
            if let before = store.snapshots[.a], let after = store.snapshots[.b] {
                comparison(before: before, after: after)
            } else {
                ContentUnavailableView(L("compare.need_both"), systemImage: "rectangle.split.2x1")
            }
        }
        .padding()
        .frame(width: 820, height: 540)
        .onAppear { store.load() }
    }

    private func snapshotCard(_ slot: ResourceSnapshotStore.Slot) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if let snapshot = store.snapshots[slot] {
                    Text(snapshot.timestamp, format: .dateTime.year().month().day().hour().minute().second())
                } else {
                    Text(L("compare.empty_slot")).foregroundStyle(.secondary)
                }
                HStack {
                    Button(String(format: L("compare.capture"), slot.rawValue)) { capture(slot) }
                        .disabled(store.pending != nil)
                    if store.pending == slot { ProgressView().controlSize(.small) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(String(format: L("compare.slot"), slot.rawValue))
        }
    }

    private func comparison(before: ResourceSnapshot, after: ResourceSnapshot) -> some View {
        let rows = ResourceSnapshotDifference.compare(
            showGroups ? before.groups : before.applications,
            showGroups ? after.groups : after.applications
        )
        return VStack {
            HStack {
                Picker(L("compare.scope"), selection: $showGroups) {
                    Text(L("compare.apps")).tag(false)
                    Text(L("anomaly.groups")).tag(true)
                }
                .pickerStyle(.segmented)
                Spacer()
                Picker(L("compare.status"), selection: $status) {
                    Text(L("compare.all")).tag(nil as ResourceSnapshotDifference.Status?)
                    ForEach(ResourceSnapshotDifference.Status.allCases, id: \.self) { value in
                        Text(value.title).tag(Optional(value))
                    }
                }
            }
            let visibleRows = rows.filter { status == nil || $0.status == status }
            Text(L("compare.coverage")).font(.caption).foregroundStyle(.secondary)
            if visibleRows.isEmpty {
                ContentUnavailableView(L("compare.no_changes"), systemImage: "equal.circle")
            } else {
                Table(visibleRows) {
                    TableColumn(L("compare.name"), value: \.name)
                    TableColumn(L("compare.status")) { row in Text(row.status.title) }.width(75)
                    TableColumn("A") { row in memoryCell(row.before) }.width(100)
                    TableColumn("B") { row in memoryCell(row.after) }.width(100)
                    TableColumn(L("compare.memory_delta")) { row in
                        Text(delta(row.memoryDelta)).monospacedDigit()
                            .foregroundStyle((row.memoryDelta ?? 0) > 0 ? Color.orange : Color.primary)
                            .help(row.memoryDelta == nil ? L("compare.incomplete") : "")
                    }
                    .width(110)
                }
            }
        }
    }

    private func memory(_ value: UInt64?) -> String {
        guard let value else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory)
    }

    private func memoryCell(_ entry: ResourceEntry?) -> some View {
        let value = entry.map { "\(memory($0.usage.memory)) \($0.usage.coverage($0.usage.memorySampleCount))" } ?? "—"
        return Text(value).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
    }

    private func delta(_ value: Int64?) -> String {
        guard let value else { return "—" }
        let prefix = value > 0 ? "+" : value < 0 ? "−" : ""
        return prefix + memory(value.magnitude)
    }
}
