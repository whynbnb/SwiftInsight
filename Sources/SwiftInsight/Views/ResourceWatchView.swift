import SwiftUI

struct ResourceWatchView: View {
    @ObservedObject var store: ResourceWatchStore
    @ObservedObject var groups: ProcessGroupStore
    let selectedApp: ResourceWatchTarget?
    @Binding var requestedID: String?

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
            Text(L("watch.coverage")).font(.caption).foregroundStyle(.secondary)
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
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            ForEach(store.targets) { target in
                                targetRow(target).id(target.id)
                                Divider()
                            }
                        }
                    }
                    .onChange(of: requestedID, initial: true) { _, id in
                        guard let id else { return }
                        proxy.scrollTo(id, anchor: .top)
                        requestedID = nil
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
                WatchAlertButton(target: target, store: store)
                Button(role: .destructive) { store.remove(target) } label: {
                    Label(L("watch.remove"), systemImage: "trash").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
            if target.kind == .application {
                Text(target.key).font(.caption).foregroundStyle(.secondary)
            }
            if let date = store.lastAlerts[target.id] {
                Text(String(format: L("watch.alert_last"), date.formatted(date: .omitted, time: .standard)))
                    .font(.caption).foregroundStyle(.orange)
            }
            if let sample = samples.last {
                Text(sample.usage.summary).font(.callout).monospacedDigit()
                HStack(spacing: 18) {
                    chart("CPU", color: .blue, samples: samples) { usage in
                        guard usage.cpuSampleCount == usage.processCount else { return nil }
                        return usage.cpu
                    }
                    chart(L("metric.memory"), color: .purple, samples: samples) { usage in
                        guard usage.memorySampleCount == usage.processCount else { return nil }
                        return usage.memory.map(Double.init)
                    }
                }
            } else {
                Text(L("anomaly.waiting")).foregroundStyle(.secondary)
            }
        }
    }

    private func chart(
        _ title: String, color: Color, samples: [ResourceWatchStore.Sample],
        value: (ResourceUsage) -> Double?
    ) -> some View {
        var segments: [[SparkPoint]] = []
        var points: [SparkPoint] = []
        for sample in samples {
            if let last = points.last, sample.date.timeIntervalSince(last.date) > 15 {
                segments.append(points)
                points = []
            }
            if let reading = value(sample.usage) {
                points.append(SparkPoint(date: sample.date, value: reading))
            } else if !points.isEmpty {
                segments.append(points)
                points = []
            }
        }
        if !points.isEmpty { segments.append(points) }
        let end = samples.last?.date ?? Date()
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            SparklineCanvas(series: segments.map { SparkSeries(color: color, fillOpacity: 0.15, points: $0) },
                            dateDomain: end.addingTimeInterval(-ResourceWatchStore.historyLength)...end)
                .frame(height: 46)
                .padding(5)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

private struct WatchAlertButton: View {
    let target: ResourceWatchTarget
    @ObservedObject var store: ResourceWatchStore
    @State private var showingEditor = false

    var body: some View {
        let rule = store.alerts[target.id]
        Button {
            showingEditor = true
        } label: {
            Label(L("watch.alert"), systemImage: rule?.isEnabled == true ? "bell.fill" : "bell")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(L("watch.alert"))
        .popover(isPresented: $showingEditor) {
            WatchAlertEditor(rule: rule ?? ResourceWatchAlert()) { updated in
                store.setAlert(updated.isEnabled ? updated : nil, for: target)
                showingEditor = false
            }
        }
    }
}

private struct WatchAlertEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var cpuEnabled: Bool
    @State private var memoryEnabled: Bool
    @State private var cpu: Double
    @State private var memory: Double
    @State private var seconds: Int
    let save: (ResourceWatchAlert) -> Void

    init(rule: ResourceWatchAlert, save: @escaping (ResourceWatchAlert) -> Void) {
        _cpuEnabled = State(initialValue: rule.cpuPercent != nil)
        _memoryEnabled = State(initialValue: rule.memoryGiB != nil)
        _cpu = State(initialValue: rule.cpuPercent ?? 100)
        _memory = State(initialValue: rule.memoryGiB ?? 4)
        _seconds = State(initialValue: rule.seconds)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("watch.alert")).font(.headline)
            HStack {
                Toggle(L("watch.alert_cpu"), isOn: $cpuEnabled)
                TextField(L("watch.alert_cpu"), value: $cpu, format: .number)
                    .labelsHidden().frame(width: 80).disabled(!cpuEnabled)
            }
            HStack {
                Toggle(L("watch.alert_memory"), isOn: $memoryEnabled)
                TextField(L("watch.alert_memory"), value: $memory, format: .number)
                    .labelsHidden().frame(width: 80).disabled(!memoryEnabled)
            }
            Picker(L("watch.alert_duration"), selection: $seconds) {
                ForEach([10, 15, 30, 60], id: \.self) { duration in
                    Text(Duration.seconds(duration).formatted(.units(allowed: [.seconds], width: .abbreviated))).tag(duration)
                }
            }
            Text(L("watch.alert_caption")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L("alert.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("watch.alert_save")) {
                    save(ResourceWatchAlert(cpuPercent: cpuEnabled ? cpu : nil,
                                            memoryGiB: memoryEnabled ? memory : nil, seconds: seconds))
                }
                .keyboardShortcut(.defaultAction)
                .disabled((cpuEnabled && (!cpu.isFinite || cpu <= 0)) || (memoryEnabled && (!memory.isFinite || memory <= 0)))
            }
        }
        .padding()
        .frame(width: 350)
    }
}
