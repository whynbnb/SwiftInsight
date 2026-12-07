import AppKit
import SwiftUI

/// Immutable drawing plan for one resource map layout.
///
/// The SwiftUI version used one interactive view per tile (hundreds of them),
/// which dominated layout time on every refresh. Shapes and labels are now a
/// flat display list: one Canvas for the fills, a light label overlay, and a
/// single hit-testing layer. Tile count no longer multiplies view hierarchy.
struct ResourceMapPlan: Sendable {
    struct Key: Equatable, Sendable {
        var revision: Int
        var width: Int
        var height: Int
        var showsHierarchy: Bool
        var focusPath: [String]
        var isDark: Bool
    }

    struct Shape: Sendable {
        var rect: CGRect
        var cornerRadius: CGFloat
        var fill: Color
        var stroke: Color?
        var lineWidth: CGFloat
    }

    enum LabelStyle: Sendable {
        case tile(titleSize: CGFloat, showsValue: Bool, showsDetail: Bool, showsZoom: Bool)
        case header(showsValue: Bool)
    }

    struct Label: Identifiable, Sendable {
        let id: String
        let rect: CGRect
        let title: String
        let value: String?
        let detail: String?
        let dot: Color?
        let style: LabelStyle
    }

    enum Action: Sendable {
        case select(MonitoredProcess)
        case focus([String])
    }

    struct Hit: Sendable {
        let id: String
        let rect: CGRect
        let action: Action
        let tooltip: String
    }

    let key: Key
    var shapes: [Shape] = []
    var labels: [Label] = []
    var hits: [Hit] = []
    var selectedRects: [Int32: CGRect] = [:]

    func hit(at point: CGPoint) -> Hit? {
        hits.last { $0.rect.contains(point) }
    }
}

enum ResourceMapPalette {
    static let tileColors: [Color] = [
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

    static func tint(for id: String, hasProcess: Bool) -> Color {
        guard hasProcess else { return .secondary }
        // FNV-1a: keep the group's color across metrics, refreshes and app launches.
        let hash = id.utf8.reduce(UInt32(2_166_136_261)) { hash, byte in
            (hash ^ UInt32(byte)) &* 16_777_619
        }
        return tileColors[Int(hash % UInt32(tileColors.count))]
    }
}

@MainActor
enum ResourceMapPlanBuilder {
    static func build(
        map: ResourceMap?,
        focusPath: [String],
        size: CGSize,
        showsHierarchy: Bool,
        isDark: Bool
    ) -> ResourceMapPlan {
        let key = ResourceMapPlan.Key(
            revision: map?.revision ?? -1,
            width: Int(size.width.rounded()),
            height: Int(size.height.rounded()),
            showsHierarchy: showsHierarchy,
            focusPath: focusPath,
            isDark: isDark
        )
        let plan = ResourceMapPlan(key: key)
        guard let map, size.width > 1, size.height > 1 else { return plan }

        var level = map.entries
        var groups: [ResourceMap.Entry] = []
        for id in focusPath {
            guard let group = level.first(where: { $0.id == id && !$0.children.isEmpty }) else { break }
            groups.append(group)
            level = group.children
        }
        let focused = groups.last
        let entries = showsHierarchy ? (focused?.children ?? map.entries) : map.entries
        let path = groups.map(\.id)

        var context = Context(plan: plan, metric: map.metric, showsHierarchy: showsHierarchy, isDark: isDark)
        context.add(entries, in: CGRect(origin: .zero, size: size), insideGroup: focused != nil, depth: 0, pathPrefix: path)
        return context.plan
    }

    private struct Context {
        var plan: ResourceMapPlan
        let metric: ResourceMapMetric
        let showsHierarchy: Bool
        let isDark: Bool

        private var fillOpacity: Double { isDark ? 0.34 : 0.23 }
        private var borderOpacity: Double { isDark ? 0.42 : 0.32 }

        mutating func add(
            _ entries: [ResourceMap.Entry],
            in rect: CGRect,
            insideGroup: Bool,
            depth: Int,
            pathPrefix: [String]
        ) {
            let cells = ResourceMap.rectangles(for: entries, in: rect.size)
            for (entry, cell) in zip(entries, cells) {
                let cell = cell.offsetBy(dx: rect.minX, dy: rect.minY)
                // Outer cards keep their seam; nested siblings only need a hairline.
                let gap = min(insideGroup ? 0.5 : 1.5, cell.width / 6, cell.height / 6)
                let tile = cell.insetBy(dx: gap, dy: gap)
                guard tile.width > 0.5, tile.height > 0.5 else { continue }

                let tint = ResourceMapPalette.tint(for: entry.id, hasProcess: entry.process != nil)
                let radius = min(insideGroup ? 2 : 7, tile.width / 4, tile.height / 4)
                let expandable = showsHierarchy && !entry.children.isEmpty && depth < 4
                    && tile.width >= 118 && tile.height >= 82

                if expandable {
                    addExpanded(entry, tile: tile, tint: tint, radius: radius, insideGroup: insideGroup,
                                depth: depth, pathPrefix: pathPrefix)
                } else {
                    addLeaf(entry, tile: tile, tint: tint, radius: radius, insideGroup: insideGroup,
                            pathPrefix: pathPrefix)
                }
            }
        }

