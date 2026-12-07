import Foundation
import Darwin

/// 调用已安装的 root setuid helper，补全普通用户读不到的进程 CPU/内存，
/// 以及 CPU 频率 / 温度（sensors 命令）。
enum PrivilegedMetricsClient {

    static let defaultHelperPath = "/usr/local/libexec/SwiftInsightHelper"

    struct Status: Equatable {
        var installed = false
        var root = false
        var targetedSampling = false
    }

    struct Sample {
        var resident: UInt64
        var virtual: UInt64
        var threads: Int
        var userTime: Double
        var systemTime: Double
        var startTime: Date?
    }

    private struct ProcessResponse: Decodable {
        struct Row: Decodable {
            var pid: Int32
            var resident: UInt64
            var virtual: UInt64
            var threads: Int
            var userNS: UInt64
            var systemNS: UInt64
            var startSec: UInt64?
            var startUsec: UInt64?

            enum CodingKeys: String, CodingKey {
                case pid, resident, virtual, threads
                case userNS = "user_ns", systemNS = "system_ns"
                case startSec = "start_sec", startUsec = "start_usec"
            }
        }

        var processes: [Row]
    }

    struct Sensors: Equatable {
        var cpuFrequencyMHz: Double = 0
        var efficiencyFrequencyMHz: Double = 0
        var performanceFrequencyMHz: Double = 0
        var cpuTemperatureC: Double = 0
        var thermalPressure: String = ""
        var isRoot: Bool = false
    }

    // 由 sensorLock 保护的共享状态（Swift 6 并发检查需显式标注）
    nonisolated(unsafe) private static var cachedSensors = Sensors()
    nonisolated(unsafe) private static var lastSensorSample: TimeInterval = 0
    nonisolated(unsafe) private static var sensorInFlight = false
    /// powermetrics 较慢，后台节流
    private static let sensorInterval: TimeInterval = 3.0
    private static let sensorLock = NSLock()
    private static let sensorQueue = DispatchQueue(label: "com.swiftinsight.sensors", qos: .utility)

    /// 运行时优先用已 setuid 安装路径；包内未提权 Helper 不参与采样
    static var helperURL: URL? {
        if FileManager.default.isExecutableFile(atPath: defaultHelperPath) {
            return URL(fileURLWithPath: defaultHelperPath)
        }
        return nil
    }

    static var isHelperInstalled: Bool {
        FileManager.default.fileExists(atPath: defaultHelperPath)
    }

    static var hasBundledHelper: Bool {
        HelperInstaller.hasBundledHelper
    }

