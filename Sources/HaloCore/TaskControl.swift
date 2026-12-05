import Foundation
import Darwin

@_silgen_name("proc_pidinfo")
private func c_proc_pidinfo(
    _ pid: Int32,
    _ flavor: Int32,
    _ arg: UInt64,
    _ buffer: UnsafeMutableRawPointer?,
    _ buffersize: Int32
) -> Int32

@_silgen_name("proc_listallpids")
private func c_proc_listallpids(
    _ buffer: UnsafeMutableRawPointer?,
    _ buffersize: Int32
) -> Int32

/// 内核级零开销进程活跃度与目录写入监控（同时支持单进程与进程组 CPU 采样）
public enum ProcessActivityMonitor {
    private static let timebaseRatio: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(max(1, info.numer)), UInt64(max(1, info.denom)))
    }()

    /// 读取单个进程累计用户态 + 内核态 CPU 时间（换算为标准纳秒，兼容 Intel 与 Apple Silicon）
    public static func cpuTimeNanos(forPID pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let ret = c_proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard ret == size else { return nil }
        let rawTicks = info.pti_total_user &+ info.pti_total_system
        return (rawTicks / timebaseRatio.denom) &* timebaseRatio.numer
    }

    /// 累加指定进程组（pgid 含全部子孙进程，如 oosplash + soffice.bin）及额外指定 PID 列表的 CPU 总时间（纳秒）
    public static func combinedCPUTimeNanos(pgid: pid_t, extraPIDs: [pid_t] = []) -> UInt64 {
        var pids = Set<pid_t>(extraPIDs.filter { $0 > 0 })
        if pgid > 0 {
            pids.insert(pgid)
            let countHint = c_proc_listallpids(nil, 0)
            if countHint > 0 {
                let capacity = Int(countHint) + 64
                var buffer = [pid_t](repeating: 0, count: capacity)
                let byteSize = Int32(capacity * MemoryLayout<pid_t>.size)
                let actual = c_proc_listallpids(&buffer, byteSize)
                if actual > 0 {
                    let n = min(capacity, Int(actual))
                    for i in 0..<n {
                        let p = buffer[i]
                        if p > 0 && getpgid(p) == pgid {
                            pids.insert(p)
                        }
                    }
                }
            }
        }
        var sum: UInt64 = 0
        for p in pids {
            if let t = cpuTimeNanos(forPID: p) {
                sum &+= t
            }
        }
        return sum
    }

    /// 统计临时工作目录内全部文件的当前总字节数（用于检测转换输出文件是否在持续增长）
    public static func directoryTotalBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               vals.isRegularFile == true,
               let sz = vals.fileSize {
                total += Int64(sz)
            }
        }
        return total
    }
}

/// 静默无进展检测纯状态机（可独立单元测试）
public enum StallVerdict: Equatable {
    case active
    case idle(seconds: TimeInterval)
    case stalled
    case hardTimeout
}

public struct StallDetector {
    public let stallTimeoutSeconds: TimeInterval
    public let hardTimeoutSeconds: TimeInterval
    public let activeCPUThresholdMs: Double

    public private(set) var idleSeconds: TimeInterval = 0

    public init(
        stallTimeoutSeconds: TimeInterval = 45.0,
        hardTimeoutSeconds: TimeInterval = 1800.0,
        activeCPUThresholdMs: Double = 40.0
    ) {
        self.stallTimeoutSeconds = stallTimeoutSeconds
        self.hardTimeoutSeconds = hardTimeoutSeconds
        self.activeCPUThresholdMs = activeCPUThresholdMs
    }

    public mutating func evaluate(
        sampleInterval: TimeInterval,
        cpuDeltaMs: Double,
        outputBytesDelta: Int64,
        totalElapsedSeconds: TimeInterval
    ) -> StallVerdict {
        if totalElapsedSeconds >= hardTimeoutSeconds {
            return .hardTimeout
        }
        if cpuDeltaMs >= activeCPUThresholdMs || outputBytesDelta > 0 {
            idleSeconds = 0
            return .active
        }
        idleSeconds += sampleInterval
        if idleSeconds >= stallTimeoutSeconds {
            return .stalled
        }
        return .idle(seconds: idleSeconds)
    }
}

