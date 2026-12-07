import Foundation

/// 进程归属分类：核心能力是区分 Apple 第一方与第三方
enum ProcessCategory: String, CaseIterable, Identifiable, Codable {
    case appleSystem   // 系统核心 / 守护进程
    case appleApp      // Apple 第一方应用
    case thirdParty    // 第三方应用
    case unknown

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleSystem: return L("cat.appleSystem")
        case .appleApp:    return L("cat.appleApp")
        case .thirdParty:  return L("cat.thirdParty")
        case .unknown:     return L("cat.unknown")
        }
    }

    var shortName: String {
        switch self {
        case .appleSystem: return L("cat.short.system")
        case .appleApp:    return L("cat.short.apple")
        case .thirdParty:  return L("cat.short.third")
        case .unknown:     return L("cat.unknown")
        }
    }

    var symbolName: String {
        switch self {
        case .appleSystem: return "gearshape.2.fill"
        case .appleApp:    return "apple.logo"
        case .thirdParty:  return "app.badge"
        case .unknown:     return "questionmark.circle"
        }
    }

    var isApple: Bool {
        self == .appleSystem || self == .appleApp
    }
}

/// 侧边栏分类筛选项（含「全部」；不展示「未知」）
enum CategoryFilterItem: String, CaseIterable, Identifiable, Hashable {
    case all
    case appleSystem
    case appleApp
    case thirdParty

    var id: String { rawValue }

    var category: ProcessCategory? {
        switch self {
        case .all: return nil
        case .appleSystem: return .appleSystem
        case .appleApp: return .appleApp
        case .thirdParty: return .thirdParty
        }
    }

    var title: String {
        switch self {
        case .all: return L("cat.all")

        case .appleSystem: return ProcessCategory.appleSystem.displayName
        case .appleApp: return ProcessCategory.appleApp.displayName
        case .thirdParty: return ProcessCategory.thirdParty.displayName
        }
    }

    var symbolName: String {
        switch self {
        case .all: return "list.bullet"
        case .appleSystem: return ProcessCategory.appleSystem.symbolName
        case .appleApp: return ProcessCategory.appleApp.symbolName
        case .thirdParty: return ProcessCategory.thirdParty.symbolName
        }
    }

    static func from(category: ProcessCategory?) -> CategoryFilterItem {
        guard let category else { return .all }
        switch category {
        case .appleSystem: return .appleSystem
        case .appleApp: return .appleApp
        case .thirdParty: return .thirdParty
        case .unknown: return .all
        }
    }
}

/// 进程范围筛选：全部 / 前台 App / 后台进程
enum ProcessScope: String, CaseIterable, Identifiable {
    case all
    case foregroundApps
    case background

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return L("scope.all")
        case .foregroundApps: return L("scope.foreground")
        case .background: return L("scope.background")
        }
    }

    /// 前台 App = 位于 .app 包内的 GUI 进程；其余（守护进程/助手/shell 等）视为后台
    func matches(_ process: MonitoredProcess) -> Bool {
        switch self {
        case .all: return true
        case .foregroundApps: return process.kind == .app
        case .background: return process.kind != .app
        }
    }
}

enum ProcessKind: String, Codable, CaseIterable, Identifiable {
    case app
    case daemon
    case helper
    case kernel
    case shell
    case other

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .app: return L("kind.app")
        case .daemon: return L("kind.daemon")
        case .helper: return L("kind.helper")
        case .kernel: return L("kind.kernel")
        case .shell: return L("kind.shell")
        case .other: return L("kind.other")
        }
    }
}

struct MonitoredProcess: Identifiable, Hashable {
    let pid: Int32
    var id: Int32 { pid }

    var name: String
    var path: String
    var bundleIdentifier: String?
    var category: ProcessCategory
    var kind: ProcessKind

