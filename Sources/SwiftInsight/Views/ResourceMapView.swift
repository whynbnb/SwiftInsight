import SwiftUI

struct ResourceMapView: View {
    let map: ResourceMap?
    @Binding var metric: ResourceMapMetric
    let selectedPID: Int32?
    let onSelect: (MonitoredProcess) -> Void

    var body: some View {
        let current = map.flatMap { $0.metric == metric ? $0 : nil }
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

                Spacer(minLength: 8)

                if let current, current.sampledProcessCount > 0 {
                    Text(metric.formatted(current.total))
                        .font(.callout.weight(.semibold).monospacedDigit())
                    Text(String(format: L("map.coverage"), current.sampledProcessCount, current.processCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help(L("map.coverage_help"))
                }
            }

            GeometryReader { geometry in
                if let current, !current.entries.isEmpty {
                    let rectangles = current.rectangles(in: geometry.size)
                    ForEach(Array(zip(current.entries, rectangles)), id: \.0.id) { entry, rect in
                        // Keep tiny tiles visible without using a gap wider than the tile.
                        let gap = min(1.5, rect.width / 6, rect.height / 6)
                        let tile = rect.insetBy(dx: gap, dy: gap)
                        ResourceMapTile(entry: entry, metric: current.metric, size: tile.size,
                                        selected: entry.process.map { $0.pid == selectedPID } ?? false,
                                        onSelect: onSelect)
                            .position(x: tile.midX, y: tile.midY)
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
                    Text(String(format: L("map.entries"), current.entryCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func emptyTitle(_ map: ResourceMap?) -> String {
        guard let map else { return L("map.waiting") }
        if map.processCount == 0 { return L("map.no_matches") }
        if map.sampledProcessCount == 0 { return L("map.unavailable") }
        return L("map.zero")
    }
}

private struct ResourceMapTile: View {
    let entry: ResourceMap.Entry
    let metric: ResourceMapMetric
    let size: CGSize
    let selected: Bool
    let onSelect: (MonitoredProcess) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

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
        let shape = RoundedRectangle(cornerRadius: min(7, size.width / 4, size.height / 4))
        let opacity = colorScheme == .dark ? 0.34 : 0.23
        let tint = tileColor
        let value = metric.formatted(entry.value)
        Group {
            if let process = entry.process {
                Button {
                    onSelect(process)
                } label: {
                    label(value: value, shape: shape, tint: tint, opacity: opacity)
                }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityLabel(entry.name)
                .accessibilityValue("\(metric.title) \(value) · \(process.category.displayName)")
                .help(tooltip(for: process, value: value))
            } else {
                label(value: value, shape: shape, tint: tint, opacity: opacity)
                    .accessibilityLabel(entry.name)
                    .accessibilityValue("\(metric.title) \(value)")
                    .help("\(entry.name) · \(metric.title) \(value)")
            }
        }
    }

    private func label(value: String, shape: RoundedRectangle, tint: Color, opacity: Double) -> some View {
        VStack(spacing: 2) {
            if size.width >= 48, size.height >= 20 {
                HStack(spacing: 4) {
                    if let category = entry.process?.category {
                        Circle()
                            .fill(category.tint)
                            .strokeBorder(.primary.opacity(0.25), lineWidth: 0.5)
                            .frame(width: 6, height: 6)
                    }
                    Text(entry.name)
                        .font(size.width >= 140 && size.height >= 74 ? .callout.weight(.semibold) : .caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if size.height >= 38 {
                    Text(value)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 5)
        .frame(width: size.width, height: size.height)
        .background(tint.opacity(opacity + (isHovered || selected ? 0.14 : 0)), in: shape)
        .overlay {
            shape.strokeBorder(selected ? Color.accentColor : tint.opacity(isHovered ? 0.70 : 0.36),
                               lineWidth: selected ? 2 : 1)
        }
        .clipShape(shape)
        .contentShape(shape)
    }

    private func tooltip(for process: MonitoredProcess, value: String) -> String {
        let coverage = String(format: L("map.coverage"), entry.sampledCount, entry.count)
        return "\(entry.name) · \(process.category.displayName)\n\(metric.title) \(value) · \(coverage)\n"
            + String(format: L("map.open_process"), process.name, process.pid)
    }
}
