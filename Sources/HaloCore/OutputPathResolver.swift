import Foundation
import Darwin

/// 负责根据输出策略计算最终文件与文件夹路径，并提供线程安全的路径保留与同卷原子落盘保护：
/// - 单文件输出：保存在源文档所在目录，重名时自动递增编号（如 `报告 (1).pdf`），消除并发 TOCTOU 竞争
/// - 多文件输出：在源文档所在目录下自动新建同名子文件夹（如 `报告_PNG/`），失败时仅清理本次新建的登记目录
public struct OutputPathResolver {
    private static let lock = NSLock()
    /// 使用规范化小写路径键兼容 macOS APFS 大小写不敏感卷，防止并发任务落盘冲突
    private static var reservedPaths: Set<String> = []
    /// 登记由 uniqueOutputFolder 新建的子目录，rollbackFailedOutput 仅允许删除登记集合内的目录，杜绝误删用户源目录
    private static var createdDirectories: Set<String> = []

    private static func reservationKey(for url: URL) -> String {
        url.standardizedFileURL.path.lowercased()
    }

    /// 同时检测真实文件/目录与悬空符号链接（lstat），避免覆盖悬空软链
    private static func pathExistsOrIsSymlink(_ path: String) -> Bool {
        var st = stat()
        if lstat(path, &st) == 0 {
            return true
        }
        return FileManager.default.fileExists(atPath: path)
    }