    static func helperStatus() -> Status {
        autoreleasepool {
            guard let url = helperURL else { return Status(installed: isHelperInstalled) }
            guard let data = run(url, arguments: ["status"], timeout: 3),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return Status(installed: true)
            }
            return Status(installed: true, root: obj["root"] as? Bool ?? false,
                          targetedSampling: obj["targeted_sample"] as? Bool ?? false)
        }
    }

    static func sample(pids: [Int32]) -> [Int32: Sample] {
        guard !pids.isEmpty else { return [:] }
        return autoreleasepool {
            // 旧版 Helper 会忽略额外参数，仍返回全量结果，调用方只取缺失项。
            guard let url = helperURL,
                  let data = run(url, arguments: ["sample"] + pids.map(String.init), timeout: 5),
                  let response = try? JSONDecoder().decode(ProcessResponse.self, from: data) else {
                return [:]
            }

            let requested = Set(pids)
            var map: [Int32: Sample] = [:]
            map.reserveCapacity(min(pids.count, response.processes.count))
            for item in response.processes where requested.contains(item.pid) {
                map[item.pid] = Sample(
                    resident: item.resident,
                    virtual: item.virtual,
                    threads: item.threads,
                    userTime: Double(item.userNS) / 1_000_000_000.0,
                    systemTime: Double(item.systemNS) / 1_000_000_000.0,
                    startTime: item.startSec.flatMap { seconds in
                        guard seconds > 0 else { return nil }
                        return Date(timeIntervalSince1970: Double(seconds) + Double(item.startUsec ?? 0) / 1_000_000)
                    }
                )
            }
            return map
        }
    }

    /// 仅读缓存，不阻塞（供主采样路径）
    static func currentSensors() -> Sensors {
        sensorLock.lock()
        defer { sensorLock.unlock() }
        return cachedSensors
    }

    /// 后台刷新频率/温度；不阻塞进程列表采样
    static func refreshSensorsAsync() {
        sensorLock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        if sensorInFlight || (lastSensorSample > 0 && now - lastSensorSample < sensorInterval) {
            sensorLock.unlock()
            return
        }
        sensorInFlight = true
        sensorLock.unlock()

        sensorQueue.async {
            let result = autoreleasepool { sampleSensorsBlocking() }
            sensorLock.lock()
            if result.cpuFrequencyMHz > 0 || result.cpuTemperatureC > 0 || result.isRoot {
                var merged = result
                if merged.cpuFrequencyMHz <= 0 { merged.cpuFrequencyMHz = cachedSensors.cpuFrequencyMHz }
                if merged.efficiencyFrequencyMHz <= 0 { merged.efficiencyFrequencyMHz = cachedSensors.efficiencyFrequencyMHz }
                if merged.performanceFrequencyMHz <= 0 { merged.performanceFrequencyMHz = cachedSensors.performanceFrequencyMHz }
                if merged.cpuTemperatureC <= 0 { merged.cpuTemperatureC = cachedSensors.cpuTemperatureC }
                cachedSensors = merged
            }
            lastSensorSample = ProcessInfo.processInfo.systemUptime
            sensorInFlight = false
            sensorLock.unlock()
        }
    }

    private static func sampleSensorsBlocking() -> Sensors {
        guard let url = helperURL else { return Sensors() }
        guard let data = run(url, arguments: ["sensors"], timeout: 10) else { return Sensors() }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Sensors()
        }
        var s = Sensors()
        s.isRoot = (obj["root"] as? Bool) ?? false
        s.cpuFrequencyMHz = double(obj["cpu_freq_mhz"])
        s.efficiencyFrequencyMHz = double(obj["e_freq_mhz"])
        s.performanceFrequencyMHz = double(obj["p_freq_mhz"])
        s.cpuTemperatureC = double(obj["cpu_temp_c"])
        s.thermalPressure = (obj["thermal_pressure"] as? String) ?? ""
        return s
    }

    static func applySensors(_ sensors: Sensors, to metrics: inout SystemMetrics) {
        if sensors.cpuFrequencyMHz > 0 { metrics.cpuFrequencyMHz = sensors.cpuFrequencyMHz }
        if sensors.efficiencyFrequencyMHz > 0 { metrics.efficiencyFrequencyMHz = sensors.efficiencyFrequencyMHz }
        if sensors.performanceFrequencyMHz > 0 { metrics.performanceFrequencyMHz = sensors.performanceFrequencyMHz }
        if sensors.cpuTemperatureC > 0 { metrics.cpuTemperatureC = sensors.cpuTemperatureC }
    }

    /// 带超时地运行 Helper；Helper / powermetrics 卡住时不能把采样队列一起拖死
    private static func run(
        _ url: URL,
        arguments: [String],
        timeout: TimeInterval = 5
    ) -> Data? {
        autoreleasepool {
            let process = Process()
            process.executableURL = url
            process.arguments = arguments
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice

            // JSON 可能大于管道缓冲；等待 EOF，确保退出前读到的尾部已经写入 box。
            let outHandle = out.fileHandleForReading
            let box = OutputBox()
            let drained = DispatchSemaphore(value: 0)

            outHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    drained.signal()
                } else {
                    box.append(chunk)
                }
            }

            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }

            do {
                try process.run()
            } catch {
                outHandle.readabilityHandler = nil
                return nil
            }

            let deadline = DispatchTime.now() + timeout
            if exited.wait(timeout: deadline) == .timedOut {
                process.terminate()
                if exited.wait(timeout: .now() + 1) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + 1)
                }
                outHandle.readabilityHandler = nil
                try? outHandle.close()
                return nil
            }

            guard drained.wait(timeout: deadline) == .success else {
                outHandle.readabilityHandler = nil
                return nil
            }

            guard process.terminationStatus == 0 else { return nil }
            let data = box.data
            return data.isEmpty ? nil : data
        }
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()

        func append(_ d: Data) {
            lock.lock(); out.append(d); lock.unlock()
        }
        var data: Data {
            lock.lock(); defer { lock.unlock() }
            return out
        }
    }

    private static func double(_ any: Any?) -> Double {
        if let v = any as? Double { return v }
        if let v = any as? Int { return Double(v) }
        if let v = any as? NSNumber { return v.doubleValue }
        return 0
    }
}