/// 线程安全的协作式任务取消令牌，支持回调注册与反注册（防止长生命周期任务闭包累积）
public final class CancellationToken {
    private let lock = NSLock()
    private var _isCancelled = false
    private var handlers: [(id: UUID, cb: () -> Void)] = []

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCancelled
    }

    public func cancel() {
        lock.lock()
        if _isCancelled {
            lock.unlock()
            return
        }
        _isCancelled = true
        let callbacks = handlers.map { $0.cb }
        handlers.removeAll()
        lock.unlock()

        for cb in callbacks {
            cb()
        }
    }

    @discardableResult
    public func onCancel(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        if _isCancelled {
            lock.unlock()
            handler()
            return id
        }
        handlers.append((id: id, cb: handler))
        lock.unlock()
        return id
    }

    public func removeHandler(_ id: UUID) {
        lock.lock()
        handlers.removeAll { $0.id == id }
        lock.unlock()
    }

    public func throwIfCancelled() throws {
        if isCancelled {
            throw ConversionError.cancelled
        }
    }
}

/// 全局活跃子进程组注册表：在 App 退出或收到终止信号时强杀全部子进程组，彻底杜绝孤儿/僵尸进程
public final class ActiveProcessRegistry {
    public static let shared = ActiveProcessRegistry()

    private let lock = NSLock()
    private var activePGIDs: Set<pid_t> = []

    private init() {}

    public func register(pgid: pid_t) {
        guard pgid > 0 else { return }
        lock.lock()
        activePGIDs.insert(pgid)
        lock.unlock()
    }

    public func unregister(pgid: pid_t) {
        guard pgid > 0 else { return }
        lock.lock()
        activePGIDs.remove(pgid)
        lock.unlock()
    }

    public var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activePGIDs.count
    }

    /// 按进程组终止所有活跃子进程（先 SIGTERM，短延迟后 SIGKILL）
    public func terminateAll() {
        lock.lock()
        let pgids = Array(activePGIDs)
        activePGIDs.removeAll()
        lock.unlock()

        for pgid in pgids {
            kill(-pgid, SIGTERM)
        }
        if !pgids.isEmpty {
            usleep(150_000)
            for pgid in pgids {
                kill(-pgid, SIGKILL)
            }
        }
    }
}

/// 临时目录清扫工具：清理 App 运行过程中在系统临时目录及 Office 沙盒共享目录中残留的临时文件/目录
public enum TempWorkspaceCleaner {
    public static let tempPrefixes = [
        "HaloDocx_", "HaloUnzip_", "HaloLO_", "HaloWord_", "HaloMD_", "HaloPDFComp_", "HaloWebP_", "HaloWM_", "HaloFFmpeg_", "HaloFFMeta_"
    ]

    public static func cleanupStaleTempItems() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        if let entries = try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) {
            for url in entries {
                let name = url.lastPathComponent
                if tempPrefixes.contains(where: { name.hasPrefix($0) }) {
                    try? fm.removeItem(at: url)
                }
            }
        }

        // 清扫 Word 沙盒共享目录内残留的临时子目录（单实例锁下启动/退出时不会干扰其他 HaloConvert 任务）
        let officeTempDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/UBF8T346G9.Office/HaloConvertTemp", isDirectory: true)
        if let officeEntries = try? fm.contentsOfDirectory(at: officeTempDir, includingPropertiesForKeys: nil) {
            for url in officeEntries {
                try? fm.removeItem(at: url)
            }
        }
    }
}

/// 基于 posix_spawn + 独立进程组（POSIX_SPAWN_SETPGROUP）的安全子进程执行器：
/// - 支持硬超时保护（超时按进程组 kill(-pid) 连同 soffice.bin 等孙进程一并彻底杀净）
/// - 支持 CancellationToken 毫秒级响应用户取消
/// - 自动登记至 ActiveProcessRegistry 并在退出时关闭所有管道 fd
public enum SafeProcessRunner {
    /// 安全无竞态、带内存上限的 POSIX 管道异步抽干器：
    /// - 单线程 poll() 同时监听 stdout/stderr + 自唤醒 stopPipe
    /// - 严格由读取线程自身在退出时关闭读端 FD，彻底消除跨线程 closeFile() 触发不可捕获 ObjC 异常与 FD 复用竞态
    /// - 单流捕获上限 4 MB（超出继续抽干不阻塞子进程但不再涨内存）
    private final class PipeDrainSession {
        private let maxCaptureBytes: Int
        private let lock = NSLock()
        private var outData = Data()
        private var errData = Data()
        private var stopWriteFD: Int32 = -1
        private let doneSem = DispatchSemaphore(value: 0)

