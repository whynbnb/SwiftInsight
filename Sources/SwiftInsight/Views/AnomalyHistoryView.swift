import SwiftUI

struct AnomalyHistoryView: View {
    @ObservedObject var store: AnomalyCaptureStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var frameID: UUID?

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
            selectedID = store.captures.first?.id
        }
        .onChange(of: selectedID) { frameID = nil }
        .onChange(of: store.captures.first?.id) { _, first in
            if selectedID == nil { selectedID = first }
        }
    }

    @ViewBuilder
    private func captureDetail(_ capture: AnomalyCapture) -> some View {
        if let frame = capture.frames.first(where: { $0.id == frameID }) ?? capture.frames.last {
            VStack(alignment: .leading) {
                Picker(L("anomaly.frames"), selection: $frameID) {
                    ForEach(capture.frames) { sample in
                        Text(sample.timestamp, style: .time).tag(Optional(sample.id))
                    }
                }
                .onChange(of: capture.frames.count, initial: true) {
                    if frameID == nil { frameID = capture.frames.last?.id }
                }
                Text("CPU \(frame.cpu, specifier: "%.0f")% · \(pressureLabel(frame.pressure))")
                    .font(.callout).foregroundStyle(.secondary)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        entries(frame.appsByCPU, title: "anomaly.apps.cpu")
                        entries(frame.appsByMemory, title: "anomaly.apps.memory")
                        entries(frame.groups, title: "anomaly.groups")
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ContentUnavailableView(L("anomaly.waiting"), systemImage: "clock")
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