        private mutating func addExpanded(
            _ entry: ResourceMap.Entry, tile: CGRect, tint: Color, radius: CGFloat,
            insideGroup: Bool, depth: Int, pathPrefix: [String]
        ) {
            let headerHeight: CGFloat = insideGroup ? 20 : 23
            let inset: CGFloat = insideGroup ? 2 : 3
            plan.shapes.append(.init(rect: tile, cornerRadius: radius,
                                     fill: tint.opacity(fillOpacity), stroke: tint.opacity(0.50),
                                     lineWidth: insideGroup ? 0.5 : 1))

            let header = CGRect(x: tile.minX, y: tile.minY, width: tile.width, height: headerHeight)
            let well = CGRect(x: tile.minX + inset, y: tile.minY + headerHeight,
                              width: max(0, tile.width - inset * 2),
                              height: max(0, tile.height - headerHeight - inset))
            if well.width > 1, well.height > 1 {
                plan.shapes.append(.init(rect: well, cornerRadius: 3,
                                         fill: Color(nsColor: .controlBackgroundColor),
                                         stroke: nil, lineWidth: 0))
                plan.shapes.append(.init(rect: well, cornerRadius: 3,
                                         fill: tint.opacity(0.16), stroke: nil, lineWidth: 0))
            }

            let path = pathPrefix + [entry.id]
            let coverage = String(format: L("map.coverage"), entry.sampledCount, entry.count)
            let headerTooltip = "\(entry.name)\n\(metric.title) \(metric.formatted(entry.value)) · \(coverage)\n\(L("map.zoom"))"
            plan.hits.append(.init(id: entry.id + "#header", rect: header, action: .focus(path), tooltip: headerTooltip))
            plan.hits.append(.init(id: entry.id + "#body", rect: well, action: .focus(path), tooltip: headerTooltip))

            let pad: CGFloat = insideGroup ? 5 : 7
            plan.labels.append(.init(
                id: entry.id + "#header",
                rect: header.insetBy(dx: pad, dy: 2),
                title: entry.name,
                value: metric.formatted(entry.value),
                detail: nil,
                dot: entry.process?.category.tint,
                style: .header(showsValue: header.width >= 130)
            ))

            guard well.width > 1, well.height > 1 else { return }
            add(entry.children, in: well, insideGroup: true, depth: depth + 1, pathPrefix: path)
        }

        private mutating func addLeaf(
            _ entry: ResourceMap.Entry, tile: CGRect, tint: Color, radius: CGFloat,
            insideGroup: Bool, pathPrefix: [String]
        ) {
            let hasChildren = !entry.children.isEmpty
            let showsZoom = showsHierarchy && hasChildren
            plan.shapes.append(.init(
                rect: tile, cornerRadius: radius,
                fill: tint.opacity(fillOpacity),
                stroke: tint.opacity(hasChildren ? 0.50 : borderOpacity),
                lineWidth: insideGroup ? 0.5 : 1
            ))

            let action: ResourceMapPlan.Action? = {
                if showsZoom { return .focus(pathPrefix + [entry.id]) }
                if let process = entry.process { return .select(process) }
                return nil
            }()
            let coverage = String(format: L("map.coverage"), entry.sampledCount, entry.count)
            let tooltip: String = {
                let reading = entry.process.map { "\(metric.title) \(metric.formatted(entry.value)) · \($0.category.displayName)" }
                    ?? "\(metric.title) \(metric.formatted(entry.value))"
                let summary = "\(entry.name)\n\(reading) · \(coverage)"
                if showsZoom { return summary + "\n" + L("map.zoom") }
                guard let process = entry.process else { return summary }
                return summary + "\n" + String(format: L("map.open_process"), process.name, process.pid)
            }()
            if let action {
                plan.hits.append(.init(id: entry.id, rect: tile, action: action, tooltip: tooltip))
                if case .select(let process) = action { plan.selectedRects[process.pid] = tile }
            }

            guard tile.width >= 48, tile.height >= 20 else { return }
            let large = tile.width >= 140 && tile.height >= 74
            plan.labels.append(.init(
                id: entry.id + "#tile",
                rect: tile.insetBy(dx: 5, dy: 2),
                title: entry.name,
                value: tile.height >= 38 ? metric.formatted(entry.value) : nil,
                detail: insideGroup && tile.width >= 72 && tile.width < 135 && tile.height >= 54
                    ? entry.process.map { "PID \($0.pid)" } : nil,
                dot: entry.process?.category.tint,
                style: .tile(titleSize: large ? 13 : 11,
                             showsValue: tile.height >= 38,
                             showsDetail: insideGroup && tile.width >= 72 && tile.width < 135 && tile.height >= 54,
                             showsZoom: showsZoom)
            ))
        }
    }
}

@MainActor
final class ResourceMapPlanCache {
    private var key: ResourceMapPlan.Key?
    private var plan: ResourceMapPlan?