    private static func isCrossDeviceError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(EXDEV) {
            return true
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EXDEV) {
            return true
        }
        return false
    }

    /// 申请一个不与现有磁盘文件及当前进行中任务冲突的唯一目标路径
    public static func uniqueFileURL(
        in directory: URL,
        baseName: String,
        suffix: String? = nil,
        extension ext: String
    ) -> URL {
        lock.lock()
        defer { lock.unlock() }

        let cleanExt = sanitizeExtension(ext)
        let safeBase = sanitizeFilenameComponent(baseName)
        let rawSuffix = suffix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stem = rawSuffix.isEmpty ? safeBase : "\(safeBase)_\(sanitizeFilenameComponent(rawSuffix))"

        let makeCandidate: (String) -> URL = { name in
            cleanExt.isEmpty
                ? directory.appendingPathComponent(name)
                : directory.appendingPathComponent("\(name).\(cleanExt)")
        }

        var candidate = makeCandidate(stem)
        var counter = 1
        while (pathExistsOrIsSymlink(candidate.path) || reservedPaths.contains(reservationKey(for: candidate))) && counter <= 999 {
            candidate = makeCandidate("\(stem) (\(counter))")
            counter += 1
        }
        if pathExistsOrIsSymlink(candidate.path) || reservedPaths.contains(reservationKey(for: candidate)) {
            let shortID = String(UUID().uuidString.prefix(8))
            candidate = makeCandidate("\(stem)_\(shortID)")
        }
        reservedPaths.insert(reservationKey(for: candidate))
        return candidate
    }

    /// 任务结束（无论成功或失败）后释放内存保留锁
    public static func releaseReservation(for url: URL) {
        lock.lock()
        reservedPaths.remove(reservationKey(for: url))
        lock.unlock()
    }

    public static func uniqueOutputFolder(
        near sourceURL: URL,
        folderName: String
    ) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        let parentDir = sourceURL.deletingLastPathComponent()
        let safeName = sanitizeFilenameComponent(folderName)
        var candidate = parentDir.appendingPathComponent(safeName, isDirectory: true)
        var counter = 1
        while (pathExistsOrIsSymlink(candidate.path) || reservedPaths.contains(reservationKey(for: candidate))) && counter <= 999 {
            candidate = parentDir.appendingPathComponent("\(safeName) (\(counter))", isDirectory: true)
            counter += 1
        }
        if pathExistsOrIsSymlink(candidate.path) || reservedPaths.contains(reservationKey(for: candidate)) {
            let shortID = String(UUID().uuidString.prefix(8))
            candidate = parentDir.appendingPathComponent("\(safeName)_\(shortID)", isDirectory: true)
        }
        try fm.createDirectory(at: candidate, withIntermediateDirectories: true, attributes: nil)
        createdDirectories.insert(candidate.standardizedFileURL.path)
        return candidate
    }

    /// 在目标文件的同一目录下创建隐藏临时文件，确保最终落盘始终同卷原子重命名，且中途失败绝不残留损坏目标文件
    public static func stagedFileURL(for finalURL: URL) -> URL {
        let dir = finalURL.deletingLastPathComponent()
        let ext = sanitizeExtension(finalURL.pathExtension)
        let name = ".halo_tmp_\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)")
        return dir.appendingPathComponent(name)
    }

    /// 原子提交暂存文件至最终目标路径（仅对跨卷 EXDEV 执行同卷临时复制再原子重命名，其他错误直接上抛）
    public static func commitStagedFile(_ stagedURL: URL, to finalURL: URL) throws {
        defer { releaseReservation(for: finalURL) }
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedURL.path) else {
            throw ConversionError.conversionFailed("暂存输出文件缺失，无法保存")
        }

        do {
            try fm.moveItem(at: stagedURL, to: finalURL)
        } catch {
            guard isCrossDeviceError(error) else {
                throw error
            }
            // 跨文件系统 EXDEV 降级：先复制到同目录临时文件，成功后再原子重命名
            let sameVolTmp = stagedFileURL(for: finalURL)
            defer { try? fm.removeItem(at: sameVolTmp) }
            try fm.copyItem(at: stagedURL, to: sameVolTmp)
            try fm.moveItem(at: sameVolTmp, to: finalURL)
            try? fm.removeItem(at: stagedURL)
        }
    }

    /// 多文件任务成功交付后将目录移出回滚登记集合（既防长期常驻内存增长，也确保已交付目录永不被误回滚）
    public static func confirmOutputDirectory(_ directory: URL) {
        let key = directory.standardizedFileURL.path
        lock.lock()
        createdDirectories.remove(key)
        lock.unlock()
    }

    /// 失败回滚：删除半成品临时文件，或仅清理经 uniqueOutputFolder 登记新建的输出子文件夹
    public static func rollbackFailedOutput(stagedURL: URL? = nil, finalURL: URL? = nil, createdDirectory: URL? = nil) {
        let fm = FileManager.default
        if let s = stagedURL {
            try? fm.removeItem(at: s)
        }
        if let f = finalURL {
            releaseReservation(for: f)
        }
        if let dir = createdDirectory {
            let key = dir.standardizedFileURL.path
            lock.lock()
            let wasCreatedByUs = createdDirectories.remove(key) != nil
            lock.unlock()
            if wasCreatedByUs {
                try? fm.removeItem(at: dir)
            }
        }
    }

    /// 单个源文件输出多页/多文件时，自动在源目录创建 `<源文件名>_<格式标签>/` 文件夹
    public static func multiFileOutputDirectory(
        for sourceURL: URL,
        formatTag: String,
        createSubfolder: Bool = true
    ) throws -> URL {
        let parentDir = sourceURL.deletingLastPathComponent()
        guard createSubfolder else { return parentDir }
        let base = sourceURL.deletingPathExtension().lastPathComponent
        return try uniqueOutputFolder(near: sourceURL, folderName: "\(base)_\(formatTag.uppercased())")
    }

    /// 圈选多文件批量输出时，在首个文件同级目录创建 `批量转换_<格式标签>/` 文件夹
    public static func batchOutputDirectory(
        for sourceURLs: [URL],
        formatTag: String,
        createSubfolder: Bool = true
    ) throws -> URL {
        guard let first = sourceURLs.first else {
            throw ConversionError.invalidInput("未提供输入文件")
        }
        let parentDir = first.deletingLastPathComponent()
        guard createSubfolder else { return parentDir }
        return try uniqueOutputFolder(near: first, folderName: "批量转换_\(formatTag.uppercased())")
    }

    private static func sanitizeFilenameComponent(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "output"
        }
        return cleaned
    }

    private static func sanitizeExtension(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))
    }
}
