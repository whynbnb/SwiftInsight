import Foundation
import Darwin

/// 选中进程的增强信息：打开文件 / 套接字等
enum ProcessInspector {
    struct DiskCounters: Sendable {
        let start: UInt64
        let uptime: TimeInterval
        let read: UInt64
        let written: UInt64

        func rate(since previous: DiskCounters?) -> ProcessDiskIO {
            guard let previous, start == previous.start, uptime > previous.uptime,
                  read >= previous.read, written >= previous.written else { return .sampling }
            let elapsed = uptime - previous.uptime
            return .rate(read: Double(read - previous.read) / elapsed, written: Double(written - previous.written) / elapsed)
        }
    }

    static func diskCounters(for process: MonitoredProcess) -> DiskCounters? {
        guard let expectedStart = process.startTime else { return nil }
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(process.pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0 else { return nil }
        let uptime = ProcessInfo.processInfo.systemUptime
        var identity = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(process.pid, PROC_PIDTBSDINFO, 0, &identity, size) == size else { return nil }
        let start = Date(timeIntervalSince1970: Double(identity.pbi_start_tvsec) + Double(identity.pbi_start_tvusec) / 1_000_000)
        guard start == expectedStart else { return nil }
        return DiskCounters(start: usage.ri_proc_start_abstime, uptime: uptime,
                            read: usage.ri_diskio_bytesread, written: usage.ri_diskio_byteswritten)
    }

    static func inspect(pid: Int32, processes: [MonitoredProcess]) -> ProcessDetailInfo {
        var info = ProcessDetailInfo()
        if let proc = processes.first(where: { $0.pid == pid }) {
            info.parentName = processes.first(where: { $0.pid == proc.ppid })?.name
        }
        let files = openFiles(for: pid)
        info.openFiles = Array(files.prefix(50))
        info.openFileCount = files.count
        if files.isEmpty {
            info.sampleNote = L("file.note.fail")
        } else {
            info.sampleNote = String(format: L("file.note.count"), files.count)
        }
        return info
    }

    static func openFiles(for pid: Int32) -> [ProcessOpenFile] {
        let listSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard listSize > 0 else { return [] }

        let count = Int(listSize) / MemoryLayout<proc_fdinfo>.stride
        var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: max(count, 1))
        let filled = proc_pidinfo(
            pid,
            PROC_PIDLISTFDS,
            0,
            &buffer,
            Int32(buffer.count * MemoryLayout<proc_fdinfo>.stride)
        )
        guard filled > 0 else { return [] }

        let actual = min(Int(filled) / MemoryLayout<proc_fdinfo>.stride, buffer.count)
        var result: [ProcessOpenFile] = []
        result.reserveCapacity(min(actual, 200))
        // 复用路径缓冲：一次扫描最多 200 个 fd，不必为每个 fd 分配 2KB
        var pathBuffer = [UInt8](repeating: 0, count: 2048)

        for i in 0..<actual {
            let fdInfo = buffer[i]
            let fd = fdInfo.proc_fd
            switch fdInfo.proc_fdtype {
            case PROX_FDTYPE_VNODE:
                if let path = vnodePath(pid: pid, fd: fd, buffer: &pathBuffer) {
                    result.append(ProcessOpenFile(id: fd, fd: fd, path: path, kind: L("file.kind.file")))
                }
            case PROX_FDTYPE_SOCKET:
                result.append(ProcessOpenFile(id: fd, fd: fd, path: "socket", kind: L("file.kind.socket")))
            case PROX_FDTYPE_PIPE:
                result.append(ProcessOpenFile(id: fd, fd: fd, path: "pipe", kind: L("file.kind.pipe")))
            case PROX_FDTYPE_KQUEUE:
                result.append(ProcessOpenFile(id: fd, fd: fd, path: "kqueue", kind: "kqueue"))
            default:
                continue
            }
            if result.count >= 200 { break }
        }
        return result
    }

    private static func vnodePath(pid: Int32, fd: Int32, buffer: inout [UInt8]) -> String? {
        // vnode_fdinfowithpath 布局因 SDK 略有差异，用原始缓冲扫描以 '/' 开头的路径
        guard !buffer.isEmpty else { return nil }
        // 复用缓冲区：先清零，避免上一次更长的路径残留
        buffer.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                memset(base, 0, raw.count)
            }
        }
        let result = buffer.withUnsafeMutableBytes { raw in
            proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, raw.baseAddress, Int32(raw.count))
        }
        guard result > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { buf in
            let start = min(100, max(0, buf.count - 2))
            for i in start..<buf.count {
                if buf[i] == UInt8(ascii: "/") {
                    var end = i
                    while end < buf.count && buf[end] != 0 { end += 1 }
                    if end > i, let s = String(bytes: buf[i..<end], encoding: .utf8), s.hasPrefix("/") {
                        return s
                    }
                }
            }
            return nil
        }
    }
}

// MARK: - libproc

private let PROC_PIDLISTFDS: Int32 = 1
private let PROC_PIDFDVNODEPATHINFO: Int32 = 2

private let PROX_FDTYPE_VNODE: UInt32 = 1
private let PROX_FDTYPE_SOCKET: UInt32 = 2
private let PROX_FDTYPE_KQUEUE: UInt32 = 5
private let PROX_FDTYPE_PIPE: UInt32 = 6

@_silgen_name("proc_pidinfo")
private func proc_pidinfo(_ pid: Int32, _ flavor: Int32, _ arg: UInt64, _ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

@_silgen_name("proc_pidfdinfo")
private func proc_pidfdinfo(_ pid: Int32, _ fd: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

private struct proc_fdinfo {
    var proc_fd: Int32 = 0
    var proc_fdtype: UInt32 = 0
}
