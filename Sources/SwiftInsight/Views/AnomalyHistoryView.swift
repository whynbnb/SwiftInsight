import SwiftUI

struct AnomalyHistoryView: View {
    @ObservedObject var store: AnomalyCaptureStore
    @Binding var requestedID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var frameID: UUID?
    @State private var missingCapture = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("anomaly.title")).font(.headline)
                Spacer()
                Button(L("diagnostics.done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            if store.storageFailed {
                Text(L("anomaly.storage_error")).foregroundStyle(.orange).padding(.bottom, 8)
            }
            if missingCapture {
                Text(L("anomaly.missing")).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            Divider()
            if store.captures.isEmpty {
                ContentUnavailableView(L("anomaly.empty"), systemImage: "waveform.path.ecg")
            } else {
                HSplitView {
                    List(store.captures, selection: $selectedID) { capture in
                        VStack(alignment: .leading) {
                            Text(capture.startedAt, format: .dateTime.month().day().hour().minute().second())
                            Text(capture.triggers.map(\.label).joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(capture.id)
                    }
                    .frame(minWidth: 190, idealWidth: 220, maxWidth: 270)
                    if let capture = store.captures.first(where: { $0.id == selectedID }) {
                        captureDetail(capture).id(capture.id)
                    } else {
                        ContentUnavailableView(L("anomaly.choose"), systemImage: "waveform.path.ecg")
                    }
                }
            }
        }
        .frame(width: 820, height: 560)
        .onAppear {
            store.load()
            if selectedID == nil { selectedID = store.captures.first?.id }
        }
        .onChange(of: requestedID, initial: true) { _, id in
            guard let id else { return }
            store.load()
            missingCapture = !store.captures.contains { $0.id == id }
            selectedID = missingCapture ? store.captures.first?.id : id
            frameID = nil
            requestedID = nil
        }
        .onChange(of: selectedID) { frameID = nil }
        .onChange(of: store.captures.first?.id) { _, first in
            if selectedID == nil { selectedID = first }
        }
    }

    @ViewBuilder
    private func captureDetail(_ capture: AnomalyCapture) -> some View {
        let summary = capture.summary
        let frame = capture.frames.first(where: { $0.id == frameID }) ?? summary?.peak
        VStack(alignment: .leading) {
            if let frame {
                Picker(L("anomaly.frames"), selection: $frameID) {
                    Text(L("anomaly.peak_sample")).tag(nil as UUID?)
                    ForEach(capture.frames) { sample in
                        Text(sample.timestamp, style: .time).tag(Optional(sample.id))
                    }
                }
                Text("CPU \(frame.cpu, specifier: "%.0f")% · \(pressureLabel(frame.pressure))")
                    .font(.callout).foregroundStyle(.secondary)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let summary { summaryView(summary) }
                    if let samples = capture.leadUp, !samples.isEmpty {
                        leadUpView(samples, trigger: capture.startedAt)
                    }
                    if let frame {
                        entries(frame.appsByCPU, title: "anomaly.apps.cpu")
                        entries(frame.appsByMemory, title: "anomaly.apps.memory")
                        entries(frame.groups, title: "anomaly.groups")
                    } else {
                        ContentUnavailableView(L("anomaly.waiting"), systemImage: "clock")
                    }
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func leadUpView(_ samples: [AnomalyCapture.SystemSample], trigger: Date) -> some View {
        let domain = trigger.addingTimeInterval(-120)...trigger
        return GroupBox(L("anomaly.lead_up")) {
            VStack(alignment: .leading, spacing: 5) {
                let cpu = samples.map { SparkPoint(date: $0.timestamp, value: $0.cpu) }
                let pressure = samples.map { SparkPoint(date: $0.timestamp, value: $0.memoryPressure) }
                HStack {
                    Label("CPU", systemImage: "circle.fill").foregroundStyle(.blue)
                    Label(L("anomaly.trigger.memory"), systemImage: "circle.fill").foregroundStyle(.orange)
                    Spacer()
                    Text("0–100%").foregroundStyle(.secondary)
                }
                .font(.caption)
                SparklineCanvas(series: [
                    SparkSeries(color: .blue, fillOpacity: 0, points: cpu),
                    SparkSeries(color: .orange, fillOpacity: 0, points: pressure),
                ], yUpperBound: 100, dateDomain: domain)
                .frame(height: 62)
                HStack {
                    Text(L("anomaly.lead_up_start"))
                    Spacer()
                    Text(L("anomaly.lead_up_trigger"))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func summaryView(_ summary: AnomalyCapture.Summary) -> some View {
        GroupBox(L("anomaly.summary")) {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(L("anomaly.peak_cpu")) \(summary.maximumCPU, specifier: "%.0f")% · \(pressureLabel(summary.maximumPressure))")
                if let app = summary.topCPU {
                    Text("\(L("anomaly.avg_cpu")) \(app.name) · \(app.average, specifier: "%.1f")%")
                }
                if let app = summary.topGrowth {
                    let bytes = ByteCountFormatter.string(fromByteCount: Int64(clamping: app.bytes), countStyle: .memory)
                    Text("\(L("anomaly.memory_growth")) \(app.name) · +\(bytes)")
                }
                Text(L("anomaly.summary_coverage")).font(.caption).foregroundStyle(.secondary)
                Text(L("compare.coverage")).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func entries(_ entries: [ResourceEntry], title: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L(title)).font(.headline)
            if entries.isEmpty { Text("—").foregroundStyle(.secondary) }
            ForEach(entries) { entry in
                HStack {
                    Text(entry.name).lineLimit(1)
                    Spacer()
                    Text(entry.usage.summary).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    private func pressureLabel(_ pressure: Int) -> String {
        var metrics = SystemMetrics()
        metrics.memoryPressureLevel = pressure
        return String(format: L("anomaly.pressure"), metrics.memoryPressureLabel)
    }
}
