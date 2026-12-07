import Foundation

struct SystemMetrics: Equatable {
    var cpuUser: Double = 0
    var cpuSystem: Double = 0
    var cpuIdle: Double = 0
    var cpuNice: Double = 0

    /// 每逻辑核利用率 0–100（顺序：先 E 核再 P 核，若可区分）
    var coreUsages: [Double] = []
    var performanceCoreCount: Int = 0
    var efficiencyCoreCount: Int = 0
    var performanceCoreUsage: Double = 0
    var efficiencyCoreUsage: Double = 0

    /// 当前/活跃频率 MHz（0 = 未知）
    var cpuFrequencyMHz: Double = 0
    var efficiencyFrequencyMHz: Double = 0
    var performanceFrequencyMHz: Double = 0
    /// CPU 封装/Die 温度 °C（0 = 未知）
    var cpuTemperatureC: Double = 0
    /// 系统热状态 0=nominal … 3=critical（ProcessInfo）
    var thermalState: Int = 0

    var physicalMemory: UInt64 = 0
    var usedMemory: UInt64 = 0
    var wiredMemory: UInt64 = 0
    var compressedMemory: UInt64 = 0
    var appMemory: UInt64 = 0
    var cachedFiles: UInt64 = 0
    var freeMemory: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    /// 内存压力 0–100（越高越紧张；对齐 jetsam / 活动监视器）
    var memoryPressure: Double = 0
    /// 内核 `kern.memorystatus_vm_pressure_level`：1=正常 2=警告 4=危急
    var memoryPressureLevel: Int = 1

    var networkInBytesPerSec: Double = 0
    var networkOutBytesPerSec: Double = 0
    var diskReadBytesPerSec: Double?
    var diskWriteBytesPerSec: Double?
    var pageInBytesPerSec: Double = 0
    var pageOutBytesPerSec: Double = 0

    var loadAverage1: Double = 0
    var loadAverage5: Double = 0
    var loadAverage15: Double = 0
    var processorCount: Int = 0

    var cpuUsed: Double { max(0, min(100, cpuUser + cpuSystem + cpuNice)) }
    var memoryUsedPercent: Double {
        guard physicalMemory > 0 else { return 0 }
        return Double(usedMemory) / Double(physicalMemory) * 100
    }
    /// 可用 ≈ 空闲 + 文件缓存（展示用）
    var availableMemory: UInt64 {
        let sum = freeMemory &+ cachedFiles
        return min(sum, physicalMemory)
    }

