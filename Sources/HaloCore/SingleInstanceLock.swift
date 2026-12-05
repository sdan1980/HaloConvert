import Foundation
import Darwin

/// 基于内核 flock 的严格单实例锁：
/// - 若已有另一个 HaloConvert 实例运行，tryAcquire() 立即返回 false
/// - 进程正常退出或崩溃被 SIGKILL 时，内核会自动释放文件锁，绝不会留下永久死锁文件
public final class SingleInstanceLock {
    private var fd: Int32 = -1
    private let lockPath: String

    public init(identifier: String = "com.haloconvert.macos") {
        // 存放在用户私有稳定目录 ~/Library/Application Support/HaloConvert/locks，
        // 避免不同 $TMPDIR（终端 vs LaunchAgent）或 macOS dirhelper 自动清扫导致单实例锁失效
        let fm = FileManager.default
        let dir: URL
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let lockDir = appSupport
                .appendingPathComponent("HaloConvert", isDirectory: true)
                .appendingPathComponent("locks", isDirectory: true)
            try? fm.createDirectory(
                at: lockDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            dir = fm.fileExists(atPath: lockDir.path) ? lockDir : fm.temporaryDirectory
        } else {
            dir = fm.temporaryDirectory
        }
        self.lockPath = dir.appendingPathComponent("\(identifier).instance.lock").path
    }

    deinit {
        release()
    }

    public func tryAcquire() -> Bool {
        if fd >= 0 { return true }
        // O_CLOEXEC 确保子进程（ffmpeg/soffice/osascript）绝不继承单实例 flock 锁；O_NOFOLLOW 防符号链接替换
        let opened = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard opened >= 0 else { return false }
        if flock(opened, LOCK_EX | LOCK_NB) == 0 {
            self.fd = opened
            let pidStr = "\(getpid())\n"
            ftruncate(opened, 0)
            _ = pidStr.withCString { write(opened, $0, strlen($0)) }
            return true
        }
        close(opened)
        return false
    }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}
