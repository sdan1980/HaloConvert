import Foundation

public enum ConversionError: LocalizedError, Equatable {
    case invalidInput(String)
    case unsupportedAction(String)
    case engineUnavailable(String)
    case conversionFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): return L10n.t("输入无效：\(msg)", "Invalid input: \(msg)")
        case .unsupportedAction(let msg): return L10n.t("不支持的操作：\(msg)", "Unsupported action: \(msg)")
        case .engineUnavailable(let msg): return L10n.t("转换引擎不可用：\(msg)", "Engine unavailable: \(msg)")
        case .conversionFailed(let msg): return L10n.t("转换失败：\(msg)", "Conversion failed: \(msg)")
        case .cancelled: return L10n.t("已取消转换", "Conversion cancelled")
        }
    }
}

public struct ConversionRequest {
    public let inputURLs: [URL]
    public let action: ConversionAction
    public let settings: AppSettingsSnapshot
    public let cancellationToken: CancellationToken

    public init(
        inputURLs: [URL],
        action: ConversionAction,
        settings: AppSettingsSnapshot,
        cancellationToken: CancellationToken = CancellationToken()
    ) {
        self.inputURLs = inputURLs
        self.action = action
        self.settings = settings
        self.cancellationToken = cancellationToken
    }
}

public struct FileChecksumReport: Equatable {
    public let fileURL: URL
    public let fileName: String
    public let fileSizeBytes: Int64
    public let formattedSize: String
    public let md5: String
    public let sha1: String
    public let sha256: String
    public let sha512: String

    public init(
        fileURL: URL,
        fileName: String,
        fileSizeBytes: Int64,
        formattedSize: String,
        md5: String,
        sha1: String,
        sha256: String,
        sha512: String
    ) {
        self.fileURL = fileURL
        self.fileName = fileName
        self.fileSizeBytes = fileSizeBytes
        self.formattedSize = formattedSize
        self.md5 = md5
        self.sha1 = sha1
        self.sha256 = sha256
        self.sha512 = sha512
    }

    public func formattedCopyText(uppercase: Bool = false) -> String {
        let fmt: (String) -> String = { uppercase ? $0.uppercased() : $0.lowercased() }
        let nameLabel = L10n.t("文件名", "File")
        let sizeLabel = L10n.t("文件大小", "Size")
        return """
        \(nameLabel): \(fileName)
        \(sizeLabel): \(formattedSize) (\(fileSizeBytes) bytes)
        MD5: \(fmt(md5))
        SHA-1: \(fmt(sha1))
        SHA-256: \(fmt(sha256))
        SHA-512: \(fmt(sha512))
        """
    }

    /// 忽略空格、换行、连字符与大小写，将用户粘贴的官方哈希与 4 种常用算法比对
    public func matchedAlgorithm(for candidate: String) -> String? {
        let normalized = candidate
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        guard !normalized.isEmpty else { return nil }
        if normalized == md5.lowercased() { return "MD5" }
        if normalized == sha1.lowercased() { return "SHA-1" }
        if normalized == sha256.lowercased() { return "SHA-256" }
        if normalized == sha512.lowercased() { return "SHA-512" }
        return nil
    }
}

public struct ConversionResult {
    /// 生成的全部文件路径
    public let outputURLs: [URL]
    /// 若创建了用于收纳多文件的同名子文件夹，则为该目录 URL；单文件时为输出文件本身
    public let primaryRevealURL: URL
    public let engineUsed: String
    public let summary: String
    /// 校验值计算任务返回的完整哈希报告（非校验任务为 nil）
    public let checksumReport: FileChecksumReport?

    public init(
        outputURLs: [URL],
        primaryRevealURL: URL,
        engineUsed: String,
        summary: String,
        checksumReport: FileChecksumReport? = nil
    ) {
        self.outputURLs = outputURLs
        self.primaryRevealURL = primaryRevealURL
        self.engineUsed = engineUsed
        self.summary = summary
        self.checksumReport = checksumReport
    }
}

public struct ConversionHistoryItem: Identifiable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let title: String
    public let inputDescription: String
    public let outputPath: String
    public let engineUsed: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        title: String,
        inputDescription: String,
        outputPath: String,
        engineUsed: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
        self.inputDescription = inputDescription
        self.outputPath = outputPath
        self.engineUsed = engineUsed
    }
}

public typealias ProgressHandler = (Double, String) -> Void

/// 所有独立转换模块必须遵循的统一协议
public protocol FileConverter {
    var converterID: String { get }

    /// 根据当前选中文件类型返回该转换器贡献的一级菜单节点（若不支持返回空数组）
    func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode]

    /// 执行具体转换任务（运行在受限并发后台线程）
    func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult
}

