import Foundation
import Darwin
import Combine

/// 实时采集进程列表与资源占用，并按 Apple / 第三方分类汇总
@MainActor
final class ProcessMonitor: ObservableObject {

    @Published private(set) var processes: [MonitoredProcess] = []
    /// 树形/列表统一展示行
    @Published private(set) var displayRows: [ProcessDisplayRow] = []
    @Published private(set) var resourceMap: ResourceMap?
    @Published private(set) var locatedPID: Int32?
    @Published var locateFailed = false
    private var processToLocate: MonitoredProcess?
    private var pendingLocatedPID: Int32?
    @Published private(set) var summary = ResourceSummary()
    @Published private(set) var systemMetrics = SystemMetrics()
    @Published private(set) var rankings = CategoryRankings()
    /// 菜单栏面板 Top（按独立 displayMode 构建，与主窗口 rankings 分离）
    private(set) var menuBarCPUTops: [ProcessRankingItem] = []
    private(set) var menuBarMemoryTops: [ProcessRankingItem] = []
    private(set) var menuBarResourceMap: ResourceMap?
    private(set) var menuBarMapMetric: ResourceMapMetric = .cpu
    private let menuBarPanelUpdate = PassthroughSubject<Void, Never>()
    var menuBarPanelUpdates: AnyPublisher<Void, Never> { menuBarPanelUpdate.eraseToAnyPublisher() }
    private let menuBarIconUpdate = PassthroughSubject<Void, Never>()
    var menuBarIconUpdates: AnyPublisher<Void, Never> { menuBarIconUpdate.eraseToAnyPublisher() }
    private(set) var menuBarIconMetrics = SystemMetrics()
    private var panelData: (SystemMetrics, ResourceSummary)?
    var menuBarPanelData: (SystemMetrics, ResourceSummary) { panelData ?? (systemMetrics, summary) }
    private var usesMainSampling: Bool { mainWindowVisible && !isRefreshPaused }
    @Published private(set) var selectedDetail = ProcessDetailInfo()
    @Published private(set) var systemHistory: [SystemHistorySample] = []
    @Published private(set) var processHistory: [MetricSample] = []
    @Published private(set) var lastUpdate: Date = .distantPast
    @Published private(set) var isRunning = false
    /// 按住 Control 时为 true：仅暂停主窗口自动刷新（菜单栏常驻采样不受影响）
    @Published private(set) var isRefreshPaused = false
    /// 工具栏「锁定数据」按钮：与 Control 暂停相互独立
    @Published private(set) var isManualLock = false
    private var isControlPaused = false
    /// 主窗口：完整进程列表（仅主窗口可见时）
    @Published var refreshInterval: TimeInterval = 2.0 {
        didSet {
            UserDefaults.standard.set(refreshInterval, forKey: Self.mainIntervalKey)
            restartMainTimer()
        }
    }
    /// 菜单栏图标：仅整机 CPU/内存（主窗口关闭且面板未开时）
    @Published var menuBarIconInterval: TimeInterval = 3.0 {
        didSet {
            UserDefaults.standard.set(menuBarIconInterval, forKey: Self.iconIntervalKey)
            restartIconTimer()
        }
    }
    /// 菜单栏面板：含 Top 排名（仅面板展开时）
    @Published var menuBarPanelInterval: TimeInterval = 2.0 {
        didSet {
            UserDefaults.standard.set(menuBarPanelInterval, forKey: Self.panelIntervalKey)
            restartPanelTimer()
        }
    }
    /// 兼容旧设置键；映射到图标间隔
    var menuBarRefreshInterval: TimeInterval {
        get { menuBarIconInterval }
        set { menuBarIconInterval = newValue }
    }
    /// 主窗口是否可见（由 MainWindowCoordinator 同步）
    @Published private(set) var mainWindowVisible = false
    /// 菜单栏面板是否展开
    @Published private(set) var menuBarPanelVisible = false

    @Published var sortColumn: SortColumn = .cpu {
        didSet { persistViewState(); recomputeDisplayed() }
    }
    @Published var sortAscending = false {
        didSet { persistViewState(); recomputeDisplayed() }
    }
    @Published var filterText = "" {
        didSet { recomputeDisplayed() }
    }
    @Published var categoryFilter: ProcessCategory? = nil {
        didSet { persistViewState(); recomputeDisplayed() }
    }
    /// 范围筛选：全部 / 前台 App / 后台进程
    @Published var processScope: ProcessScope = .all {
        didSet { persistViewState(); recomputeDisplayed() }
    }
    /// 自定义分组筛选（与分类筛选互斥；nil = 不使用分组）
    @Published var groupFilterID: UUID? = nil {
        didSet { persistViewState(); recomputeDisplayed() }
    }
    /// 各自定义分组当前命中的进程数（侧栏展示用）
    @Published private(set) var groupCounts: [UUID: Int] = [:]
    /// 列表 / 应用聚合 / 按应用 / PPID 父子树
    @Published var displayMode: ListDisplayMode = .tree {
        didSet { persistViewState(); recomputeDisplayed() }
    }
    @Published var resourceMapMetric: ResourceMapMetric = .cpu {
        didSet { persistViewState(); recomputeDisplayed() }
    }
    /// 历史窗口
    @Published var historyWindow: HistoryWindow = .twoMinutes {
        didSet { publishHistory() }
    }
    /// 展开的聚合/父子节点 key
    @Published private(set) var expandedGroups: Set<String> = []
    /// 当前选中 PID（用于详情增强与历史曲线）
    @Published var inspectedPID: Int32? = nil {
        didSet {
            if inspectedPID != oldValue {
                diskBaseline = nil
                selectedDetail = ProcessDetailInfo()
                detailScanGeneration &+= 1
            }
            lastDetailScanUptime = 0
            refreshInspectedDetail(force: true)
            publishHistory()
        }
    }

    @Published private(set) var helperStatus = PrivilegedMetricsClient.Status()
    private var helperStatusRequest = 0

    private var mainTimer: Timer?
    private var iconTimer: Timer?
    private var panelTimer: Timer?
    private var previousCPU: [Int32: ProcessSampler.CPUBaseline] = [:]
    private var classificationCache: [Int32: ProcessSampler.Classification] = [:]
    private var usernameCache: [uid_t: String] = [:]
    private var isSampling = false
    private var samplingGeneration = 0
    private var lastDetailScanUptime: TimeInterval = 0
    private var diskBaseline: ProcessInspector.DiskCounters?
    /// 打开文件扫描是重活：同一时间只允许一个扫描，且丢弃过期结果
    private var detailScanInFlight = false
    private var detailScanGeneration = 0
    private var detailScanPending = false
    private var lastIconCPUBucket = -1
    private var lastIconMemBucket = -1
    /// 最近一次含进程的采样（面板 Top 重建用，不对外发布）
    private var lastProcessSample: [MonitoredProcess] = []
    private var isDisplayRecomputePending = false
    private var displayGeneration = 0
    @Published private var groupMemberships: [UUID: Set<Int32>] = [:]
    private let detailScanInterval: TimeInterval = 5.0
    private let sampleQueue = DispatchQueue(label: "com.swiftinsight.process-sample", qos: .utility)
    private let displayQueue = DispatchQueue(label: "com.swiftinsight.process-display", qos: .userInitiated)
    private let historyStore = MetricsHistoryStore()
    let anomalies = AnomalyCaptureStore()
    @Published var requestedAnomaly: UUID?
    let watches = ResourceWatchStore()
    @Published var requestedWatch: String?
    let comparison = ResourceSnapshotStore()
    private var watchTimer: Timer?
    private var watchTargetsCancellable: AnyCancellable?
    private var lastWatchSample: TimeInterval?
    private var anomalyDetector = AnomalyDetector()
    private var anomalyLeadUp = AnomalyLeadUp()
    private var activeAnomaly: AnomalyCapture?
    private var anomalyTimer: Timer?
    private var lastAnomalySample: TimeInterval?
    private var lastAnomalyCheckpoint: TimeInterval?
    private var anomalyPreference: AnyCancellable?
    private var mapPreference: AnyCancellable?
    private var groupStoreCancellable: AnyCancellable?
    private var savedRulesCancellable: AnyCancellable?

    private static let mainIntervalKey = "mainRefreshInterval"
    private static let iconIntervalKey = "menuBarIconInterval"
    private static let panelIntervalKey = "menuBarPanelInterval"
    private static let legacyMenuBarIntervalKey = "menuBarRefreshInterval"
    private static let viewCategoryKey = "viewCategoryFilter"
    private static let viewScopeKey = "viewProcessScope"
    private static let viewModeKey = "viewDisplayMode"
    private static let viewMapMetricKey = "viewResourceMapMetric"
    private static let viewSortKey = "viewSortColumn"
    private static let viewSortAscendingKey = "viewSortAscending"
    private static let viewGroupKey = "viewGroupFilter"