        init(outFD: Int32, errFD: Int32, maxCaptureBytes: Int = 4 * 1024 * 1024) {
            self.maxCaptureBytes = maxCaptureBytes
            _ = Self.setNonBlocking(outFD)
            _ = Self.setNonBlocking(errFD)

            var stopFDs: [Int32] = [-1, -1]
            var stopReadFD: Int32 = -1
            if pipe(&stopFDs) == 0 {
                _ = fcntl(stopFDs[0], F_SETFD, FD_CLOEXEC)
                _ = fcntl(stopFDs[1], F_SETFD, FD_CLOEXEC)
                _ = Self.setNonBlocking(stopFDs[0])
                _ = Self.setNonBlocking(stopFDs[1])
                stopReadFD = stopFDs[0]
                self.stopWriteFD = stopFDs[1]
            }

            DispatchQueue.global(qos: .utility).async {
                var curOut = outFD
                var curErr = errFD
                var buf = [UInt8](repeating: 0, count: 8192)
                defer {
                    if curOut >= 0 { close(curOut) }
                    if curErr >= 0 { close(curErr) }
                    if stopReadFD >= 0 { close(stopReadFD) }
                    self.closeStopWriteIfNeeded()
                    self.doneSem.signal()
                }

                func drainFD(_ fd: inout Int32, isStdout: Bool) {
                    while fd >= 0 {
                        let n = read(fd, &buf, buf.count)
                        if n > 0 {
                            self.lock.lock()
                            if isStdout {
                                let remain = self.maxCaptureBytes - self.outData.count
                                if remain > 0 {
                                    self.outData.append(buf, count: min(n, remain))
                                }
                            } else {
                                let remain = self.maxCaptureBytes - self.errData.count
                                if remain > 0 {
                                    self.errData.append(buf, count: min(n, remain))
                                }
                            }
                            self.lock.unlock()
                        } else if n == 0 {
                            close(fd)
                            fd = -1
                            break
                        } else {
                            if errno == EINTR { continue }
                            if errno == EAGAIN || errno == EWOULDBLOCK { break }
                            close(fd)
                            fd = -1
                            break
                        }
                    }
                }

                while curOut >= 0 || curErr >= 0 {
                    var pfds: [pollfd] = [
                        pollfd(fd: curOut, events: Int16(POLLIN), revents: 0),
                        pollfd(fd: curErr, events: Int16(POLLIN), revents: 0),
                        pollfd(fd: stopReadFD, events: Int16(POLLIN), revents: 0)
                    ]
                    let r = poll(&pfds, nfds_t(pfds.count), -1)
                    if r < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if curOut >= 0 && (pfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                        drainFD(&curOut, isStdout: true)
                        if curOut >= 0 && (pfds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                            close(curOut); curOut = -1
                        }
                    }
                    if curErr >= 0 && (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                        drainFD(&curErr, isStdout: false)
                        if curErr >= 0 && (pfds[1].revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                            close(curErr); curErr = -1
                        }
                    }
                    if stopReadFD >= 0 && (pfds[2].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                        drainFD(&curOut, isStdout: true)
                        drainFD(&curErr, isStdout: false)
                        break
                    }
                }
            }
        }

        private static func setNonBlocking(_ fd: Int32) -> Bool {
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0 else { return false }
            return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
        }

        private func closeStopWriteIfNeeded() {
            lock.lock()
            let fd = stopWriteFD
            stopWriteFD = -1
            lock.unlock()
            if fd >= 0 { close(fd) }
        }

        func wakeAndStop() {
            lock.lock()
            let fd = stopWriteFD
            stopWriteFD = -1
            lock.unlock()
            if fd >= 0 {
                var byte: UInt8 = 1
                _ = write(fd, &byte, 1)
                close(fd)
            }
        }