/// 转换器插件注册中心，内置有界并发任务队列（防多任务并发风暴）与协作式取消管理
public final class ConverterRegistry {
    private var converters: [FileConverter] = []
    private let executionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.haloconvert.conversion-queue"
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }()
    private struct ManagedTask {
        let token: CancellationToken
        let operation: BlockOperation
        var started: Bool
        let finishOnce: (Result<ConversionResult, Error>) -> Void
    }

    private let tokenLock = NSLock()
    private var managedTasks: [UUID: ManagedTask] = [:]
    private let runningGroup = DispatchGroup()

    public init(converters: [FileConverter] = [], maxConcurrentTasks: Int = 2) {
        self.converters = converters
        self.executionQueue.maxConcurrentOperationCount = max(1, maxConcurrentTasks)
    }

    public var pendingOrRunningCount: Int {
        tokenLock.lock()
        let count = managedTasks.count
        tokenLock.unlock()
        return count
    }

    public func register(_ converter: FileConverter) {
        converters.append(converter)
    }

    public func menuNodes(for urls: [URL]) -> [ConversionNode] {
        let validFiles = FileClassifier.validRegularFiles(from: urls)
        let kind = FileClassifier.classify(urls: validFiles)
        guard kind != .unsupported else { return [] }
        return converters.flatMap { $0.menuNodes(for: validFiles, kind: kind) }
    }

    @discardableResult
    public func execute(
        taskID: UUID = UUID(),
        request: ConversionRequest,
        progress: @escaping ProgressHandler,
        completion: @escaping (Result<ConversionResult, Error>) -> Void
    ) -> UUID {
        guard let converter = converters.first(where: { $0.converterID == request.action.converterID }) else {
            completion(.failure(ConversionError.unsupportedAction(request.action.converterID)))
            return taskID
        }

        // 入口统一过滤无效目录并校验文件存在且可读
        let validFiles = FileClassifier.validRegularFiles(from: request.inputURLs)
        guard !validFiles.isEmpty else {
            completion(.failure(ConversionError.invalidInput("所选文件不存在、不可读或不包含普通文件")))
            return taskID
        }
        let sanitizedRequest = ConversionRequest(
            inputURLs: validFiles,
            action: request.action,
            settings: request.settings,
            cancellationToken: request.cancellationToken
        )

        let finishLock = NSLock()
        var didFinish = false
        let finishOnce: (Result<ConversionResult, Error>) -> Void = { result in
            finishLock.lock()
            let shouldFire = !didFinish
            didFinish = true
            finishLock.unlock()
            if shouldFire {
                completion(result)
            }
        }

        let op = BlockOperation()
        op.addExecutionBlock { [weak self] in
            guard let self = self else {
                finishOnce(.failure(ConversionError.cancelled))
                return
            }
            // 在同一把锁内原子校验任务是否尚未被取消移除、标记 started 并进入 runningGroup，彻底消除 cancelAll 竞态窗口
            self.tokenLock.lock()
            guard self.managedTasks[taskID] != nil else {
                self.tokenLock.unlock()
                finishOnce(.failure(ConversionError.cancelled))
                return
            }
            self.managedTasks[taskID]?.started = true
            self.runningGroup.enter()
            self.tokenLock.unlock()

            defer {
                self.tokenLock.lock()
                self.managedTasks.removeValue(forKey: taskID)
                self.tokenLock.unlock()
                self.runningGroup.leave()
            }
            do {
                try sanitizedRequest.cancellationToken.throwIfCancelled()
                let result = try converter.convert(request: sanitizedRequest, progress: progress)
                try sanitizedRequest.cancellationToken.throwIfCancelled()
                finishOnce(.success(result))
            } catch {
                finishOnce(.failure(error))
            }
        }

        tokenLock.lock()
        managedTasks[taskID] = ManagedTask(
            token: sanitizedRequest.cancellationToken,
            operation: op,
            started: false,
            finishOnce: finishOnce
        )
        tokenLock.unlock()

        executionQueue.addOperation(op)
        return taskID
    }

    public func cancel(taskID: UUID) {
        tokenLock.lock()
        guard let task = managedTasks[taskID] else {
            tokenLock.unlock()
            return
        }
        let wasQueued = !task.started
        if wasQueued {
            managedTasks.removeValue(forKey: taskID)
        }
        tokenLock.unlock()

        task.token.cancel()
        if wasQueued {
            task.operation.cancel()
            task.finishOnce(.failure(ConversionError.cancelled))
        }
    }

    public func cancelAll(waitTimeout: TimeInterval = 1.0) {
        tokenLock.lock()
        let snapshot = Array(managedTasks.values)
        for (id, task) in managedTasks where !task.started {
            managedTasks.removeValue(forKey: id)
        }
        tokenLock.unlock()

        for task in snapshot {
            task.token.cancel()
            if !task.started {
                task.operation.cancel()
                task.finishOnce(.failure(ConversionError.cancelled))
            }
        }
        executionQueue.cancelAllOperations()
        ActiveProcessRegistry.shared.terminateAll()
        if waitTimeout > 0 {
            _ = runningGroup.wait(timeout: .now() + waitTimeout)
        }
    }
}