    /// 状态栏文案
    var statusText: String {
        if !isRunning {
            return L("status.stopped")
        }
        if mainWindowVisible {
            if isManualLock {
                return L("status.locked")
            }
            if isRefreshPaused {
                return L("status.paused")
            }
            return String(format: L("status.live"), Int(refreshInterval))
        }
        if menuBarPanelVisible {
            return String(format: L("status.panel_live"), Int(menuBarPanelInterval))
        }
        return String(format: L("status.icon_live"), Int(menuBarIconInterval))
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        // 先恢复间隔（isRunning 仍为 false，didSet 不会真正启表）
        if let saved = UserDefaults.standard.object(forKey: Self.mainIntervalKey) as? Double,
           [1.0, 2.0, 5.0, 10.0].contains(saved) {
            refreshInterval = saved
        }
        if let saved = UserDefaults.standard.object(forKey: Self.iconIntervalKey) as? Double,
           [2.0, 3.0, 5.0, 10.0].contains(saved) {
            menuBarIconInterval = saved
        } else if let legacy = UserDefaults.standard.object(forKey: Self.legacyMenuBarIntervalKey) as? Double,
                  [2.0, 3.0, 5.0, 10.0].contains(legacy) {
            menuBarIconInterval = legacy
        }
        if let saved = UserDefaults.standard.object(forKey: Self.panelIntervalKey) as? Double,
           [1.0, 2.0, 3.0, 5.0].contains(saved) {
            menuBarPanelInterval = saved
        }
        restoreViewStateIfNeeded()
        bindGroupStore()
        bindAnomalyPreference()
        bindResourceMapPreference()
        bindWatchTargets()
        isRunning = true
        // 未知分类已从 UI 移除；若仍挂着旧筛选会看起来像「没数据」
        if categoryFilter == .unknown {
            categoryFilter = nil
        }
        isRefreshPaused = false
        mainWindowVisible = !MainWindowCoordinator.visibleMainWindows().isEmpty
        refreshHelperStatus()
        // 预热系统指标基线，避免首帧 CPU 无差分
        sampleQueue.async {
            autoreleasepool {
                _ = SystemMetricsCollector.sample()
            }
        }
        // 启动时先采一帧
        if mainWindowVisible {
            refreshFull()
        } else {
            refreshIconMetrics()
        }
        restartTimers()
    }