        func finish(graceSeconds: TimeInterval = 2.0) -> (Data, Data) {
            if doneSem.wait(timeout: .now() + graceSeconds) == .timedOut {
                wakeAndStop()
                _ = doneSem.wait(timeout: .now() + 0.5)
            }
            lock.lock()
            let o = outData
            let e = errData
            lock.unlock()
            return (o, e)
        }

        func abort() {
            wakeAndStop()
            _ = doneSem.wait(timeout: .now() + 0.5)
        }
    }

    private static func setCloexec(_ fd: Int32) {
        if fd >= 0 {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
    }

    public static func killProcessGroup(_ pid: pid_t) {
        guard pid > 0 else { return }
        kill(-pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
            kill(-pid, SIGKILL)
        }
    }

    @discardableResult
    public static func run(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        timeoutSeconds: TimeInterval = 20.0,
        cancellationToken: CancellationToken? = nil
    ) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        try cancellationToken?.throwIfCancelled()

        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw ConversionError.engineUnavailable("未找到可执行程序：\(executablePath)")
        }

        // 创建 stdout / stderr 管道并立即置 FD_CLOEXEC，彻底防止并发子进程交叉继承管道写端
        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else {
            throw ConversionError.conversionFailed("无法创建子进程 stdout 管道")
        }
        setCloexec(outFDs[0]); setCloexec(outFDs[1])
        guard pipe(&errFDs) == 0 else {
            close(outFDs[0]); close(outFDs[1])
            throw ConversionError.conversionFailed("无法创建子进程 stderr 管道")
        }
        setCloexec(errFDs[0]); setCloexec(errFDs[1])

        var fileActions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errFDs[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, outFDs[1])
        posix_spawn_file_actions_addclose(&fileActions, errFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, errFDs[1])

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        // 独立进程组 + POSIX_SPAWN_CLOEXEC_DEFAULT：确保任何未显式映射的父进程 FD（含单实例锁）绝不被子进程继承
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        // 若需要指定工作目录，使用 /bin/sh 或直接 chdir 子进程包装避免改变父进程 cwd
        let spawnExec: String
        let spawnArgs: [String]
        if let cwd = currentDirectoryURL {
            // 使用安全位置参数传入 cwd 与可执行路径，避免任何 shell 字符串拼接注入
            spawnExec = "/bin/sh"
            spawnArgs = ["-c", "cd \"$1\" && shift && exec \"$@\"", "sh", cwd.path, executablePath] + arguments
        } else {
            spawnExec = executablePath
            spawnArgs = arguments
        }