    var cpuFormatted: String { String(format: "%.0f%%", cpuUsed) }
    var memoryFormatted: String {
        "\(ByteCountFormatter.string(fromByteCount: Int64(usedMemory), countStyle: .memory)) / \(ByteCountFormatter.string(fromByteCount: Int64(physicalMemory), countStyle: .memory))"
    }
    var memoryDetailFormatted: String {
        let app = ByteCountFormatter.string(fromByteCount: Int64(appMemory), countStyle: .memory)
        let wired = ByteCountFormatter.string(fromByteCount: Int64(wiredMemory), countStyle: .memory)
        let comp = ByteCountFormatter.string(fromByteCount: Int64(compressedMemory), countStyle: .memory)
        return String(format: L("metric.mem_detail"), app, wired, comp)
    }
    var swapFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(swapUsed), countStyle: .memory)
    }
    var networkFormatted: String {
        "↓\(Self.rateString(networkInBytesPerSec))  ↑\(Self.rateString(networkOutBytesPerSec))"
    }
    var pageIOFormatted: String {
        "↓\(Self.rateString(pageInBytesPerSec)) ↑\(Self.rateString(pageOutBytesPerSec))"
    }
    var loadFormatted: String {
        String(format: "%.2f  %.2f  %.2f", loadAverage1, loadAverage5, loadAverage15)
    }
    var coreSummaryFormatted: String {
        if performanceCoreCount > 0 || efficiencyCoreCount > 0 {
            return String(format: L("metric.core_summary"), efficiencyCoreUsage, performanceCoreUsage)
        }
        return String(format: L("metric.cores"), processorCount)
    }
    var frequencyFormatted: String? {
        guard cpuFrequencyMHz > 1 else { return nil }
        if cpuFrequencyMHz >= 1000 {
            return String(format: "%.2f GHz", cpuFrequencyMHz / 1000)
        }
        return String(format: "%.0f MHz", cpuFrequencyMHz)
    }
    var temperatureFormatted: String? {
        guard cpuTemperatureC > 1 else { return nil }
        return String(format: "%.0f°", cpuTemperatureC)
    }
    /// 菜单栏/总览：如 "2.2 GHz, 54°"
    var cpuHWFormatted: String {
        let parts = [frequencyFormatted, temperatureFormatted].compactMap { $0 }
        return parts.isEmpty ? "" : parts.joined(separator: ", ")
    }
    var thermalStateLabel: String {
        switch thermalState {
        case 1: return L("thermal.fair")
        case 2: return L("thermal.serious")
        case 3: return L("thermal.critical")
        default: return L("thermal.nominal")
        }
    }
    /// 与活动监视器一致的三档压力文案
    var memoryPressureLabel: String {
        switch memoryPressureLevel {
        case 4: return L("pressure.critical")
        case 2: return L("pressure.warning")
        default: return L("pressure.normal")
        }
    }

    static func rateString(_ bytesPerSec: Double) -> String {
        let n = max(0, bytesPerSec)
        if n < 1024 { return String(format: "%.0f B/s", n) }
        if n < 1024 * 1024 { return String(format: "%.1f KB/s", n / 1024) }
        if n < 1024 * 1024 * 1024 { return String(format: "%.1f MB/s", n / (1024 * 1024)) }
        return String(format: "%.2f GB/s", n / (1024 * 1024 * 1024))
    }
}

struct ProcessRankingItem: Identifiable, Hashable {
    var id: Int32 { process.pid }
    let process: MonitoredProcess
    let metricLabel: String
}

struct CategoryRankings: Equatable {
    var thirdPartyByCPU: [ProcessRankingItem] = []
    var thirdPartyByMemory: [ProcessRankingItem] = []
    var appleSystemByCPU: [ProcessRankingItem] = []
    var appleAppByCPU: [ProcessRankingItem] = []
}

/// 「谁在吃资源」排行标签页
enum RankingTab: String, CaseIterable, Identifiable {
    case thirdCPU
    case thirdMemory
    case systemCPU
    case appleAppCPU

    var id: String { rawValue }

    var title: String {
        switch self {
        case .thirdCPU: return L("rank.third_cpu")
        case .thirdMemory: return L("rank.third_mem")
        case .systemCPU: return L("rank.sys_cpu")
        case .appleAppCPU: return L("rank.app_cpu")
        }
    }

    /// 压缩后的标签文案（指标用符号表示）
    var shortTitle: String {
        switch self {
        case .thirdCPU, .thirdMemory: return L("rank.tab.third")
        case .systemCPU: return L("rank.tab.sys_cpu")
        case .appleAppCPU: return L("rank.tab.app_cpu")
        }
    }

    /// CPU 用 cpu 符号，内存用 memorychip 符号
    var symbolName: String {
        switch self {
        case .thirdCPU, .systemCPU, .appleAppCPU: return "cpu"
        case .thirdMemory: return "memorychip"
        }
    }

    func items(from rankings: CategoryRankings) -> [ProcessRankingItem] {
        switch self {
        case .thirdCPU: return rankings.thirdPartyByCPU
        case .thirdMemory: return rankings.thirdPartyByMemory
        case .systemCPU: return rankings.appleSystemByCPU
        case .appleAppCPU: return rankings.appleAppByCPU
        }
    }
}

struct ProcessOpenFile: Identifiable, Hashable {
    let id: Int32
    let fd: Int32
    let path: String
    let kind: String
}

struct ProcessDetailInfo: Equatable {
    var openFiles: [ProcessOpenFile] = []
    var openFileCount: Int = 0
    var parentName: String?
    var sampleNote: String = ""
    var diskIO = ProcessDiskIO.unavailable
}

enum ProcessDiskIO: Equatable {
    case unavailable
    case sampling
    case rate(read: Double, written: Double)
}