    /// 单核百分比累计（与活动监视器一致，可 >100%）
    var cpuPercent: Double
    /// 物理内存 RSS（字节）
    var memoryBytes: UInt64
    /// 虚拟内存
    var virtualMemoryBytes: UInt64
    /// 线程数
    var threadCount: Int
    /// 用户 / 系统 CPU 时间（秒）
    var userTime: Double
    var systemTime: Double
    /// 父进程 PID
    var ppid: Int32
    /// 用户 ID
    var uid: uid_t
    var username: String
    /// 启动时间
    var startTime: Date?
    /// taskinfo 可读时为 true；权限不足时 CPU/内存显示 N/A
    var cpuAvailable: Bool
    var hasCPUDelta = true
    var memoryAvailable: Bool
    /// 指标是否由 root helper 补全（本地 PROC_PIDTASKINFO 失败后）
    var metricsFromHelper: Bool

    var memoryMB: Double {
        Double(memoryBytes) / 1_048_576.0
    }

    var memoryFormatted: String {
        memoryAvailable
            ? ByteCountFormatter.string(fromByteCount: Int64(memoryBytes), countStyle: .memory)
            : "N/A"
    }

    var cpuFormatted: String {
        cpuAvailable ? String(format: "%.1f%%", cpuPercent) : "N/A"
    }

    /// 悬停提示
    var metricsSourceHint: String? {
        if metricsFromHelper {
            return L("status.helper.hint")
        }
        if !cpuAvailable || !memoryAvailable {
            return L("status.helper.unavailable")
        }
        return nil
    }

    var metricsUnavailableReason: String? {
        if cpuAvailable && memoryAvailable { return nil }
        return metricsSourceHint
    }
}

struct ResourceSummary: Equatable {
    var appleSystemCPU: Double = 0
    var appleAppCPU: Double = 0
    var thirdPartyCPU: Double = 0
    var unknownCPU: Double = 0

    var appleSystemMemory: UInt64 = 0
    var appleAppMemory: UInt64 = 0
    var thirdPartyMemory: UInt64 = 0
    var unknownMemory: UInt64 = 0

    var appleSystemCount: Int = 0
    var appleAppCount: Int = 0
    var thirdPartyCount: Int = 0
    var unknownCount: Int = 0

    var totalCPU: Double {
        appleSystemCPU + appleAppCPU + thirdPartyCPU + unknownCPU
    }

    var totalMemory: UInt64 {
        appleSystemMemory + appleAppMemory + thirdPartyMemory + unknownMemory
    }

    var appleCPU: Double { appleSystemCPU + appleAppCPU }
    var appleMemory: UInt64 { appleSystemMemory + appleAppMemory }
    var appleCount: Int { appleSystemCount + appleAppCount }

    var totalCount: Int {
        appleSystemCount + appleAppCount + thirdPartyCount + unknownCount
    }

    mutating func add(_ process: MonitoredProcess) {
        switch process.category {
        case .appleSystem:
            if process.cpuAvailable { appleSystemCPU += process.cpuPercent }
            if process.memoryAvailable { appleSystemMemory += process.memoryBytes }
            appleSystemCount += 1
        case .appleApp:
            if process.cpuAvailable { appleAppCPU += process.cpuPercent }
            if process.memoryAvailable { appleAppMemory += process.memoryBytes }
            appleAppCount += 1
        case .thirdParty:
            if process.cpuAvailable { thirdPartyCPU += process.cpuPercent }
            if process.memoryAvailable { thirdPartyMemory += process.memoryBytes }
            thirdPartyCount += 1
        case .unknown:
            if process.cpuAvailable { unknownCPU += process.cpuPercent }
            if process.memoryAvailable { unknownMemory += process.memoryBytes }
            unknownCount += 1
        }
    }
}

enum SortColumn: String, CaseIterable, Identifiable {
    case cpu
    case memory
    case name
    case pid
    case threads

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cpu: return L("sort.cpu")
        case .memory: return L("sort.memory")
        case .name: return L("sort.name")
        case .pid: return L("sort.pid")
        case .threads: return L("sort.threads")
        }
    }
}
