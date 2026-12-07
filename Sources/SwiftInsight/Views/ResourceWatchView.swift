import SwiftUI

struct ResourceWatchView: View {
    @ObservedObject var store: ResourceWatchStore
    @ObservedObject var groups: ProcessGroupStore
    let selectedApp: ResourceWatchTarget?

    @Environment(\.dismiss) private var dismiss
    @State private var bundleID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("watch.title")).font(.headline)
                Spacer()
                Button(L("diagnostics.done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(L("watch.caption")).font(.callout).foregroundStyle(.secondary)
            HStack {
                Menu(L("watch.add_group")) {
                    if groups.groups.isEmpty { Text(L("watch.no_groups")) }
                    ForEach(groups.groups) { group in
                        let target = ResourceWatchTarget(kind: .group, key: group.id.uuidString, name: group.name)
                        Button(group.name) { store.add(target) }
                            .disabled(store.targets.contains { $0.id == target.id })
                    }
                }
                if let selectedApp {
                    Button(String(format: L("watch.add_selected"), selectedApp.name)) { store.add(selectedApp) }
                        .disabled(store.targets.contains { $0.id == selectedApp.id })
                }
            }
            HStack {
                TextField(L("watch.bundle_id"), text: $bundleID)
                    .onSubmit(addBundleID)
                Button(L("watch.add_app"), action: addBundleID).disabled(normalizedBundleID.isEmpty)
            }
            Divider()
            if store.targets.isEmpty {
                ContentUnavailableView(L("watch.empty"), systemImage: "star")
            } else {
                ScrollView {
                    LazyVStack(spacing: 16) {
                        ForEach(store.targets) { target in
                            targetRow(target)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding()
        .frame(width: 730, height: 540)
    }

    private var normalizedBundleID: String {
        bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func addBundleID() {
        guard !normalizedBundleID.isEmpty else { return }
        store.add(ResourceWatchTarget(kind: .application, key: normalizedBundleID, name: bundleID.trimmingCharacters(in: .whitespacesAndNewlines)))
        bundleID = ""
    }

    private func targetRow(_ target: ResourceWatchTarget) -> some View {
        let group = groups.groups.first { $0.id.uuidString == target.key }
        let samples = store.history[target.id, default: []]
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label(group?.name ?? target.name, systemImage: target.kind == .group ? "square.stack.3d.up" : "app")
                    .font(.headline)
                if target.kind == .group, group == nil {
                    Text(L("watch.group_removed")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) { store.remove(target) } label: {
                    Label(L("watch.remove"), systemImage: "trash").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
            if target.kind == .application {
                Text(target.key).font(.caption).foregroundStyle(.secondary)
            }
            if let sample = samples.last {
                Text(sample.usage.summary).font(.callout).monospacedDigit()
                HStack(spacing: 18) {
                    chart("CPU", color: .blue, points: samples.compactMap { sample in
                        sample.usage.cpu.map { SparkPoint(date: sample.date, value: $0) }
                    })
                    chart(L("metric.memory"), color: .purple, points: samples.compactMap { sample in
                        sample.usage.memory.map { SparkPoint(date: sample.date, value: Double($0)) }
                    })
                }
            } else {
                Text(L("anomaly.waiting")).foregroundStyle(.secondary)
            }
        }
    }

    private func chart(_ title: String, color: Color, points: [SparkPoint]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            SparklineCanvas(series: [SparkSeries(color: color, fillOpacity: 0.15, points: points)])
                .frame(height: 46)
                .padding(5)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
        }
    }
}
