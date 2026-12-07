import SwiftUI

struct ResourceMapView: View {
    let map: ResourceMap?
    @Binding var metric: ResourceMapMetric
    let selectedPID: Int32?
    let onSelect: (MonitoredProcess) -> Void
    @State private var showsHierarchy = true
    @State private var focusPath: [String] = []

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
                    ResourceMapTiles(entries: focused?.children ?? current.entries,
                                     metric: current.metric, size: geometry.size, showsHierarchy: showsHierarchy,
                                     selectedPID: selectedPID, onSelect: onSelect,
                                     insideGroup: focused != nil) { path in
                        focusPath = groups.map(\.id) + path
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

struct ResourceMapTiles: View {
    let entries: [ResourceMap.Entry]
    let metric: ResourceMapMetric
    let size: CGSize
    let showsHierarchy: Bool
    let selectedPID: Int32?
    let onSelect: (MonitoredProcess) -> Void
    let insideGroup: Bool
    let onFocus: ([String]) -> Void
    var depth = 0

    var body: some View {
        let rectangles = ResourceMap.rectangles(for: entries, in: size)
        ZStack(alignment: .topLeading) {
            ForEach(Array(zip(entries, rectangles)), id: \.0.id) { entry, rect in
                // Preserve the outer cards; use only a narrow seam between nested siblings.
                let gap = min(insideGroup ? 0.5 : 1.5, rect.width / 6, rect.height / 6)
                let tile = rect.insetBy(dx: gap, dy: gap)
                let showsChildren = showsHierarchy && !entry.children.isEmpty
                ResourceMapTile(entry: entry, metric: metric, size: tile.size,
                                onSelect: onSelect, showsChildren: showsChildren,
                                insideGroup: insideGroup, depth: depth, onFocus: onFocus,
                                selectedPID: selectedPID)
                    .position(x: tile.midX, y: tile.midY)
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

struct MenuBarResourceMapView: View {
    let map: ResourceMap?
    let metric: ResourceMapMetric
    let onMetricChange: @MainActor @Sendable (ResourceMapMetric) -> Void
    let onSelect: (MonitoredProcess) -> Void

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
                    ResourceMapTiles(entries: map.entries, metric: metric, size: geometry.size,
                                     showsHierarchy: false, selectedPID: nil, onSelect: onSelect,
                                     insideGroup: false, onFocus: { _ in })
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

private struct ResourceMapTile: View {
    let entry: ResourceMap.Entry
    let metric: ResourceMapMetric
    let size: CGSize
    let onSelect: (MonitoredProcess) -> Void
    let showsChildren: Bool
    let insideGroup: Bool
    let depth: Int
    let onFocus: ([String]) -> Void
    let selectedPID: Int32?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var isHovered = false

    private var selected: Bool { entry.process.map { $0.pid == selectedPID } ?? false }

    private static let tileColors: [Color] = [
        Color(red: 0.33, green: 0.55, blue: 0.96), // Blue
        Color(red: 0.63, green: 0.48, blue: 0.91), // Violet
        Color(red: 0.22, green: 0.73, blue: 0.63), // Teal
        Color(red: 0.94, green: 0.58, blue: 0.29), // Orange
        Color(red: 0.89, green: 0.45, blue: 0.65), // Rose
        Color(red: 0.58, green: 0.74, blue: 0.33), // Lime
        Color(red: 0.30, green: 0.69, blue: 0.91), // Sky
        Color(red: 0.93, green: 0.46, blue: 0.43), // Coral
        Color(red: 0.45, green: 0.74, blue: 0.47), // Green
        Color(red: 0.77, green: 0.47, blue: 0.84), // Orchid
        Color(red: 0.86, green: 0.70, blue: 0.30), // Gold
        Color(red: 0.43, green: 0.48, blue: 0.85), // Indigo
        Color(red: 0.33, green: 0.68, blue: 0.75), // Cyan
    ]

    private var tileColor: Color {
        guard entry.process != nil else { return .secondary }
        // FNV-1a: keep the group's color across metrics, refreshes and app launches.
        let hash = entry.id.utf8.reduce(UInt32(2_166_136_261)) { hash, byte in
            (hash ^ UInt32(byte)) &* 16_777_619
        }
        return Self.tileColors[Int(hash % UInt32(Self.tileColors.count))]
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: min(insideGroup ? 2 : 7, size.width / 4, size.height / 4))
        let opacity = colorScheme == .dark ? 0.34 : 0.23
        let tint = tileColor
        let value = metric.formatted(entry.value)
        Group {
            if showsChildren, depth < 4, size.width >= 118, size.height >= 82 {
                let headerHeight: CGFloat = insideGroup ? 20 : 23
                let inset: CGFloat = insideGroup ? 2 : 3
                VStack(spacing: 0) {
                    Button { onFocus([entry.id]) } label: {
                        HStack(spacing: 6) {
                            title(font: .caption.weight(.semibold))
                            Spacer(minLength: 0)
                            Text(value)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, insideGroup ? 5 : 7)
                        .frame(height: headerHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isHovered = $0 }
                    .background(.primary.opacity(isHovered ? 0.08 : 0))
                    .help(tooltip(value: value))
                    .accessibilityLabel(entry.name)
                    .accessibilityValue(accessibilityValue(value))
                    .accessibilityHint(L("map.zoom"))

                    ResourceMapTiles(entries: entry.children, metric: metric,
                                     size: CGSize(width: size.width - 2 * inset,
                                                  height: size.height - headerHeight - inset),
                                     showsHierarchy: true, selectedPID: selectedPID, onSelect: onSelect,
                                     insideGroup: true, onFocus: { onFocus([entry.id] + $0) }, depth: depth + 1)
                        .background {
                            let well = RoundedRectangle(cornerRadius: 3)
                            well.fill(Color(nsColor: .controlBackgroundColor))
                            well.fill(tint.opacity(0.16))
                        }
                }
                .padding(.bottom, inset)
                .frame(width: size.width, height: size.height)
                .background(tint.opacity(opacity), in: shape)
            } else if showsChildren || entry.process != nil {
                Button {
                    if showsChildren {
                        onFocus([entry.id])
                    } else if let process = entry.process {
                        onSelect(process)
                    }
                } label: {
                    label(value: value, shape: shape, tint: tint, opacity: opacity)
                }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityLabel(entry.name)
                .accessibilityValue(accessibilityValue(value))
                .accessibilityHint(showsChildren ? L("map.zoom") : L("map.process_details"))
                .help(tooltip(value: value))
            } else {
                label(value: value, shape: shape, tint: tint, opacity: opacity)
                    .accessibilityLabel(entry.name)
                    .accessibilityValue("\(metric.title) \(value)")
                    .help("\(entry.name) · \(metric.title) \(value)")
            }
        }
        .overlay {
            let border = tint.opacity(isHovered ? 0.70 : (showsChildren ? 0.50 : 0.36))
            let width = min(selected ? 2 : (insideGroup ? 1 / displayScale : 1), size.width / 3, size.height / 3)
            shape.strokeBorder(selected ? Color.accentColor : border, lineWidth: width)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .clipShape(shape)
    }

    private func label(value: String, shape: RoundedRectangle, tint: Color, opacity: Double) -> some View {
        VStack(spacing: 2) {
            if size.width >= 48, size.height >= 20 {
                HStack(spacing: 4) {
                    title(font: size.width >= 140 && size.height >= 74 ? .callout.weight(.semibold) : .caption.weight(.semibold))
                    if showsChildren {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if size.height >= 38 {
                    Text(tileReading(value))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if insideGroup, size.width >= 72, size.width < 135, size.height >= 54, let process = entry.process {
                    Text(verbatim: "PID \(process.pid)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 5)
        .frame(width: size.width, height: size.height)
        .background(tint.opacity(opacity + (isHovered || selected ? 0.14 : 0)), in: shape)
        .contentShape(shape)
    }

    private func title(font: Font) -> some View {
        HStack(spacing: 4) {
            if let category = entry.process?.category {
                Circle()
                    .fill(category.tint)
                    .strokeBorder(.primary.opacity(0.25), lineWidth: 0.5)
                    .frame(width: 6, height: 6)
            }
            Text(entry.name)
                .font(font)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func tileReading(_ value: String) -> String {
        guard insideGroup, size.width >= 135, let process = entry.process else { return value }
        return "\(value) · PID \(process.pid)"
    }

    private func accessibilityValue(_ value: String) -> String {
        guard let process = entry.process else { return "\(metric.title) \(value)" }
        return "\(metric.title) \(value) · \(process.category.displayName) · PID \(process.pid)"
    }

    private func tooltip(value: String) -> String {
        let coverage = String(format: L("map.coverage"), entry.sampledCount, entry.count)
        let summary = "\(entry.name)\n\(accessibilityValue(value)) · \(coverage)"
        if showsChildren {
            return "\(summary) · \(String(format: L("map.process_count"), entry.count))\n\(L("map.zoom"))"
        }
        guard let process = entry.process else { return summary }
        return summary + "\n" + String(format: L("map.open_process"), process.name, process.pid)
    }
}
