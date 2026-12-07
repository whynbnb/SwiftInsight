import SwiftUI

struct ResourceMapView: View {
    let map: ResourceMap?
    @Binding var metric: ResourceMapMetric
    let selectedPID: Int32?
    let onSelect: (MonitoredProcess) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsHierarchy = true
    @State private var focusPath: [String] = []
    @State private var cache = ResourceMapPlanCache()

    private func focusedGroups(in entries: [ResourceMap.Entry]) -> [ResourceMap.Entry] {
        var groups: [ResourceMap.Entry] = []
        var level = entries
        for id in focusPath {
            guard let group = level.first(where: { $0.id == id }), !group.children.isEmpty else { break }
            groups.append(group)
            level = group.children
        }
        return groups
    }

    var body: some View {
        let current = map.flatMap { $0.metric == metric ? $0 : nil }
        let groups = focusedGroups(in: current?.entries ?? [])
        let focused = showsHierarchy ? groups.last : nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker(L("map.metric"), selection: $metric) {
                    ForEach(ResourceMapMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Text(L(metric == .cpu ? "map.cpu_caption" : "map.memory_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(L(metric == .cpu ? "map.cpu_help" : "map.memory_help"))

                Toggle(L("map.hierarchy"), isOn: $showsHierarchy)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()
                    .help(L("map.hierarchy_help"))

                Spacer(minLength: 8)

                if let current, current.sampledProcessCount > 0 {
                    Text(metric.formatted(focused?.value ?? current.total))
                        .font(.callout.weight(.semibold).monospacedDigit())
                    Text(String(format: L("map.coverage"), focused?.sampledCount ?? current.sampledProcessCount,
                                focused?.count ?? current.processCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help(L("map.coverage_help"))
                }
            }

            if let focused {
                HStack(spacing: 8) {
                    Button {
                        focusPath = Array(groups.dropLast().map(\.id))
                    } label: {
                        Label(L("map.back"), systemImage: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    .fixedSize()

                    Text(groups.map(\.name).joined(separator: " › "))
                        .lineLimit(1)
                        .truncationMode(.head)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if let process = focused.process {
                        Button(L("map.process_details")) { onSelect(process) }
                            .buttonStyle(.borderless)
                    }
                }
                .font(.caption)
            }

            GeometryReader { geometry in
                if let current, !current.entries.isEmpty {
                    let plan = cache.plan(
                        for: current,
                        focusPath: focusPath,
                        size: geometry.size,
                        showsHierarchy: showsHierarchy,
                        isDark: colorScheme == .dark
                    )
                    ZStack {
                        ResourceMapCanvas(plan: plan)
                            .equatable()
                        ResourceMapPointerLayer(plan: plan, selectedPID: selectedPID) { action in
                            switch action {
                            case .select(let process):
                                onSelect(process)
                            case .focus(let path):
                                focusPath = path
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(emptyTitle(current), systemImage: "square.grid.3x3")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if let current, !current.entries.isEmpty {
                HStack(spacing: 10) {
                    Text(L("map.category_dots"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach([ProcessCategory.appleSystem, .appleApp, .thirdParty]) { category in
                        CategoryBadge(category: category)
                    }
                    Spacer(minLength: 8)
                    Text(focused.map { String(format: L("map.process_count"), $0.count) }
                         ?? String(format: L("map.entries"), current.entryCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: showsHierarchy) { _, enabled in
            if !enabled { focusPath = [] }
        }
        .onChange(of: current.map { _ in groups.map(\.id) }) { _, path in
            if let path, path != focusPath { focusPath = path }
        }
    }

    private func emptyTitle(_ map: ResourceMap?) -> String {
        guard let map else { return L("map.waiting") }
        if map.processCount == 0 { return L("map.no_matches") }
        if map.sampledProcessCount == 0 { return L("map.unavailable") }
        return L("map.zero")
    }
}

struct MenuBarResourceMapView: View {
    let map: ResourceMap?
    let metric: ResourceMapMetric
    let onMetricChange: @MainActor @Sendable (ResourceMapMetric) -> Void
    let onSelect: (MonitoredProcess) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var cache = ResourceMapPlanCache()

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text(L("mode.resourceMap"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Picker(L("map.metric"), selection: Binding(get: { metric }, set: onMetricChange)) {
                    ForEach(ResourceMapMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }

            GeometryReader { geometry in
                if let map, !map.entries.isEmpty {
                    let plan = cache.plan(
                        for: map,
                        focusPath: [],
                        size: geometry.size,
                        showsHierarchy: false,
                        isDark: colorScheme == .dark
                    )
                    ZStack {
                        ResourceMapCanvas(plan: plan)
                            .equatable()
                        ResourceMapPointerLayer(plan: plan, selectedPID: nil) { action in
                            if case .select(let process) = action { onSelect(process) }
                        }
                    }
                } else {
                    Text(L(map == nil ? "map.waiting" : "mb.none"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