    func refreshHelperStatus() {
        helperStatusRequest &+= 1
        let request = helperStatusRequest
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = PrivilegedMetricsClient.helperStatus()
            DispatchQueue.main.async {
                guard let self, self.helperStatusRequest == request else { return }
                self.helperStatus = status
            }
        }
    }

    // MARK: - Custom groups

    /// 分组定义变化（增删改）后重建命中计数与列表
    private func bindGroupStore() {
        if groupStoreCancellable == nil {
            groupStoreCancellable = ProcessGroupStore.shared.$groups
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] groups in
                    guard let self else { return }
                    // 分组被删除或被隐藏时，退出分组筛选
                    if let id = self.groupFilterID,
                       groups.first(where: { $0.id == id })?.isHidden != false {
                        self.groupFilterID = nil
                    }
                    self.refreshGroupMemberships()
                    self.recomputeDisplayed()
                }
        }
        if savedRulesCancellable == nil {
            // 规则库内容变化 → 所有引用处实时生效
            savedRulesCancellable = ProcessGroupStore.shared.$savedRules
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.refreshGroupMemberships()
                    self.recomputeDisplayed()
                }
        }
        refreshGroupMemberships()
    }

    /// 选择自定义分组（nil = 取消）；与内置分类互斥。隐藏分组不可被选中
    func selectGroup(_ id: UUID?) {
        if let id, ProcessGroupStore.shared.group(with: id)?.isHidden == true {
            return
        }
        if id != nil {
            categoryFilter = nil
            // 分组已经界定了成员范围，避免旧的范围筛选把组内进程藏起来
            if processScope != .all { processScope = .all }
        }
        groupFilterID = id
    }

    /// 选择内置分类（nil = 全部）；选择分类会退出分组筛选。隐藏在侧栏的分类不可被选中
    func selectCategory(_ category: ProcessCategory?) {
        if let category,
           AppPreferences.shared.isCategoryHidden(CategoryFilterItem.from(category: category)) {
            return
        }
        if category != nil { groupFilterID = nil }
        categoryFilter = category
    }

    private struct GroupDefinitions: Equatable, Sendable {
        let groups: [ProcessFilterGroup]
        let savedRules: [UUID: SavedGroupRule]

        func memberships(for processes: [MonitoredProcess]) -> [UUID: Set<Int32>] {
            guard !processes.isEmpty, !groups.isEmpty else { return [:] }
            return ProcessGroupMatcher.groupMemberships(groups: groups, processes: processes, savedRules: savedRules)
        }
    }

    private var groupDefinitions: GroupDefinitions {
        let store = ProcessGroupStore.shared
        return GroupDefinitions(groups: store.groups, savedRules: store.savedRulesByID)
    }

    private func refreshGroupMemberships() {
        applyGroupMemberships(groupDefinitions.memberships(for: processes))
    }

    /// 侧栏计数、列表和资源汇总共用当前快照的分组成员。
    private func applyGroupMemberships(_ memberships: [UUID: Set<Int32>]) {
        if memberships != groupMemberships { groupMemberships = memberships }
        let counts = memberships.mapValues(\.count)
        if counts != groupCounts { groupCounts = counts }
    }

    func memberPIDs(in groupID: UUID) -> Set<Int32> {
        groupMemberships[groupID] ?? []
    }

    // MARK: - View state persistence

    /// 记住分类 / 前后台筛选 / 视图 / 排序（可在设置中关闭）
    private func persistViewState() {
        guard AppPreferences.shared.rememberViewState else { return }
        let d = UserDefaults.standard
        d.set(categoryFilter?.rawValue, forKey: Self.viewCategoryKey)
        d.set(processScope.rawValue, forKey: Self.viewScopeKey)
        d.set(displayMode.rawValue, forKey: Self.viewModeKey)
        d.set(resourceMapMetric.rawValue, forKey: Self.viewMapMetricKey)
        d.set(sortColumn.rawValue, forKey: Self.viewSortKey)
        d.set(sortAscending, forKey: Self.viewSortAscendingKey)
        d.set(groupFilterID?.uuidString, forKey: Self.viewGroupKey)
    }

    private func restoreViewStateIfNeeded() {
        guard AppPreferences.shared.rememberViewState else { return }
        let d = UserDefaults.standard
        // 先全部读出再赋值：didSet 会回写，避免读取被中途覆盖
        let catRaw = d.string(forKey: Self.viewCategoryKey)
        let scopeRaw = d.string(forKey: Self.viewScopeKey)
        let modeRaw = d.string(forKey: Self.viewModeKey)
        let mapMetricRaw = d.string(forKey: Self.viewMapMetricKey)
        let sortRaw = d.string(forKey: Self.viewSortKey)
        let hasAscending = d.object(forKey: Self.viewSortAscendingKey) != nil
        let ascending = d.bool(forKey: Self.viewSortAscendingKey)
        let groupRaw = d.string(forKey: Self.viewGroupKey)

        if let catRaw, catRaw != ProcessCategory.unknown.rawValue,
           let category = ProcessCategory(rawValue: catRaw),
           !AppPreferences.shared.isCategoryHidden(CategoryFilterItem.from(category: category)) {
            categoryFilter = category
        }
        if let scopeRaw, let scope = ProcessScope(rawValue: scopeRaw) {
            processScope = scope
        }
        if let modeRaw, let mode = ListDisplayMode(rawValue: modeRaw) {
            displayMode = mode
        }
        if let mapMetricRaw, let metric = ResourceMapMetric(rawValue: mapMetricRaw) {
            resourceMapMetric = metric
        }
        if let sortRaw, let column = SortColumn(rawValue: sortRaw) {
            sortColumn = column
        }
        if hasAscending {
            sortAscending = ascending
        }
        if let groupRaw, let id = UUID(uuidString: groupRaw),
           let group = ProcessGroupStore.shared.groups.first(where: { $0.id == id }),
           !group.isHidden {
            // 分组筛选优先：清除内置分类，避免两者叠加导致组内进程被藏起来
            groupFilterID = id
            categoryFilter = nil
        }
    }

    func stop() {
        isRunning = false
        comparison.complete(nil)
        watchTimer?.invalidate()
        watchTimer = nil
        watches.resetAlertStates()
        finishAnomaly()
        anomalyDetector = AnomalyDetector()
        anomalyLeadUp = AnomalyLeadUp()
        samplingGeneration &+= 1
        mainTimer?.invalidate()
        mainTimer = nil
        iconTimer?.invalidate()
        iconTimer = nil
        panelTimer?.invalidate()
        panelTimer = nil
    }

    /// Control 键：仅影响主窗口自动刷新
    func setControlPaused(_ paused: Bool) {
        guard isControlPaused != paused else { return }
        isControlPaused = paused
        updatePauseState()
    }

    /// 工具栏「锁定数据」：暂停/恢复主窗口自动刷新
    func toggleManualLock() {
        isManualLock.toggle()
        updatePauseState()
    }

    private func updatePauseState() {
        let paused = isManualLock || isControlPaused
        guard isRefreshPaused != paused else { return }
        isRefreshPaused = paused
        restartTimers()
        if isRunning, mainWindowVisible { refresh() }
    }

    /// 主窗口显示时挂载 Control 暂停监听（由 App 注入）
    var onMainWindowVisibilityChange: ((Bool) -> Void)?

    /// 主窗口显示/隐藏时由协调器调用
    func setMainWindowVisible(_ visible: Bool) {
        guard mainWindowVisible != visible else { return }
        mainWindowVisible = visible
        if !visible {
            // 关闭主窗口后解除锁定，下次打开默认恢复实时刷新
            isManualLock = false
            isControlPaused = false
            updatePauseState()
        }
        onMainWindowVisibilityChange?(visible)
        restartTimers()
        guard isRunning else { return }
        if visible {
            if !isRefreshPaused {
                refreshFull()
            }
        } else {
            // 主窗口关闭后不再保留进程级数据（面板只需 summary / Top）
            releaseHeavySampleData()
            if menuBarPanelVisible {
                refreshPanel()
            } else {
                refreshIconMetrics()
            }
        }
    }

    /// 菜单栏面板展开/收起：切换图标轨 ↔ 面板轨
    func setMenuBarPanelVisible(_ visible: Bool) {
        guard menuBarPanelVisible != visible else { return }
        menuBarPanelVisible = visible
        if !visible {
            panelData = nil
            menuBarResourceMap = nil
        }
        restartIconTimer()
        restartPanelTimer()
        restartWatchTimer()
        guard isRunning else { return }
        if visible {
            // 主窗口已在采全量时直接用现成 rankings；否则立刻面板采样
            if !usesMainSampling {
                refreshPanel()
            }
        } else if !mainWindowVisible {
            // 退回图标轨：丢掉进程快照，降低常驻内存
            releaseHeavySampleData()
        }
    }

    /// 仅图标常驻时释放进程级数据
    private func releaseHeavySampleData() {
        displayGeneration &+= 1
        processToLocate = nil
        pendingLocatedPID = nil
        locatedPID = nil
        locateFailed = false
        if !processes.isEmpty { processes = [] }
        if !displayRows.isEmpty { displayRows = [] }
        if resourceMap != nil { resourceMap = nil }
        if !rankings.thirdPartyByCPU.isEmpty
            || !rankings.thirdPartyByMemory.isEmpty
            || !rankings.appleSystemByCPU.isEmpty
            || !rankings.appleAppByCPU.isEmpty {
            rankings = CategoryRankings()
        }
        if !menuBarCPUTops.isEmpty { menuBarCPUTops = [] }
        if !menuBarMemoryTops.isEmpty { menuBarMemoryTops = [] }
        menuBarResourceMap = nil
        panelData = nil
        lastProcessSample = []
        summary = ResourceSummary()
        if !groupMemberships.isEmpty { groupMemberships = [:] }
        if !groupCounts.isEmpty { groupCounts = [:] }
        previousCPU = [:]
        classificationCache = [:]
        usernameCache = [:]
        historyStore.reset()
        ProcessClassifier.purgeIconCache()
        if !systemHistory.isEmpty { systemHistory = [] }
        if !processHistory.isEmpty { processHistory = [] }
        if inspectedPID != nil {
            inspectedPID = nil
            selectedDetail = ProcessDetailInfo()
        }
    }

    func setMenuBarMapMetric(_ metric: ResourceMapMetric) {
        guard menuBarMapMetric != metric else { return }
        menuBarMapMetric = metric
        rebuildMenuBarContent()
        if menuBarPanelVisible { menuBarPanelUpdate.send() }
    }

    /// 设置变更后复用最近一次快照。
    func rebuildMenuBarContent() {
        guard menuBarPanelVisible else { return }
        let mode = AppPreferences.shared.menuBarDisplayMode
        if mode == .resourceMap {
            menuBarCPUTops = []
            menuBarMemoryTops = []
            let sample = lastProcessSample
            menuBarResourceMap = sample.isEmpty ? nil : ResourceMap(
                metric: menuBarMapMetric, processes: sample,
                groupKeys: ResourceMap.groupKeys(for: sample), includesHierarchy: false,
                expandsRemainder: AppPreferences.shared.expandResourceMapRemainder
            )
        } else {
            menuBarResourceMap = nil
            let tops = Self.buildMenuBarTops(from: lastProcessSample, mode: mode,
                                            limit: AppPreferences.shared.menuBarTopCount)
            menuBarCPUTops = tops.cpu
            menuBarMemoryTops = tops.memory
        }
    }

    private func restartTimers() {
        restartMainTimer()
        restartIconTimer()
        restartPanelTimer()
        restartWatchTimer()
    }

    private func restartMainTimer() {
        mainTimer?.invalidate()
        mainTimer = nil
        guard isRunning, usesMainSampling else { return }
        mainTimer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isRunning, self.usesMainSampling else { return }
                self.refreshFull()
            }
        }
        if let mainTimer {
            RunLoop.main.add(mainTimer, forMode: .common)
        }
    }

    /// 主窗口不采样且面板关闭时，图标仍实时更新。
    private func restartIconTimer() {
        iconTimer?.invalidate()
        iconTimer = nil
        guard isRunning, !usesMainSampling, !menuBarPanelVisible else { return }
        iconTimer = Timer.scheduledTimer(withTimeInterval: menuBarIconInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isRunning, !self.usesMainSampling, !self.menuBarPanelVisible else { return }
                self.refreshIconMetrics()
            }
        }
        if let iconTimer {
            RunLoop.main.add(iconTimer, forMode: .common)
        }
    }

    /// 主窗口采样时复用全量结果；主窗口暂停后由面板独立采样。
    private func restartPanelTimer() {
        panelTimer?.invalidate()
        panelTimer = nil
        guard isRunning, menuBarPanelVisible, !usesMainSampling else { return }
        panelTimer = Timer.scheduledTimer(withTimeInterval: menuBarPanelInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isRunning, self.menuBarPanelVisible, !self.usesMainSampling else { return }
                self.refreshPanel()
            }
        }
        if let panelTimer {
            RunLoop.main.add(panelTimer, forMode: .common)
        }
    }

    // MARK: - Filtering / Sorting

    func toggleSort(_ column: SortColumn) {
        if sortColumn == column {
            sortAscending.toggle()
        } else {
            sortColumn = column
            sortAscending = (column == .name || column == .pid)
        }
    }

    func toggleExpanded(_ groupKey: String) {
        if expandedGroups.contains(groupKey) {
            expandedGroups.remove(groupKey)
        } else {
            expandedGroups.insert(groupKey)
        }
        recomputeDisplayed()
    }

    func setExpanded(_ groupKey: String, _ expanded: Bool) {
        if expanded {
            expandedGroups.insert(groupKey)
        } else {
            expandedGroups.remove(groupKey)
        }
        recomputeDisplayed()
    }

    /// 合并同一轮的请求；后台忙时只保留最新的快照和视图状态。
    private func recomputeDisplayed() {
        displayGeneration &+= 1
        guard mainWindowVisible, !isDisplayRecomputePending else { return }
        isDisplayRecomputePending = true
        Task { @MainActor [weak self] in
            self?.startDisplayRecompute()
        }
    }

    private struct DisplayRequest: Sendable {
        let processes: [MonitoredProcess]
        let categoryFilter: ProcessCategory?
        let processScope: ProcessScope
        let filterText: String
        let memberPIDs: Set<Int32>?
        let mode: ListDisplayMode
        let mapMetric: ResourceMapMetric
        let expandsRemainder: Bool
        let sortColumn: SortColumn
        let sortAscending: Bool
        let expandedGroups: Set<String>
    }

    private enum DisplayResult: Sendable {
        case table([ProcessDisplayRow])
        case map(ResourceMap)
    }

    private func startDisplayRecompute() {
        guard mainWindowVisible else {
            isDisplayRecomputePending = false
            return
        }
        let generation = displayGeneration
        let group = ProcessGroupStore.shared.group(with: groupFilterID)
        let request = DisplayRequest(
            processes: processes,
            categoryFilter: categoryFilter,
            processScope: processScope,
            filterText: filterText,
            memberPIDs: group.map { memberPIDs(in: $0.id) },
            mode: displayMode,
            mapMetric: resourceMapMetric,
            expandsRemainder: AppPreferences.shared.expandResourceMapRemainder,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            expandedGroups: expandedGroups
        )
        displayQueue.async { [weak self] in
            let result = autoreleasepool { Self.buildDisplay(for: request) }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.displayGeneration != generation {
                    self.startDisplayRecompute()
                    return
                }
                self.isDisplayRecomputePending = false
                switch result {
                case .table(let rows):
                    if self.resourceMap != nil { self.resourceMap = nil }
                    self.displayRows = rows
                case .map(let map):
                    if !self.displayRows.isEmpty { self.displayRows = [] }
                    self.resourceMap = map
                }
                if let pid = self.pendingLocatedPID {
                    self.pendingLocatedPID = nil
                    self.locatedPID = pid
                }
            }
        }
    }

    private nonisolated static func buildDisplay(for request: DisplayRequest) -> DisplayResult {
        // 按应用聚合时忽略前后台范围筛选，避免同应用的 helper 被拆散
        let outermostApp = request.mode == .application || request.mode == .resourceMap
        let effectiveScope: ProcessScope = request.mode == .application ? .all : request.processScope
        let mapGroupKeys = request.mode == .resourceMap ? ResourceMap.groupKeys(for: request.processes) : nil
        var filtered = filterProcesses(
            processes: request.processes,
            categoryFilter: request.categoryFilter,
            processScope: effectiveScope,
            filterText: request.filterText,
            outermostApp: outermostApp,
            mapGroupKeys: mapGroupKeys
        )
        // 自定义分组：在分类/范围/搜索之上再筛一层
        if let pids = request.memberPIDs {
            filtered = filtered.filter { pids.contains($0.pid) }
        }

        switch request.mode {
        case .flat:
            let sorted = sortProcesses(filtered, column: request.sortColumn, ascending: request.sortAscending)
            return .table(sorted.map { p in
                let key = "pid:\(p.pid)"
                return ProcessDisplayRow(
                    id: key,
                    process: p,
                    depth: 0,
                    hasChildren: false,
                    isExpanded: false,
                    memberCount: 1,
                    isGroupRoot: false,
                    groupKey: key
                )
            })
        case .tree, .application:
            let forest = ProcessAggregator.buildForest(from: filtered, outermostApp: outermostApp)
            return .table(ProcessAggregator.flatten(
                forest,
                expanded: request.expandedGroups,
                sortColumn: request.sortColumn,
                sortAscending: request.sortAscending
            ))
        case .parentTree:
            let forest = ProcessParentTree.buildForest(from: filtered)
            return .table(ProcessParentTree.flatten(
                forest,
                expanded: request.expandedGroups,
                sortColumn: request.sortColumn,
                sortAscending: request.sortAscending,
                rollupWhenCollapsed: false
            ))
        case .resourceMap:
            return .map(ResourceMap(
                metric: request.mapMetric, processes: filtered, groupKeys: mapGroupKeys ?? [:],
                expandsRemainder: request.expandsRemainder
            ))
        }
    }

    /// 展开键含 PID；进程退出后剔除，防止 Set 无限增长
    private func pruneExpandedGroups() {
        guard !expandedGroups.isEmpty else { return }
        let livePIDs = Set(processes.map(\.pid))
        let pruned = expandedGroups.filter { key in
            guard let pid = Self.pidFromExpandKey(key) else { return false }
            return livePIDs.contains(pid)
        }
        if pruned.count != expandedGroups.count {
            expandedGroups = pruned
        }
    }

    private static func pidFromExpandKey(_ key: String) -> Int32? {
        if let hash = key.lastIndex(of: "#") {
            return Int32(key[key.index(after: hash)...])
        }
        if let colon = key.lastIndex(of: ":") {
            return Int32(key[key.index(after: colon)...])
        }
        return nil
    }

    private nonisolated static func filterProcesses(
        processes: [MonitoredProcess],
        categoryFilter: ProcessCategory?,
        processScope: ProcessScope,
        filterText: String,
        outermostApp: Bool = false,
        mapGroupKeys: [Int32: String]? = nil
    ) -> [MonitoredProcess] {
        var list = processes

        if let cat = categoryFilter {
            list = list.filter { $0.category == cat }
        }

        if processScope != .all {
            list = list.filter { processScope.matches($0) }
        }

        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            // 搜索命中时保留同组相关进程（通过名称族 / app 路径）
            let matched = (mapGroupKeys == nil ? list : processes).filter {
                $0.name.lowercased().contains(q)
                    || $0.path.lowercased().contains(q)
                    || ($0.bundleIdentifier?.lowercased().contains(q) ?? false)
                    || String($0.pid).contains(q)
                    || $0.username.lowercased().contains(q)
            }
            if matched.isEmpty {
                list = []
            } else if let mapGroupKeys {
                let keys = Set(matched.compactMap { mapGroupKeys[$0.pid] })
                list = list.filter { mapGroupKeys[$0.pid].map(keys.contains) ?? false }
            } else {
                // 先构建一次索引；之前每次 map 都重新构建整张表，搜索时会非常慢
                let byPID = Dictionary(
                    processes.map { ($0.pid, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                let keys = Set(matched.map {
                    ProcessAggregator.groupKey(for: $0, all: byPID, outermostApp: outermostApp)
                })
                list = list.filter {
                    keys.contains(ProcessAggregator.groupKey(for: $0, all: byPID, outermostApp: outermostApp))
                }
            }
        }
        return list
    }

    private nonisolated static func sortProcesses(_ list: [MonitoredProcess], column: SortColumn, ascending: Bool) -> [MonitoredProcess] {
        // 相等时按 PID 稳定排序，且不要用 !result 表示降序：
        // 相等元素不能同时「小于」彼此，否则违反 sorted(by:) 的严格弱序要求。
        list.sorted { a, b in
            switch column {
            case .cpu:
                if a.cpuPercent == b.cpuPercent { return a.pid < b.pid }
                return ascending ? a.cpuPercent < b.cpuPercent : a.cpuPercent > b.cpuPercent
            case .memory:
                if a.memoryBytes == b.memoryBytes { return a.pid < b.pid }
                return ascending ? a.memoryBytes < b.memoryBytes : a.memoryBytes > b.memoryBytes
            case .name:
                let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
                if cmp == .orderedSame { return a.pid < b.pid }
                return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
            case .pid:
                return ascending ? a.pid < b.pid : a.pid > b.pid
            case .threads:
                if a.threadCount == b.threadCount { return a.pid < b.pid }
                return ascending ? a.threadCount < b.threadCount : a.threadCount > b.threadCount
            }
        }
    }

    // MARK: - Kill / Sample

    /// 发送信号前重新读取内核身份，锁定或过期的列表不能用来确认 PID。
    func terminate(_ target: MonitoredProcess, force: Bool = false) {
        guard ProcessSampler.isCurrentProcess(target) else { return }
        let sig = force ? SIGKILL : SIGTERM
        guard kill(target.pid, sig) == 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refresh()
        }
    }

    // MARK: - Core refresh（三轨：图标 / 面板 / 主窗口）

    /// 「其他低占用项」展开方式变化后，用现有快照重建地图（不重新采样）。
    private func bindResourceMapPreference() {
        guard mapPreference == nil else { return }
        mapPreference = AppPreferences.shared.$expandResourceMapRemainder
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                self.recomputeDisplayed()
                if self.menuBarPanelVisible {
                    self.rebuildMenuBarContent()
                    self.menuBarPanelUpdate.send()
                }
            }
    }

    private func bindAnomalyPreference() {
        guard anomalyPreference == nil else { return }
        if AppPreferences.shared.anomalyCaptureEnabled { AnomalyCaptureStore.requestNotifications() }
        anomalyPreference = AppPreferences.shared.$anomalyCaptureEnabled.dropFirst().removeDuplicates()
            .sink { [weak self] enabled in
                if enabled {
                    AnomalyCaptureStore.requestNotifications()
                } else {
                    self?.finishAnomaly()
                    self?.anomalyDetector = AnomalyDetector()
                    self?.anomalyLeadUp = AnomalyLeadUp()
                }
            }
    }

    private func observeAnomaly(_ snapshot: ProcessSampler.Snapshot) -> Bool {
        guard AppPreferences.shared.anomalyCaptureEnabled else { return false }
        anomalyLeadUp.record(timestamp: snapshot.timestamp, uptime: snapshot.uptime, metrics: snapshot.systemMetrics)
        if activeAnomaly != nil, let end = anomalyDetector.captureUntil, snapshot.uptime >= end { finishAnomaly() }
        let triggers = anomalyDetector.observe(snapshot.systemMetrics, at: snapshot.uptime)
        guard !triggers.isEmpty else { return false }

        let capture = AnomalyCapture(startedAt: snapshot.timestamp, triggers: triggers,
                                     leadUp: anomalyLeadUp.samples(before: snapshot.timestamp))
        activeAnomaly = capture
        anomalies.save(capture)
        AnomalyCaptureStore.notify(capture)
        let timer = Timer(timeInterval: AnomalyDetector.sampleInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refreshAnomaly() }
        }
        anomalyTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    private func refreshAnomaly() {
        guard activeAnomaly != nil, isRunning, AppPreferences.shared.anomalyCaptureEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let end = anomalyDetector.captureUntil, now >= end {
            // Allow the sample already started inside the capture window to finish.
            if !isSampling { finishAnomaly() }
            return
        }
        guard shouldSampleAnomaly(at: now) else { return }
        if usesMainSampling {
            refreshFull()
        } else if menuBarPanelVisible {
            refreshPanel()
        } else {
            beginSample(kind: .backgroundProcesses)
        }
    }

    private func shouldSampleAnomaly(at uptime: TimeInterval) -> Bool {
        guard AppPreferences.shared.anomalyCaptureEnabled, activeAnomaly != nil,
              let end = anomalyDetector.captureUntil, uptime < end else { return false }
        return uptime - (lastAnomalySample ?? -.infinity) >= AnomalyDetector.sampleInterval - 0.1
    }

    private func finishAnomaly() {
        anomalyTimer?.invalidate()
        anomalyTimer = nil
        if let capture = activeAnomaly { anomalies.save(capture) }
        activeAnomaly = nil
        lastAnomalySample = nil
        lastAnomalyCheckpoint = nil
        clearBackgroundProcessCachesIfIdle()
    }

    private func bindWatchTargets() {
        guard watchTargetsCancellable == nil else { return }
        watchTargetsCancellable = watches.$targets.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            self.lastWatchSample = nil
            self.restartWatchTimer()
            self.clearBackgroundProcessCachesIfIdle()
            self.refreshWatches()
        }
    }

    private func restartWatchTimer() {
        watchTimer?.invalidate()
        watchTimer = nil
        guard isRunning, !watches.targets.isEmpty else { return }
        let timer = Timer(timeInterval: ResourceWatchStore.interval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refreshWatches() }
        }
        watchTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func watchSampleIsDue(at uptime: TimeInterval) -> Bool {
        !watches.targets.isEmpty && uptime - (lastWatchSample ?? -.infinity) >= ResourceWatchStore.interval - 0.15
    }

    private func refreshWatches() {
        guard watchSampleIsDue(at: ProcessInfo.processInfo.systemUptime) else { return }
        if mainWindowVisible, !isRefreshPaused, refreshInterval <= ResourceWatchStore.interval { return }
        if !usesMainSampling, menuBarPanelVisible { return }
        beginSample(kind: .backgroundProcesses)
    }

    private func clearBackgroundProcessCachesIfIdle() {
        guard !mainWindowVisible, !menuBarPanelVisible, activeAnomaly == nil, watches.targets.isEmpty else { return }
        previousCPU = [:]
        classificationCache = [:]
        usernameCache = [:]
    }

    /// 工具栏 / 快捷键：按当前可见轨道刷新
    func refresh() {
        if usesMainSampling {
            refreshFull()
        } else if menuBarPanelVisible {
            refreshPanel()
        } else {
            refreshIconMetrics()
        }
    }

    /// 主窗口：全量进程 + 排名 + 历史 + 详情
    func refreshFull() {
        beginSample(kind: .full)
    }

    func captureComparisonSnapshot(_ slot: ResourceSnapshotStore.Slot) {
        guard comparison.pending == nil, isRunning else { return }
        comparison.request(slot)
        guard comparison.pending != nil else { return }
        refreshComparisonSnapshot()
    }

    private func refreshComparisonSnapshot() {
        if mainWindowVisible, !isRefreshPaused {
            refreshFull()
        } else {
            beginSample(kind: .comparison)
        }
    }

    func locateProcess(_ process: MonitoredProcess) {
        processToLocate = process
        pendingLocatedPID = nil
        locatedPID = nil
        locateFailed = false
        filterText = ""
        selectCategory(nil)
        selectGroup(nil)
        processScope = .all
        displayMode = .flat
        if isManualLock { toggleManualLock() }
        if usesMainSampling { refreshFull() }
    }

    func consumeLocatedPID() {
        locatedPID = nil
    }

    /// 菜单栏图标：仅整机 CPU/内存（不枚举进程）
    func refreshIconMetrics() {
        beginSample(kind: .icon)
    }

    /// 菜单栏面板：整机 + Top 排名（不刷主窗口列表/历史/详情）
    func refreshPanel() {
        beginSample(kind: .panel)
    }

    private enum SampleKind {
        /// 仅整机指标（状态栏图标）
        case icon
        /// 整机 + 进程排名（点击弹出的面板）
        case panel
        /// 主窗口全量
        case full
        /// 异常窗口期或关注列表需要进程快照；不发布主窗口或菜单栏面板数据
        case backgroundProcesses
        /// 手动比较拍照（主窗口锁定时不改变现有列表）
        case comparison
    }

    private func beginSample(kind: SampleKind) {
        // Helper 自带超时；上一轮真正结束前不把下一轮排进采样队列。
        guard isRunning, !isSampling else { return }
        isSampling = true

        let previousCPU = self.previousCPU
        let classificationCache = self.classificationCache
        let usernameCache = self.usernameCache
        let generation = samplingGeneration
        let uptime = ProcessInfo.processInfo.systemUptime
        // 面板轨：不调 helper sample（spawn+JSON 贵）；仅主窗口用特权补全
        let useHelper = kind == .full || kind == .comparison
        let captureID = kind != .icon && shouldSampleAnomaly(at: uptime)
            ? activeAnomaly?.id : nil
        let watchTargets = kind != .icon && watchSampleIsDue(at: uptime) ? watches.targets : []
        let comparisonSlot = kind == .full || kind == .comparison ? comparison.pending : nil
        let needsGroups = kind == .full || comparisonSlot != nil || captureID != nil || watchTargets.contains { $0.kind == .group }
        let sampledGroups = needsGroups ? groupDefinitions : nil
        guard kind != .backgroundProcesses || captureID != nil || !watchTargets.isEmpty else {
            isSampling = false
            return
        }

        sampleQueue.async { [weak self] in
            let snapshot: ProcessSampler.Snapshot = autoreleasepool {
                if kind == .icon {
                    return ProcessSampler.collectMetricsOnly()
                }
                let fullMetrics = kind == .full || kind == .panel
                let sensors = fullMetrics ? PrivilegedMetricsClient.currentSensors() : .init()
                if fullMetrics { PrivilegedMetricsClient.refreshSensorsAsync() }
                return ProcessSampler.collect(
                    previousCPU: previousCPU,
                    classificationCache: classificationCache,
                    usernameCache: usernameCache,
                    useHelper: useHelper,
                    sensors: sensors,
                    metricsMode: fullMetrics ? .full : .icon
                )
            }
            let memberships = autoreleasepool { sampledGroups?.memberships(for: snapshot.processes) }
            let watchValues = autoreleasepool {
                guard !watchTargets.isEmpty, !snapshot.processes.isEmpty else { return [String: ResourceUsage]() }
                return ResourceWatchTarget.values(for: watchTargets, processes: snapshot.processes, memberships: memberships ?? [:])
            }
            let breakdown: ResourceSnapshot? = autoreleasepool {
                guard captureID != nil || comparisonSlot != nil,
                      let memberships, let sampledGroups, !snapshot.processes.isEmpty else { return nil }
                return ResourceSnapshot(
                    timestamp: snapshot.timestamp,
                    applications: ResourceBreakdown.applications(in: snapshot.processes),
                    groups: ResourceBreakdown.groups(in: snapshot.processes, definitions: sampledGroups.groups, memberships: memberships)
                        .filter { $0.usage.processCount > 0 }
                )
            }
            let frame: AnomalyCapture.Frame? = autoreleasepool {
                guard captureID != nil, let breakdown else { return nil }
                return AnomalyCapture.Frame(
                    timestamp: snapshot.timestamp,
                    metrics: snapshot.systemMetrics,
                    apps: breakdown.applications,
                    groups: breakdown.groups
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                var triggered = false
                defer {
                    self.isSampling = false
                    if self.usesMainSampling, self.processToLocate != nil, kind != .full {
                        self.refreshFull()
                    } else if self.comparison.pending != nil {
                        self.refreshComparisonSnapshot()
                    } else if triggered {
                        self.refreshAnomaly()
                    }
                }
                guard self.isRunning, self.samplingGeneration == generation else { return }
                if let comparisonSlot, comparisonSlot == self.comparison.pending {
                    self.comparison.complete(breakdown)
                }
                if !watchValues.isEmpty, self.watches.targets == watchTargets,
                   sampledGroups == nil || sampledGroups == self.groupDefinitions {
                    self.lastWatchSample = snapshot.uptime
                    self.watches.record(watchValues, at: snapshot.timestamp, uptime: snapshot.uptime)
                }
                if let captureID, var capture = self.activeAnomaly, capture.id == captureID, let frame,
                   AppPreferences.shared.anomalyCaptureEnabled {
                    self.lastAnomalySample = snapshot.uptime
                    capture.frames.append(frame)
                    self.activeAnomaly = capture
                    if snapshot.uptime - (self.lastAnomalyCheckpoint ?? -.infinity) >= 6 {
                        self.anomalies.save(capture)
                        self.lastAnomalyCheckpoint = snapshot.uptime
                    } else {
                        self.anomalies.publish(capture)
                    }
                }
                triggered = self.observeAnomaly(snapshot)
                let iconChanged = self.updateMenuBarIcon(from: snapshot.systemMetrics)
                switch kind {
                case .icon:
                    if iconChanged, !self.mainWindowVisible, !self.menuBarPanelVisible {
                        self.systemMetrics = snapshot.systemMetrics
                    }
                case .panel:
                    self.applyPanelSnapshot(snapshot)
                case .full:
                    if self.usesMainSampling {
                        self.applyFullSnapshot(snapshot, sampledGroups: sampledGroups, memberships: memberships)
                    } else if self.menuBarPanelVisible {
                        self.applyPanelSnapshot(snapshot)
                    }
                case .backgroundProcesses:
                    guard self.activeAnomaly != nil || !self.watches.targets.isEmpty else { return }
                    self.previousCPU = snapshot.previousCPU
                    self.classificationCache = snapshot.classificationCache
                    self.usernameCache = snapshot.usernameCache
                case .comparison:
                    break
                }
            }
        }
    }

    @discardableResult
    private func updateMenuBarIcon(from metrics: SystemMetrics) -> Bool {
        let cpu = Int(metrics.cpuUsed.rounded())
        let mem = Int(metrics.memoryUsedPercent.rounded())
        if cpu == lastIconCPUBucket, mem == lastIconMemBucket { return false }
        lastIconCPUBucket = cpu
        lastIconMemBucket = mem
        menuBarIconMetrics = metrics
        menuBarIconUpdate.send()
        return true
    }

    /// 面板轨：系统指标 + 菜单栏 Top（不写 processes，避免隐藏主窗口列表重绘）
    private func applyPanelSnapshot(_ snapshot: ProcessSampler.Snapshot) {
        // 面板在采样期间已关闭：丢弃，避免重新写回已释放的数据
        guard menuBarPanelVisible else { return }
        previousCPU = snapshot.previousCPU
        classificationCache = snapshot.classificationCache
        let liveUIDs = Set(snapshot.processes.map(\.uid))
        usernameCache = snapshot.usernameCache.filter { liveUIDs.contains($0.key) }
        panelData = (snapshot.systemMetrics, snapshot.summary)
        lastProcessSample = snapshot.processes
        rebuildMenuBarContent()
        menuBarPanelUpdate.send()
        // 进程差分缓存留在 previousCPU；不发布完整 processes / 主窗口 rankings
    }

    /// 主窗口全量
    private func applyFullSnapshot(
        _ snapshot: ProcessSampler.Snapshot,
        sampledGroups: GroupDefinitions?,
        memberships: [UUID: Set<Int32>]?
    ) {
        // 采样期间主窗口已关闭：丢弃结果，避免把刚释放的进程快照又写回来
        guard mainWindowVisible else { return }
        previousCPU = snapshot.previousCPU
        classificationCache = snapshot.classificationCache
        let liveUIDs = Set(snapshot.processes.map(\.uid))
        usernameCache = snapshot.usernameCache.filter { liveUIDs.contains($0.key) }
        lastUpdate = snapshot.timestamp
        summary = snapshot.summary
        processes = snapshot.processes
        if let target = processToLocate {
            processToLocate = nil
            pendingLocatedPID = processes.first {
                $0.pid == target.pid && $0.startTime == target.startTime && $0.path == target.path
            }?.pid
            locateFailed = pendingLocatedPID == nil
        }
        systemMetrics = snapshot.systemMetrics
        rankings = Self.buildRankings(from: snapshot.processes)
        lastProcessSample = snapshot.processes
        // 面板未展开时无需维护菜单栏 Top；打开面板时会用最近快照即时重建
        if menuBarPanelVisible {
            panelData = (snapshot.systemMetrics, snapshot.summary)
            rebuildMenuBarContent()
            menuBarPanelUpdate.send()
        }

        historyStore.record(
            system: snapshot.systemMetrics,
            summary: snapshot.summary,
            processes: snapshot.processes,
            watchedPID: inspectedPID
        )
        publishHistory()

        // 编辑可能发生在采样期间，用最新规则重算，避免旧结果覆盖编辑后的分组。
        if let memberships, sampledGroups == groupDefinitions {
            applyGroupMemberships(memberships)
        } else {
            refreshGroupMemberships()
        }
        pruneExpandedGroups()
        recomputeDisplayed()
        refreshInspectedDetail(force: false)
    }

    private func publishHistory() {
        systemHistory = historyStore.systemHistory(window: historyWindow)
        if let pid = inspectedPID {
            processHistory = historyStore.processHistory(pid: pid, window: historyWindow)
        } else {
            processHistory = []
        }
    }

    private func refreshInspectedDetail(force: Bool) {
        guard let pid = inspectedPID else {
            selectedDetail = ProcessDetailInfo()
            lastDetailScanUptime = 0
            detailScanGeneration &+= 1
            detailScanPending = false
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !force, lastDetailScanUptime > 0, now - lastDetailScanUptime < detailScanInterval {
            return
        }
        // 上一次扫描还没结束就不再叠一个新的：5 秒一轮时容易越积越多
        if detailScanInFlight {
            if force { detailScanPending = true }
            return
        }
        lastDetailScanUptime = now
        detailScanInFlight = true
        detailScanGeneration &+= 1
        let generation = detailScanGeneration
        // 打开文件扫描较重；用独立队列，避免堵住进程采样
        let all = processes
        let target = all.first { $0.pid == pid }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let detail = autoreleasepool {
                ProcessInspector.inspect(pid: pid, processes: all)
            }
            let diskCounters = target.flatMap(ProcessInspector.diskCounters(for:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.detailScanInFlight = false
                let isCurrent = self.inspectedPID == pid && self.detailScanGeneration == generation
                if isCurrent {
                    var detail = detail
                    if self.processes.first(where: { $0.pid == pid })?.startTime == target?.startTime {
                        detail.diskIO = diskCounters?.rate(since: self.diskBaseline) ?? .unavailable
                        self.diskBaseline = diskCounters
                    } else {
                        self.diskBaseline = nil
                    }
                    self.selectedDetail = detail
                }
                // 扫描期间用户又触发了强制刷新：补一次最新结果
                if self.detailScanPending {
                    self.detailScanPending = false
                    if self.inspectedPID != nil {
                        self.refreshInspectedDetail(force: true)
                    }
                }
            }
        }
    }

    private static func buildRankings(from processes: [MonitoredProcess], limit: Int = 15) -> CategoryRankings {
        // 单次遍历分桶 + partial sort，避免 4 次全量 sort
        var third: [MonitoredProcess] = []
        var appleSys: [MonitoredProcess] = []
        var appleApp: [MonitoredProcess] = []
        third.reserveCapacity(processes.count / 2)
        for p in processes {
            switch p.category {
            case .thirdParty: third.append(p)
            case .appleSystem: appleSys.append(p)
            case .appleApp: appleApp.append(p)
            case .unknown: break
            }
        }

        func top(_ list: [MonitoredProcess], by key: (MonitoredProcess) -> Double, label: (MonitoredProcess) -> String) -> [ProcessRankingItem] {
            guard !list.isEmpty else { return [] }
            let ranked = list.sorted { key($0) > key($1) }
            var out: [ProcessRankingItem] = []
            out.reserveCapacity(min(limit, ranked.count))
            for p in ranked.prefix(limit) {
                let k = key(p)
                if k > 0.01 || p.memoryBytes > 1_048_576 {
                    out.append(ProcessRankingItem(process: p, metricLabel: label(p)))
                }
            }
            return out
        }

        return CategoryRankings(
            thirdPartyByCPU: top(third, by: { $0.cpuAvailable ? $0.cpuPercent : -1 }) {
                $0.cpuAvailable ? String(format: "%.1f%%", $0.cpuPercent) : "N/A"
            },
            thirdPartyByMemory: top(third, by: { $0.memoryAvailable ? Double($0.memoryBytes) : -1 }) {
                $0.memoryFormatted
            },
            appleSystemByCPU: top(appleSys, by: { $0.cpuAvailable ? $0.cpuPercent : -1 }) {
                $0.cpuAvailable ? String(format: "%.1f%%", $0.cpuPercent) : "N/A"
            },
            appleAppByCPU: top(appleApp, by: { $0.cpuAvailable ? $0.cpuPercent : -1 }) {
                $0.cpuAvailable ? String(format: "%.1f%%", $0.cpuPercent) : "N/A"
            }
        )
    }

    /// 菜单栏 Top：列表=单进程；聚合=应用组汇总；父子=PPID 根汇总
    private static func buildMenuBarTops(
        from processes: [MonitoredProcess],
        mode: ListDisplayMode,
        limit: Int
    ) -> (cpu: [ProcessRankingItem], memory: [ProcessRankingItem]) {
        let candidates: [MonitoredProcess]
        switch mode {
        case .flat, .resourceMap:
            candidates = processes
        case .tree:
            candidates = ProcessAggregator.buildForest(from: processes).map(\.aggregatedProcess)
        case .application:
            candidates = ProcessAggregator.buildForest(from: processes, outermostApp: true).map(\.aggregatedProcess)
        case .parentTree:
            candidates = ProcessParentTree.buildForest(from: processes).map { node in
                var p = node.process
                if node.memberCount > 1 {
                    p.cpuPercent = node.totalCPU
                    p.memoryBytes = node.totalMemory
                    p.threadCount = node.totalThreads
                    p.cpuAvailable = true
                    p.memoryAvailable = true
                }
                return p
            }
        }

        func top(by key: (MonitoredProcess) -> Double, label: (MonitoredProcess) -> String) -> [ProcessRankingItem] {
            candidates
                .sorted { key($0) > key($1) }
                .prefix(limit)
                .filter { key($0) > 0.01 || $0.memoryBytes > 1_048_576 }
                .map { ProcessRankingItem(process: $0, metricLabel: label($0)) }
        }

        return (
            cpu: top(by: { $0.cpuAvailable ? $0.cpuPercent : -1 }) {
                $0.cpuAvailable ? String(format: "%.1f%%", $0.cpuPercent) : "N/A"
            },
            memory: top(by: { $0.memoryAvailable ? Double($0.memoryBytes) : -1 }) {
                $0.memoryFormatted
            }
        )
    }
}

// MARK: - Background sampler

private enum ProcessSampler {
    struct CPUBaseline {
        let userTime: Double
        let systemTime: Double
        let wall: TimeInterval
        let startTime: Date?
    }

    struct Classification {
        let path: String
        let name: String
        let category: ProcessCategory
        let kind: ProcessKind
        let bundleID: String?
    }

    struct Snapshot {
        var processes: [MonitoredProcess]
        var summary: ResourceSummary
        var previousCPU: [Int32: CPUBaseline]
        var classificationCache: [Int32: Classification]
        var usernameCache: [uid_t: String]
        var systemMetrics: SystemMetrics
        var timestamp: Date
        var uptime: TimeInterval
    }

    /// 仅整机指标（菜单栏图标常驻路径，不枚举进程）
    static func collectMetricsOnly(
        sensors: PrivilegedMetricsClient.Sensors = .init()
    ) -> Snapshot {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        // 图标轨：极简 sample（无 per-core/net/disk）；sensors 一般为空
        var systemMetrics = SystemMetricsCollector.sampleIcon()
        PrivilegedMetricsClient.applySensors(sensors, to: &systemMetrics)
        return Snapshot(
            processes: [],
            summary: ResourceSummary(),
            previousCPU: [:],
            classificationCache: [:],
            usernameCache: [:],
            systemMetrics: systemMetrics,
            timestamp: now,
            uptime: uptime
        )
    }

    static func collect(
        previousCPU: [Int32: CPUBaseline],
        classificationCache: [Int32: Classification],
        usernameCache: [uid_t: String],
        useHelper: Bool = false,
        sensors: PrivilegedMetricsClient.Sensors = .init(),
        metricsMode: SystemMetricsCollector.SampleMode = .full
    ) -> Snapshot {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        var systemMetrics = SystemMetricsCollector.sample(mode: metricsMode)
        PrivilegedMetricsClient.applySensors(sensors, to: &systemMetrics)

        let identities = processIdentities()
        guard !identities.isEmpty else {
            return Snapshot(
                processes: [],
                summary: ResourceSummary(),
                previousCPU: previousCPU,
                classificationCache: classificationCache,
                usernameCache: usernameCache,
                systemMetrics: systemMetrics,
                timestamp: now,
                uptime: uptime
            )
        }

        var result: [MonitoredProcess] = []
        result.reserveCapacity(identities.count)
        var missingPIDs: [Int32] = []
        var newClassCache: [Int32: Classification] = [:]
        newClassCache.reserveCapacity(identities.count)
        var newUserCache = usernameCache
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var task = proc_taskallinfo()
        let taskSize = Int32(MemoryLayout<proc_taskallinfo>.stride)
        let localWall = ProcessInfo.processInfo.systemUptime

        for identity in identities {
            let pid = identity.pid
            guard newClassCache[pid] == nil else { continue }
            let localMetrics = proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &task, taskSize) == taskSize
            if localMetrics, let startTime = identity.startTime, bsdStartTime(task.pbsd) != startTime {
                // 批量枚举后 PID 已被复用，下轮再采新进程。
                continue
            }
            let cached = classificationCache[pid]
            let path = processPath(pid: pid, cachedPath: cached?.path, buffer: &pathBuffer)
            let classification: Classification
            if let cached, !path.isEmpty, cached.path == path {
                classification = cached
            } else {
                let fallbackName = path.isEmpty ? (bsdIdentity(for: pid)?.name ?? identity.name) : identity.name
                let name = processName(path: path, fallback: fallbackName.isEmpty ? "(\(pid))" : fallbackName)
                if let cached, cached.path == path, cached.name == name {
                    classification = cached
                } else {
                    let bundleID = ProcessClassifier.bundleIdentifier(forPath: path)
                    let (category, kind) = ProcessClassifier.classify(path: path, name: name, bundleID: bundleID)
                    classification = Classification(path: path, name: name, category: category, kind: kind, bundleID: bundleID)
                }
            }
            newClassCache[pid] = classification

            if useHelper, !localMetrics {
                missingPIDs.append(pid)
            }

            let metrics = task.ptinfo
            let process = MonitoredProcess(
                pid: pid,
                name: classification.name,
                path: classification.path,
                bundleIdentifier: classification.bundleID,
                category: classification.category,
                kind: classification.kind,
                cpuPercent: 0,
                memoryBytes: localMetrics ? metrics.pti_resident_size : 0,
                virtualMemoryBytes: localMetrics ? metrics.pti_virtual_size : 0,
                threadCount: localMetrics ? Int(metrics.pti_threadnum) : 0,
                userTime: localMetrics ? Double(metrics.pti_total_user) / 1_000_000_000 : 0,
                systemTime: localMetrics ? Double(metrics.pti_total_system) / 1_000_000_000 : 0,
                ppid: identity.ppid,
                uid: identity.uid,
                username: username(for: identity.uid, cache: &newUserCache),
                startTime: identity.startTime,
                cpuAvailable: localMetrics,
                hasCPUDelta: false,
                memoryAvailable: localMetrics,
                metricsFromHelper: false
            )
            result.append(process)
        }

        let helperWall = ProcessInfo.processInfo.systemUptime
        let privileged = PrivilegedMetricsClient.sample(pids: missingPIDs)
        var threadBuffer = [UInt64](repeating: 0, count: 1024)
        var newPrev: [Int32: CPUBaseline] = [:]
        newPrev.reserveCapacity(result.count)
        var newSummary = ResourceSummary()
        for index in result.indices {
            var process = result[index]
            if !process.cpuAvailable, let sample = privileged[process.pid],
               sample.startTime == nil || sample.startTime == process.startTime {
                process.memoryBytes = sample.resident
                process.virtualMemoryBytes = sample.virtual
                process.threadCount = max(1, sample.threads)
                process.userTime = sample.userTime
                process.systemTime = sample.systemTime
                process.cpuAvailable = true
                process.memoryAvailable = true
                process.metricsFromHelper = true
            }
            if process.threadCount <= 0 {
                process.threadCount = listThreadCount(for: process.pid, buffer: &threadBuffer)
            }
            if process.cpuAvailable {
                let wall = process.metricsFromHelper ? helperWall : localWall
                if let previous = previousCPU[process.pid], previous.startTime == process.startTime,
                   process.userTime >= previous.userTime, process.systemTime >= previous.systemTime,
                   wall > previous.wall {
                    let elapsedCPU = (process.userTime - previous.userTime) + (process.systemTime - previous.systemTime)
                    process.cpuPercent = elapsedCPU / (wall - previous.wall) * 100
                    process.hasCPUDelta = true
                }
                newPrev[process.pid] = CPUBaseline(
                    userTime: process.userTime, systemTime: process.systemTime, wall: wall, startTime: process.startTime
                )
            }
            result[index] = process
            newSummary.add(process)
        }

        return Snapshot(
            processes: result,
            summary: newSummary,
            previousCPU: newPrev,
            classificationCache: newClassCache,
            usernameCache: newUserCache,
            systemMetrics: systemMetrics,
            timestamp: now,
            uptime: uptime
        )
    }

    private struct ProcessIdentity {
        var pid: Int32
        var ppid: Int32
        var uid: uid_t
        var name: String
        var startTime: Date?
    }

    private static func processIdentities() -> [ProcessIdentity] {
        // 一次取出所有进程的 PID、PPID、UID 与启动时间，代替逐 PID 读取 BSD 信息。
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        var bytes = 0
        if sysctl(&mib, 3, nil, &bytes, nil, 0) == 0, bytes >= stride {
            var capacity = bytes / stride + 32
            // 两次查询之间可能有新进程，缓冲不足时扩容重试。
            for _ in 0..<3 {
                bytes = capacity * stride
                var error: Int32 = 0
                let entries = [kinfo_proc](unsafeUninitializedCapacity: capacity) { buffer, count in
                    if sysctl(&mib, 3, buffer.baseAddress, &bytes, nil, 0) == 0 {
                        count = bytes / stride
                    } else {
                        error = errno
                        count = 0
                    }
                }
                if error == 0, !entries.isEmpty {
                    return entries.lazy.filter { $0.kp_proc.p_pid > 0 }.map(identity(from:))
                }
                guard error == ENOMEM else { break }
                capacity *= 2
            }
        }

        // 批量接口不可用时，保留逐进程查询路径。
        var capacity = max(256, Int(proc_listallpids(nil, 0)))
        while capacity <= Int(Int32.max) / MemoryLayout<Int32>.stride {
            var pids = [Int32](repeating: 0, count: capacity)
            let count = proc_listallpids(&pids, Int32(capacity * MemoryLayout<Int32>.stride))
            guard count > 0 else { return [] }
            if count < capacity {
                return pids.prefix(Int(count)).compactMap { pid in
                    guard pid > 0 else { return nil }
                    let bsd = bsdIdentity(for: pid)
                    if bsd?.startTime != nil { return bsd }
                    return kinfoIdentity(for: pid) ?? bsd
                }
            }
            capacity *= 2
        }
        return []
    }

    private static func identity(from info: kinfo_proc) -> ProcessIdentity {
        let start = info.kp_proc.p_starttime
        return ProcessIdentity(
            pid: info.kp_proc.p_pid,
            ppid: info.kp_eproc.e_ppid,
            uid: info.kp_eproc.e_ucred.cr_uid,
            name: cString(from: info.kp_proc.p_comm),
            startTime: start.tv_sec > 0 ? Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000) : nil
        )
    }

    private static func bsdIdentity(for pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            let name = cString(from: info.pbi_name)
            return ProcessIdentity(
                pid: pid,
                ppid: Int32(info.pbi_ppid),
                uid: info.pbi_uid,
                name: name.isEmpty ? cString(from: info.pbi_comm) : name,
                startTime: bsdStartTime(info)
            )
        }
        var short = proc_bsdshortinfo()
        let shortSize = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &short, shortSize) == shortSize else { return nil }
        return ProcessIdentity(
            pid: pid, ppid: Int32(short.pbsi_ppid), uid: short.pbsi_uid,
            name: cString(from: short.pbsi_comm), startTime: nil
        )
    }

    private static func bsdStartTime(_ info: proc_bsdinfo) -> Date? {
        guard info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    /// 通过线程 ID 列表估算线程数（taskinfo 不可用时的回退）
    private static func listThreadCount(for pid: Int32, buffer: inout [UInt64]) -> Int {
        let size = Int32(buffer.count * MemoryLayout<UInt64>.stride)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, &buffer, size)
        return max(1, Int(bytes) / MemoryLayout<UInt64>.stride)
    }

    private static func cString<T>(from value: T) -> String {
        withUnsafeBytes(of: value) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func kinfoIdentity(for pid: Int32) -> ProcessIdentity? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        let stride = MemoryLayout<kinfo_proc>.stride
        var bytes = stride
        guard sysctl(&mib, 4, &info, &bytes, nil, 0) == 0, bytes == stride else { return nil }
        return identity(from: info)
    }

    static func isCurrentProcess(_ target: MonitoredProcess) -> Bool {
        guard target.pid > 0, let start = target.startTime else { return false }
        if !target.path.isEmpty {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard processPath(pid: target.pid, cachedPath: target.path, buffer: &buffer) == target.path else {
                return false
            }
        }
        guard let current = kinfoIdentity(for: target.pid) ?? bsdIdentity(for: target.pid) else { return false }
        return current.pid == target.pid && current.startTime == start
    }

    private static func processPath(pid: Int32, cachedPath: String?, buffer: inout [CChar]) -> String {
        let ret = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard ret > 0 else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return "" }
            let bytes = UnsafeRawBufferPointer(start: base, count: min(Int(ret), ptr.count))
            // 每轮核对真实路径（同 PID 也可能 exec）；稳定进程直接复用已有字符串。
            if let cachedPath, cachedPath.utf8.withContiguousStorageIfAvailable({ cached in
                cached.count == bytes.count && memcmp(cached.baseAddress, base, bytes.count) == 0
            }) == true {
                return cachedPath
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func processName(path: String, fallback: String) -> String {
        if !path.isEmpty {
            // 避免每个进程创建 URL 对象：直接取最后一个 "/" 之后的部分
            if let slash = path.lastIndex(of: "/") {
                let base = path[path.index(after: slash)...]
                if !base.isEmpty { return String(base) }
            } else {
                return path
            }
        }
        if !fallback.isEmpty { return fallback }
        return "unknown"
    }

    private static func username(for uid: uid_t, cache: inout [uid_t: String]) -> String {
        if let cached = cache[uid] { return cached }

        // 后台采样线程必须用可重入 API；getpwuid 有静态缓冲，并发时会串名/错名
        var pwd = passwd()
        var buffer = [CChar](repeating: 0, count: 16_384)
        var result: UnsafeMutablePointer<passwd>?
        let status = getpwuid_r(uid, &pwd, &buffer, buffer.count, &result)

        let name: String
        if status == 0, result != nil, let cName = pwd.pw_name {
            let resolved = String(cString: cName)
            name = resolved.isEmpty ? "\(uid)" : resolved
        } else if uid == 0 {
            name = "root"
        } else if uid == getuid() {
            let login = NSUserName()
            name = login.isEmpty ? "\(uid)" : login
        } else {
            name = "\(uid)"
        }

        cache[uid] = name
        return name
    }
}