    func plan(
        for map: ResourceMap?,
        focusPath: [String],
        size: CGSize,
        showsHierarchy: Bool,
        isDark: Bool
    ) -> ResourceMapPlan {
        let rounded = CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
        let next = ResourceMapPlan.Key(
            revision: map?.revision ?? -1,
            width: Int(rounded.width),
            height: Int(rounded.height),
            showsHierarchy: showsHierarchy,
            focusPath: focusPath,
            isDark: isDark
        )
        if next == key, let plan { return plan }
        let plan = ResourceMapPlanBuilder.build(
            map: map, focusPath: focusPath, size: rounded,
            showsHierarchy: showsHierarchy, isDark: isDark
        )
        key = next
        self.plan = plan
        return plan
    }
}

/// Fills, borders and hairlines. Labels live in a sibling overlay so hover
/// updates never invalidate text layout.
struct ResourceMapCanvas: View, Equatable {
    let plan: ResourceMapPlan

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.plan.key == rhs.plan.key
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for shape in plan.shapes {
                    let path = Path(roundedRect: shape.rect, cornerRadius: shape.cornerRadius)
                    context.fill(path, with: .color(shape.fill))
                    if let stroke = shape.stroke, shape.lineWidth > 0 {
                        context.stroke(path, with: .color(stroke), lineWidth: shape.lineWidth)
                    }
                }
            }
            .accessibilityHidden(true)