        let allArgs = [spawnExec] + spawnArgs
        var cArgs: [UnsafeMutablePointer<CChar>?] = allArgs.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs { if let p = ptr { free(p) } }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, spawnExec, &fileActions, &attr, &cArgs, environ)

        // 父进程立即关闭写端，确保读端能在子进程退出后收到 EOF
        close(outFDs[1])
        close(errFDs[1])

        guard spawnStatus == 0, pid > 0 else {
            close(outFDs[0])
            close(errFDs[0])
            throw ConversionError.conversionFailed("启动子进程失败（errno=\(spawnStatus)）")
        }

        ActiveProcessRegistry.shared.register(pgid: pid)
        let pipeDrain = PipeDrainSession(outFD: outFDs[0], errFD: errFDs[0])

        let waitSem = DispatchSemaphore(value: 0)
        var rawStatus: Int32 = 0
        var waitExited = false
        let waitLock = NSLock()

        DispatchQueue.global(qos: .utility).async {
            var st: Int32 = 0
            while true {
                let r = waitpid(pid, &st, 0)
                if r == -1 && errno == EINTR { continue }
                break
            }
            waitLock.lock()
            rawStatus = st
            waitExited = true
            waitLock.unlock()
            ActiveProcessRegistry.shared.unregister(pgid: pid)
            waitSem.signal()
        }

        let cancelHandlerID = cancellationToken?.onCancel {
            waitLock.lock()
            let done = waitExited
            waitLock.unlock()
            if !done {
                kill(-pid, SIGTERM)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                    waitLock.lock()
                    let done2 = waitExited
                    waitLock.unlock()
                    if !done2 {
                        kill(-pid, SIGKILL)
                    }
                }
            }
        }
        defer {
            if let id = cancelHandlerID {
                cancellationToken?.removeHandler(id)
            }
        }

        let result = waitSem.wait(timeout: .now() + timeoutSeconds)
        if result == .timedOut {
            waitLock.lock()
            let alreadyDone = waitExited
            waitLock.unlock()
            if !alreadyDone {
                kill(-pid, SIGTERM)
                if waitSem.wait(timeout: .now() + 0.25) == .timedOut {
                    waitLock.lock()
                    let done2 = waitExited
                    waitLock.unlock()
                    if !done2 {
                        kill(-pid, SIGKILL)
                        _ = waitSem.wait(timeout: .now() + 1.5)
                    }
                }
            }
            ActiveProcessRegistry.shared.unregister(pgid: pid)
            pipeDrain.abort()
            throw ConversionError.conversionFailed("子进程执行超时（超过 \(Int(timeoutSeconds)) 秒），已自动安全强杀进程组")
        }

        let (outData, errData) = pipeDrain.finish(graceSeconds: 2.0)

        if cancellationToken?.isCancelled == true {
            throw ConversionError.cancelled
        }

        let exitCode: Int32
        if (rawStatus & 0x7f) == 0 {
            exitCode = (rawStatus >> 8) & 0xff
        } else {
            exitCode = -1
        }
        return (exitCode, outData, errData)
    }

    /// 带「CPU 活跃度 + 输出文件增长」双信号静默无进展看门狗（Stall Watchdog）的子进程执行器：
    /// - 只要目标进程组或外部引擎 PID 仍在消耗 CPU 或输出目录文件在增长，自动持续续期，绝不误杀超大文档
    /// - 仅当连续 stallTimeoutSeconds 彻底静止无进展（真卡弹窗或死锁）时，精准中止并强杀进程组
    @discardableResult
    public static func runWithWatchdog(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        watchDirectory: URL? = nil,
        extraWatchPIDs: (() -> [pid_t])? = nil,
        sampleInterval: TimeInterval = 2.0,
        stallTimeoutSeconds: TimeInterval = 45.0,
        hardTimeoutSeconds: TimeInterval = 1800.0,
        activeCPUThresholdMs: Double = 40.0,
        cancellationToken: CancellationToken? = nil,
        onHeartbeat: ((Int, Bool, Int) -> Void)? = nil
    ) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        try cancellationToken?.throwIfCancelled()

        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw ConversionError.engineUnavailable("未找到可执行程序：\(executablePath)")
        }

        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else {
            throw ConversionError.conversionFailed("无法创建子进程 stdout 管道")
        }
        setCloexec(outFDs[0]); setCloexec(outFDs[1])
        guard pipe(&errFDs) == 0 else {
            close(outFDs[0]); close(outFDs[1])
            throw ConversionError.conversionFailed("无法创建子进程 stderr 管道")
        }
        setCloexec(errFDs[0]); setCloexec(errFDs[1])

        var fileActions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errFDs[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, outFDs[1])
        posix_spawn_file_actions_addclose(&fileActions, errFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, errFDs[1])

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let spawnExec: String
        let spawnArgs: [String]
        if let cwd = currentDirectoryURL {
            spawnExec = "/bin/sh"
            spawnArgs = ["-c", "cd \"$1\" && shift && exec \"$@\"", "sh", cwd.path, executablePath] + arguments
        } else {
            spawnExec = executablePath
            spawnArgs = arguments
        }

        let allArgs = [spawnExec] + spawnArgs
        var cArgs: [UnsafeMutablePointer<CChar>?] = allArgs.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs { if let p = ptr { free(p) } }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, spawnExec, &fileActions, &attr, &cArgs, environ)
        close(outFDs[1])
        close(errFDs[1])

        guard spawnStatus == 0, pid > 0 else {
            close(outFDs[0])
            close(errFDs[0])
            throw ConversionError.conversionFailed("启动子进程失败（errno=\(spawnStatus)）")
        }

        ActiveProcessRegistry.shared.register(pgid: pid)
        let pipeDrain = PipeDrainSession(outFD: outFDs[0], errFD: errFDs[0])

        let waitSem = DispatchSemaphore(value: 0)
        var rawStatus: Int32 = 0
        var waitExited = false
        let waitLock = NSLock()

        DispatchQueue.global(qos: .utility).async {
            var st: Int32 = 0
            while true {
                let r = waitpid(pid, &st, 0)
                if r == -1 && errno == EINTR { continue }
                break
            }
            waitLock.lock()
            rawStatus = st
            waitExited = true
            waitLock.unlock()
            ActiveProcessRegistry.shared.unregister(pgid: pid)
            waitSem.signal()
        }

        let cancelHandlerID = cancellationToken?.onCancel {
            waitLock.lock()
            let done = waitExited
            waitLock.unlock()
            if !done {
                kill(-pid, SIGTERM)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                    waitLock.lock()
                    let done2 = waitExited
                    waitLock.unlock()
                    if !done2 {
                        kill(-pid, SIGKILL)
                    }
                }
            }
        }
        defer {
            if let id = cancelHandlerID {
                cancellationToken?.removeHandler(id)
            }
        }

        // 双信号 Stall Watchdog 采样循环（使用系统单调运行时间，免疫 NTP 校时与休眠时间跳变）
        let startUptime = ProcessInfo.processInfo.systemUptime
        let stepInterval = max(0.25, sampleInterval)
        var detector = StallDetector(
            stallTimeoutSeconds: stallTimeoutSeconds,
            hardTimeoutSeconds: hardTimeoutSeconds,
            activeCPUThresholdMs: activeCPUThresholdMs
        )
        var prevCPU = ProcessActivityMonitor.combinedCPUTimeNanos(
            pgid: pid,
            extraPIDs: extraWatchPIDs?() ?? []
        )
        var prevBytes: Int64 = watchDirectory.map { ProcessActivityMonitor.directoryTotalBytes(at: $0) } ?? 0
        var terminationReason: String? = nil

        while waitSem.wait(timeout: .now() + stepInterval) == .timedOut {
            if cancellationToken?.isCancelled == true {
                _ = waitSem.wait(timeout: .now() + 1.0)
                break
            }
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startUptime)
            let curCPU = ProcessActivityMonitor.combinedCPUTimeNanos(
                pgid: pid,
                extraPIDs: extraWatchPIDs?() ?? []
            )
            let cpuDeltaMs = curCPU >= prevCPU ? Double(curCPU - prevCPU) / 1_000_000.0 : 0.0
            prevCPU = curCPU

            let curBytes = watchDirectory.map { ProcessActivityMonitor.directoryTotalBytes(at: $0) } ?? 0
            let bytesDelta = curBytes - prevBytes
            prevBytes = curBytes

            let verdict = detector.evaluate(
                sampleInterval: stepInterval,
                cpuDeltaMs: cpuDeltaMs,
                outputBytesDelta: bytesDelta,
                totalElapsedSeconds: elapsed
            )

            switch verdict {
            case .active:
                onHeartbeat?(Int(elapsed.rounded()), true, 0)
            case .idle(let idleSec):
                onHeartbeat?(Int(elapsed.rounded()), false, Int(idleSec.rounded()))
            case .stalled:
                terminationReason = "转换引擎已连续 \(Int(stallTimeoutSeconds)) 秒无 CPU 活动与输出进展（可能正在等待外部弹窗或已无响应），已自动安全中止"
            case .hardTimeout:
                terminationReason = "转换总耗时已超过最大安全上限（\(Int(hardTimeoutSeconds / 60)) 分钟），已自动安全中止"
            }

            if terminationReason != nil {
                waitLock.lock()
                let alreadyDone = waitExited
                waitLock.unlock()
                if !alreadyDone {
                    kill(-pid, SIGTERM)
                    if waitSem.wait(timeout: .now() + 0.25) == .timedOut {
                        waitLock.lock()
                        let done2 = waitExited
                        waitLock.unlock()
                        if !done2 {
                            kill(-pid, SIGKILL)
                            _ = waitSem.wait(timeout: .now() + 1.5)
                        }
                    }
                }
                ActiveProcessRegistry.shared.unregister(pgid: pid)
                pipeDrain.abort()
                throw ConversionError.conversionFailed(terminationReason!)
            }
        }

        if cancellationToken?.isCancelled == true {
            pipeDrain.abort()
            throw ConversionError.cancelled
        }

        let (outData, errData) = pipeDrain.finish(graceSeconds: 2.0)

        let exitCode: Int32
        if (rawStatus & 0x7f) == 0 {
            exitCode = (rawStatus >> 8) & 0xff
        } else {
            exitCode = -1
        }
        return (exitCode, outData, errData)
    }
}