            ZStack(alignment: .topLeading) {
                ForEach(plan.labels) { label in
                    ResourceMapLabelView(label: label)
                        .frame(width: label.rect.width, height: label.rect.height)
                        .position(x: label.rect.midX, y: label.rect.midY)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct ResourceMapLabelView: View {
    let label: ResourceMapPlan.Label

    var body: some View {
        switch label.style {
        case .header(let showsValue):
            HStack(spacing: 5) {
                titleRow(font: .system(size: 11, weight: .semibold), dot: label.dot, zoom: false)
                Spacer(minLength: 2)
                if showsValue, let value = label.value {
                    Text(value)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .tile(let titleSize, let showsValue, let showsDetail, let showsZoom):
            VStack(spacing: 2) {
                titleRow(font: .system(size: titleSize, weight: .semibold), dot: label.dot, zoom: showsZoom)
                if showsValue, let value = label.value {
                    Text(value)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if showsDetail, let detail = label.detail {
                    Text(detail)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func titleRow(font: Font, dot: Color?, zoom: Bool) -> some View {
        HStack(spacing: 4) {
            if let dot {
                Circle()
                    .fill(dot)
                    .overlay { Circle().strokeBorder(.primary.opacity(0.25), lineWidth: 0.5) }
                    .frame(width: 6, height: 6)
            }
            Text(label.title)
                .font(font)
                .lineLimit(1)
                .truncationMode(.tail)
            if zoom {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Transparent pointer layer: one AppKit view hit-tests the whole map, so
/// switching and clicking never rebuild a per-tile view tree. Hover state is
/// re-resolved after every refresh, so the highlight and tooltip follow the
/// tile that is currently under a stationary pointer.
struct ResourceMapPointerLayer: View {
    let plan: ResourceMapPlan
    let selectedPID: Int32?
    let onPerform: (ResourceMapPlan.Action) -> Void
    @State private var hovered: Hover?
    @State private var bubbleSize = CGSize.zero

    private struct Hover {
        var hit: ResourceMapPlan.Hit
        var point: CGPoint
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    if let rect = hovered?.hit.rect {
                        let path = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4)
                        context.stroke(path, with: .color(.accentColor), lineWidth: 1.5)
                    }
                    if let selectedPID, let rect = plan.selectedRects[selectedPID] {
                        let path = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4)
                        context.stroke(path, with: .color(.accentColor), lineWidth: 2)
                    }
                }
                .allowsHitTesting(false)

                if let hovered {
                    ResourceMapTooltip(text: hovered.hit.tooltip)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { bubbleSize = $0 }
                        .position(bubbleCenter(in: geometry.size, at: hovered.point))
                        .allowsHitTesting(false)
                }

                ResourceMapMouseLayer(plan: plan) { hit, point in
                    if let hit, let point {
                        hovered = Hover(hit: hit, point: point)
                    } else {
                        hovered = nil
                    }
                } onPerform: { action in
                    onPerform(action)
                }
            }
        }
    }

    private func bubbleCenter(in size: CGSize, at point: CGPoint) -> CGPoint {
        let width = bubbleSize.width > 1 ? bubbleSize.width : 240
        let height = bubbleSize.height > 1 ? bubbleSize.height : 58
        var x = point.x + 14
        var y = point.y + 18
        if x + width > size.width - 6 { x = point.x - width - 14 }
        if y + height > size.height - 6 { y = point.y - height - 14 }
        x = min(max(x, 6), max(6, size.width - width - 6))
        y = min(max(y, 6), max(6, size.height - height - 6))
        return CGPoint(x: x + width / 2, y: y + height / 2)
    }
}

/// Lightweight hover bubble. AppKit's tooltip waits for its own timer, which is
/// slow for a surface that refreshes every couple of seconds.
private struct ResourceMapTooltip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 260, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
}

private struct ResourceMapMouseLayer: NSViewRepresentable {
    let plan: ResourceMapPlan
    let onHover: (ResourceMapPlan.Hit?, CGPoint?) -> Void
    let onPerform: (ResourceMapPlan.Action) -> Void

    func makeNSView(context: Context) -> MouseView {
        let view = MouseView()
        view.apply(plan: plan, onHover: onHover, onPerform: onPerform)
        return view
    }

    func updateNSView(_ view: MouseView, context: Context) {
        view.apply(plan: plan, onHover: onHover, onPerform: onPerform)
    }

    final class MouseView: NSView {
        private var plan: ResourceMapPlan?
        private var onHover: ((ResourceMapPlan.Hit?, CGPoint?) -> Void)?
        private var onPerform: ((ResourceMapPlan.Action) -> Void)?
        private var hoveredRect: CGRect?
        private var hoveredID: String?
        private var tooltip: String?
        private var lastPoint: CGPoint?
        private var downPoint: NSPoint?

        override var isFlipped: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        func apply(
            plan: ResourceMapPlan,
            onHover: @escaping (ResourceMapPlan.Hit?, CGPoint?) -> Void,
            onPerform: @escaping (ResourceMapPlan.Action) -> Void
        ) {
            let changed = self.plan?.key != plan.key
            self.plan = plan
            self.onHover = onHover
            self.onPerform = onPerform
            if changed {
                // The tiles may have moved; re-evaluate whatever is under the pointer.
                DispatchQueue.main.async { [weak self] in self?.refreshHoverFromPointer() }
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            ))
        }

        override func mouseEntered(with event: NSEvent) {
            updateHover(at: convert(event.locationInWindow, from: nil))
        }

        override func mouseMoved(with event: NSEvent) {
            updateHover(at: convert(event.locationInWindow, from: nil))
        }

        override func mouseExited(with event: NSEvent) {
            lastPoint = nil
            clearHover()
        }

        override func mouseDown(with event: NSEvent) {
            downPoint = convert(event.locationInWindow, from: nil)
        }

        override func mouseUp(with event: NSEvent) {
            guard event.clickCount <= 1 else {
                downPoint = nil
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            if let downPoint,
               hypot(point.x - downPoint.x, point.y - downPoint.y) < 4,
               let hit = plan?.hit(at: point) {
                onPerform?(hit.action)
            }
            downPoint = nil
        }

        private func refreshHoverFromPointer() {
            guard let lastPoint else { return }
            let point: CGPoint
            if let window, window.isVisible {
                let current = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                point = bounds.contains(current) ? current : lastPoint
            } else {
                point = lastPoint
            }
            updateHover(at: point)
        }

        private func updateHover(at point: CGPoint) {
            lastPoint = point
            guard let hit = plan?.hit(at: point) else {
                clearHover()
                return
            }
            let changed = hit.id != hoveredID || hit.rect != hoveredRect || hit.tooltip != tooltip
            hoveredID = hit.id
            hoveredRect = hit.rect
            tooltip = hit.tooltip
            if changed { onHover?(hit, point) }
            NSCursor.pointingHand.set()
        }

        private func clearHover() {
            guard hoveredID != nil || hoveredRect != nil else { return }
            hoveredID = nil
            hoveredRect = nil
            tooltip = nil
            onHover?(nil, nil)
            NSCursor.arrow.set()
        }
    }
}
