#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if xcrun --sdk macosx --find xctest >/dev/null 2>&1; then
  echo "==> 通过 swift test 运行 XCTest 单元测试..."
  swift test
  exit 0
fi

echo "==> 检测到纯 Command Line Tools 环境，使用全模块端到端 + P0/P1 边界异常测试驱动..."
BUILD_MOD_DIR="$ROOT_DIR/.build/native-modules"
NEEDS_BUILD=0
for mod in HaloCore HaloConverters HaloEventMonitor HaloRadialUI; do
  if [[ ! -f "$BUILD_MOD_DIR/$mod.o" ]]; then
    NEEDS_BUILD=1
  fi
done
if [[ $NEEDS_BUILD -eq 0 ]]; then
  if [[ -n "$(find "$ROOT_DIR/Sources" -name '*.swift' -newer "$BUILD_MOD_DIR/HaloCore.o" -print -quit 2>/dev/null)" ]]; then
    NEEDS_BUILD=1
  fi
fi
if [[ $NEEDS_BUILD -eq 1 ]]; then
  "$ROOT_DIR/scripts/build_app.sh"
fi

SDK="$(xcrun --sdk macosx --show-sdk-path)"
TARGET_TRIPLE="$(uname -m)-apple-macosx11.0"
RUNNER_SRC="$BUILD_MOD_DIR/selftest_main.swift"
RUNNER_BIN="$BUILD_MOD_DIR/HaloSelfTest"

cat > "$RUNNER_SRC" << 'EOF'
import Foundation
import AppKit
import Darwin
import CoreGraphics
import ImageIO
import PDFKit
import HaloCore
import HaloConverters
import HaloEventMonitor
import HaloRadialUI

let _ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

func assertCond(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("❌ FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

let fm = FileManager.default
let tempDir = fm.temporaryDirectory.appendingPathComponent("HaloSelfTest_\(UUID().uuidString)", isDirectory: true)
try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)
defer { try? fm.removeItem(at: tempDir) }

func makePNG(_ name: String, w: Int = 400, h: Int = 300, r: CGFloat = 0.2, g: CGFloat = 0.5, b: CGFloat = 0.9) throws -> URL {
    let url = tempDir.appendingPathComponent(name)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let cg = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, nil)
    assertCond(CGImageDestinationFinalize(dest), "写入测试 PNG \(name)")
    return url
}

func makePDF(_ name: String, pages: Int) throws -> URL {
    let url = tempDir.appendingPathComponent(name)
    var box = CGRect(x: 0, y: 0, width: 400, height: 500)
    let consumer = CGDataConsumer(url: url as CFURL)!
    let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
    for i in 1...pages {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.95, green: 0.96, blue: 0.99, alpha: 1))
        ctx.fill(box)
        ctx.setFillColor(CGColor(red: 0.1, green: 0.35, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 40, y: CGFloat(i * 60), width: 180, height: 32))
        ctx.endPDFPage()
    }
    ctx.closePDF()
    return url
}

let registry = DefaultConverterRegistry.make()
let settings = AppSettingsSnapshot(officeEnginePreference: .nativeOnly)

// ============================================================================
// PART A：P0 系统安全与稳定专项测试
// ============================================================================

// [P0-1] 拖拽状态机单元测试（<=5pt 触发单击，>5pt 触发补发按下事件并放行原生拖拽）
do {
    var sm = ClickDragStateMachine(dragThreshold: 5.0)
    sm.beginTracking(at: CGPoint(x: 100, y: 100))
    assertCond(sm.handleDragged(to: CGPoint(x: 103, y: 102)) == .keepTracking, "5pt 内抖动应保持单击跟踪")
    assertCond(sm.handleMouseUp(at: CGPoint(x: 103, y: 102)) == .triggerClick(clickLocation: CGPoint(x: 103, y: 102)), "5pt 内抬起应触发光环")

    sm.beginTracking(at: CGPoint(x: 200, y: 200))
    assertCond(sm.handleDragged(to: CGPoint(x: 208, y: 200)) == .replayDrag(downLocation: CGPoint(x: 200, y: 200)), "超 5pt 拖动必须返回补发按下事件决策")
    assertCond(sm.handleMouseUp(at: CGPoint(x: 260, y: 200)) == nil, "转为原生拖拽后抬起绝不能误触发光环")

    // 校验 12pt 实际点击防手抖阈值与多选 Unicode NFD/NFC 路径规范化比对
    var sm12 = ClickDragStateMachine(dragThreshold: 12.0)
    sm12.beginTracking(at: CGPoint(x: 300, y: 300))
    assertCond(sm12.handleDragged(to: CGPoint(x: 308, y: 304)) == .keepTracking, "12pt 内手部惯性微移不应误转为拖拽破坏多选")
    assertCond(sm12.handleMouseUp(at: CGPoint(x: 308, y: 304)) == .triggerClick(clickLocation: CGPoint(x: 308, y: 304)), "12pt 内抬起应正常弹出光环")

    let nfcName = "résumé_方案.pdf".precomposedStringWithCanonicalMapping
    let nfdName = "résumé_方案.pdf".decomposedStringWithCanonicalMapping
    let uNFC = tempDir.appendingPathComponent(nfcName)
    let uNFD = tempDir.appendingPathComponent(nfdName)
    assertCond(FinderSelectionReader.containsMatchingURL([uNFC], target: uNFD), "Finder 多选路径比对必须兼容 NFD/NFC 编码差异")
}
print("✓ [P0-1] CGEventTap 单击/拖拽状态机、12pt 防手抖与 Finder NFD/NFC 选区比对测试通过")

// [P0-2] 单实例 flock 锁测试
do {
    let lockID = "com.haloconvert.test.\(UUID().uuidString)"
    let lockA = SingleInstanceLock(identifier: lockID)
    let lockB = SingleInstanceLock(identifier: lockID)
    assertCond(lockA.tryAcquire() == true, "首个实例应成功获取单实例锁")
    assertCond(lockB.tryAcquire() == false, "第二个重复实例必须被拦截")

    // 验证 O_CLOEXEC + POSIX_SPAWN_CLOEXEC_DEFAULT：子进程绝不继承单实例 flock 锁
    let childGroup = DispatchGroup()
    childGroup.enter()
    DispatchQueue.global(qos: .utility).async {
        _ = try? SafeProcessRunner.run(executablePath: "/bin/sleep", arguments: ["1.2"], timeoutSeconds: 5.0)
        childGroup.leave()
    }
    usleep(120_000) // 等待 sleep 子进程已启动
    lockA.release()
    assertCond(lockB.tryAcquire() == true, "父进程释放单实例锁后，即使旧子进程仍在运行也必须立即重新加锁成功（验证 O_CLOEXEC 生效）")
    lockB.release()
    _ = childGroup.wait(timeout: .now() + 3.0)

    // 验证 POSIX PipeDrainSession 4MB 内存封顶（大输出不阻塞子进程且不 OOM）+ 超时安全中止不触发 ObjC 异常
    let floodRes = try SafeProcessRunner.run(
        executablePath: "/bin/sh",
        arguments: ["-c", "dd if=/dev/zero bs=65536 count=90 2>/dev/null"],
        timeoutSeconds: 10.0
    )
    assertCond(floodRes.exitCode == 0 && floodRes.stdout.count <= 4 * 1024 * 1024, "SafeProcessRunner 单流捕获必须封顶 4MB 且顺利排干管道（实际=\(floodRes.stdout.count)）")
}
print("✓ [P0-2] 内核 flock 单实例互斥锁、O_CLOEXEC 防子进程继承与 POSIX 管道 4MB 封顶抽干测试通过")

// [P0-3] 并发上限（maxConcurrentTasks=2）、真取消令牌、进程组强杀（含孙进程）与临时目录清扫测试
do {
    final class SlowMockConverter: FileConverter {
        let converterID = "slowMock"
        let lock = NSLock()
        var currentActive = 0
        var maxObservedConcurrent = 0

        func menuNodes(for urls: [URL], kind: InputSelectionKind) -> [ConversionNode] { [] }
        func convert(request: ConversionRequest, progress: @escaping ProgressHandler) throws -> ConversionResult {
            lock.lock()
            currentActive += 1
            if currentActive > maxObservedConcurrent { maxObservedConcurrent = currentActive }
            lock.unlock()
            defer {
                lock.lock()
                currentActive -= 1
                lock.unlock()
            }
            for _ in 0..<15 {
                try request.cancellationToken.throwIfCancelled()
                usleep(20_000)
            }
            return ConversionResult(outputURLs: [], primaryRevealURL: request.inputURLs[0], engineUsed: "mock", summary: "ok")
        }
    }

    let mockConv = SlowMockConverter()
    let boundedReg = ConverterRegistry(converters: [mockConv], maxConcurrentTasks: 2)
    let dummyFile = try makePNG("concurrency_dummy.png", w: 20, h: 20)
    let action = ConversionAction(converterID: "slowMock", operationID: "op", targetFormat: "png", displayTitle: "mock")
    let group = DispatchGroup()

    for _ in 0..<5 {
        group.enter()
        let req = ConversionRequest(inputURLs: [dummyFile], action: action, settings: settings)
        boundedReg.execute(request: req, progress: { _, _ in }) { _ in
            group.leave()
        }
    }
    assertCond(group.wait(timeout: .now() + 8.0) == .success, "并发队列测试应在 8 秒内完成")
    assertCond(mockConv.maxObservedConcurrent <= 2, "峰值并发数必须受限于 2（实际 \(mockConv.maxObservedConcurrent)）")

    // 测试协作式取消令牌立即可中止正在进行的任务
    let cancelToken = CancellationToken()
    let cancelSem = DispatchSemaphore(value: 0)
    var cancelErr: Error?
    let cancelReq = ConversionRequest(inputURLs: [dummyFile], action: action, settings: settings, cancellationToken: cancelToken)
    boundedReg.execute(request: cancelReq, progress: { _, _ in }) { res in
        if case .failure(let e) = res { cancelErr = e }
        cancelSem.signal()
    }
    usleep(50_000)
    cancelToken.cancel()
    assertCond(cancelSem.wait(timeout: .now() + 2.0) == .success, "取消任务后应在极短时间内退出")
    assertCond((cancelErr as? ConversionError) == .cancelled, "取消任务应返回 ConversionError.cancelled")

    // 测试 cancelAll() 对排队中未启动任务的完整结算（不泄漏 managedTasks 且 100% 回调 completion）
    let allGroup = DispatchGroup()
    let allLock = NSLock()
    var cancelledCount = 0
    for _ in 0..<4 {
        allGroup.enter()
        let req = ConversionRequest(inputURLs: [dummyFile], action: action, settings: settings, cancellationToken: CancellationToken())
        boundedReg.execute(request: req, progress: { _, _ in }) { res in
            if case .failure(let e) = res, (e as? ConversionError) == .cancelled {
                allLock.lock(); cancelledCount += 1; allLock.unlock()
            }
            allGroup.leave()
        }
    }
    usleep(30_000)
    boundedReg.cancelAll(waitTimeout: 2.0)
    assertCond(allGroup.wait(timeout: .now() + 2.0) == .success, "cancelAll 后全部运行中及排队任务必须立即回调 completion")
    assertCond(cancelledCount == 4 && boundedReg.pendingOrRunningCount == 0, "cancelAll 应结算全部 4 个任务并清零队列（cancelled=\(cancelledCount), pending=\(boundedReg.pendingOrRunningCount)）")

    // 测试 SafeProcessRunner 超时强杀进程组（含后台孙进程 sleep 30，验证孙进程被连根杀死）
    let childPIDFile = tempDir.appendingPathComponent("grandchild.pid")
    var timedOutCorrectly = false
    do {
        _ = try SafeProcessRunner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30 & echo $! > \"\(childPIDFile.path)\"; wait"],
            timeoutSeconds: 0.8
        )
    } catch {
        timedOutCorrectly = true
    }
    assertCond(timedOutCorrectly, "超时子进程必须被强杀并抛错")
    usleep(350_000)
    if let pidStr = try? String(contentsOf: childPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
       let gpid = pid_t(pidStr) {
        assertCond(kill(gpid, 0) != 0, "派生孙进程 (pid=\(gpid)) 必须随进程组一同被杀净，绝不残留孤儿进程")
    }
    assertCond(ActiveProcessRegistry.shared.activeCount == 0, "子进程结束后活跃进程表应归零")

    // 测试临时目录清扫
    let fakeStale = fm.temporaryDirectory.appendingPathComponent("HaloPDFComp_test_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: fakeStale, withIntermediateDirectories: true)
    TempWorkspaceCleaner.cleanupStaleTempItems()
    assertCond(!fm.fileExists(atPath: fakeStale.path), "TempWorkspaceCleaner 应自动清扫 Halo* 残留临时目录")
}
print("✓ [P0-3] 有界并发队列、真取消令牌、进程组强杀（含孙进程）与临时目录清扫测试通过")

// [P0-4] 并发 TOCTOU 唯一路径保留 + 转换中途失败自动回滚无半成品/空目录残留测试
do {
    let dupGroup = DispatchGroup()
    let pathLock = NSLock()
    var allocated: [URL] = []
    for _ in 0..<10 {
        dupGroup.enter()
        DispatchQueue.global().async {
            let u = OutputPathResolver.uniqueFileURL(in: tempDir, baseName: "concurrent_doc", extension: "pdf")
            pathLock.lock(); allocated.append(u); pathLock.unlock()
            dupGroup.leave()
        }
    }
    _ = dupGroup.wait(timeout: .now() + 5.0)
    assertCond(Set(allocated.map { $0.path }).count == 10, "10 线程并发申请同目录同名文件必须拿到 10 个互不冲突路径")
    allocated.forEach { OutputPathResolver.releaseReservation(for: $0) }

    // 模拟多图合并 PDF 第 2 张图片损坏，验证目标目录不留下半截 PDF 或 .halo_tmp 临时文件
    let goodImg = try makePNG("good_for_rollback.png")
    let corruptImg = tempDir.appendingPathComponent("corrupt.png")
    try Data("NOT_A_PNG_DATA".utf8).write(to: corruptImg)
    let rollbackDir = tempDir.appendingPathComponent("rollback_case", isDirectory: true)
    try fm.createDirectory(at: rollbackDir, withIntermediateDirectories: true)
    let gCopy = rollbackDir.appendingPathComponent("1.png")
    let cCopy = rollbackDir.appendingPathComponent("2.png")
    try fm.copyItem(at: goodImg, to: gCopy)
    try fm.copyItem(at: corruptImg, to: cCopy)

    let imgConv = ImageConverter()
    var didThrowPDF = false
    do {
        _ = try imgConv.convert(
            request: ConversionRequest(
                inputURLs: [gCopy, cCopy],
                action: ConversionAction(converterID: "image", operationID: "toPDF", targetFormat: "pdf", quality: .balanced, displayTitle: "合并 PDF"),
                settings: settings
            ),
            progress: { _, _ in }
        )
    } catch { didThrowPDF = true }
    assertCond(didThrowPDF, "损坏图片合并 PDF 必须报错")
    let leftovers1 = try fm.contentsOfDirectory(atPath: rollbackDir.path)
    assertCond(leftovers1.count == 2, "合并 PDF 失败后绝不能留下半成品 PDF 或隐藏临时文件（当前残留：\(leftovers1)）")

    var didThrowBatch = false
    do {
        _ = try imgConv.convert(
            request: ConversionRequest(
                inputURLs: [gCopy, cCopy],
                action: ConversionAction(converterID: "image", operationID: "batchFormat", targetFormat: "jpg", quality: .balanced, displayTitle: "批量转 JPG"),
                settings: settings
            ),
            progress: { _, _ in }
        )
    } catch { didThrowBatch = true }
    assertCond(didThrowBatch, "批量转图含损坏文件必须报错")
    let leftovers2 = try fm.contentsOfDirectory(atPath: rollbackDir.path)
    assertCond(leftovers2.count == 2, "批量转图失败后必须回滚删除自动新建的空子文件夹（当前残留：\(leftovers2)）")
}
print("✓ [P0-4] 并发 TOCTOU 路径保留与失败自动回滚（零半成品/零空目录残留）测试通过")

// ============================================================================
// PART B：P1 逻辑 Bug 与边界缺陷专项测试
// ============================================================================

// [P1-4] 径向菜单防双击重入 + 15 个外环子节点永不首尾重叠几何测试
do {
    let vm = RadialMenuViewModel()
    var fireCount = 0
    vm.onSelectAction = { _ in fireCount += 1 }
    let act = ConversionAction(converterID: "pdf", operationID: "toText", targetFormat: "txt", displayTitle: "TXT")
    assertCond(vm.commitAction(act) == true, "首次点击叶子节点应提交")
    assertCond(vm.commitAction(act) == false, "快速双击叶子节点第二次必须被幂等拦截")
    assertCond(fireCount == 1, "回调必须仅触发 1 次（实际 \(fireCount)）")

    let spans15 = RadialLayoutCalculator.outerRingSpans(
        count: 15, parentMidAngle: 0, preferredTotalSpan: 160, minPerSector: 32, maxPerSector: 46, maxTotalSpan: 320
    )
    assertCond(spans15.count == 15, "应返回 15 个扇区")
    let totalSpan = spans15.last!.endAngle - spans15.first!.startAngle
    assertCond(totalSpan <= 320.01, "15 个扇区总跨度必须封顶 <= 320° 防首尾重叠（实际 \(totalSpan)°）")

    // 中心锚点单文件完整名保留、批量多选叠卡上限（最多 5 条预览）与总大小/悬停胶囊状态切换校验
    let longFile = tempDir.appendingPathComponent("网络规划与骨干网方案_最终评审版_v2.pdf")
    try Data(repeating: 0x41, count: 4096).write(to: longFile)
    vm.configure(urls: [longFile], nodes: [], enableHaptics: false, initiallyCenterHovered: true)
    assertCond(vm.hubSummary.title == longFile.lastPathComponent, "单文件中心锚点应保留完整文件名交由 UI 中间省略")
    assertCond(vm.totalFileCount == 1 && vm.hubItems.count == 1 && vm.isCenterHovered, "单文件弹出且光标在圆心时应自动展示悬停胶囊")
    vm.setCenterHovered(false)
    assertCond(!vm.isCenterHovered, "移出中心圆或进入扇区时应立即收起悬停胶囊")

    var batchPDFs: [URL] = []
    for idx in 1...6 {
        let u = tempDir.appendingPathComponent("batch_doc_\(idx).pdf")
        try Data(repeating: 0x42, count: 2048).write(to: u)
        batchPDFs.append(u)
    }
    vm.configure(urls: batchPDFs, nodes: [], enableHaptics: false, initiallyCenterHovered: true)
    assertCond(vm.totalFileCount == 6 && vm.hubItems.count == 5, "批量选中 6 份文件时应记录总数 6 且预览列表封顶 5 条")
    assertCond(!vm.hubSummary.subtitle.isEmpty && vm.hubSummary.subtitle == FileClassifier.formattedTotalSize(urls: batchPDFs), "批量中心锚点副标题应显示总文件大小")
    vm.resetPendingAnimations()
    assertCond(!vm.isCenterHovered, "关闭光环重置动画时应清除悬停胶囊状态")
}
print("✓ [P1-4] 径向菜单防双击幂等锁、外环 320° 防重叠几何与中心文件锚点/悬停胶囊状态测试通过")

// [P1-6] 加密 PDF 拦截测试
do {
    let lockedPDF = tempDir.appendingPathComponent("locked_secret.pdf")
    var box = CGRect(x: 0, y: 0, width: 300, height: 400)
    let auxInfo: [CFString: Any] = [
        kCGPDFContextUserPassword: "secret123",
        kCGPDFContextOwnerPassword: "owner123"
    ]
    let pCtx = CGContext(consumer: CGDataConsumer(url: lockedPDF as CFURL)!, mediaBox: &box, auxInfo as CFDictionary)!
    pCtx.beginPDFPage(nil)
    pCtx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    pCtx.fill(box)
    pCtx.endPDFPage()
    pCtx.closePDF()

    var caughtLocked = false
    do {
        _ = try PDFUtilities.openUnlockedPDF(at: lockedPDF)
    } catch let err as ConversionError {
        if case .invalidInput(let msg) = err, msg.contains("密码保护") {
            caughtLocked = true
        }
    }
    assertCond(caughtLocked, "受密码保护的加密 PDF 必须被精准拦截并给出中文提示")
}
print("✓ [P1-6] 密码加密 PDF 精准拦截测试通过")

// [P1-7] 以 "-" 开头的文件名生成 DOCX 参数注入防护测试
do {
    let dashDocx = tempDir.appendingPathComponent("-leading-dash-doc.docx")
    try DocxNativeEngine.writeDocx(
        blocks: [DocxNativeEngine.DocxBlock(isHeading: true, text: "破折号文件名测试")],
        to: dashDocx
    )
    assertCond(fm.fileExists(atPath: dashDocx.path), "以 '-' 开头的 .docx 路径应安全封装且不被 zip 当作参数")
    let parsed = try DocxNativeEngine.parseDocx(url: dashDocx)
    assertCond(parsed.first?.text == "破折号文件名测试", "破折号 .docx 反向解析应完全一致")

    // 校验含方括号通配符文件名（合同[终版].docx）与非法 XML 控制字符清洗
    let bracketDocx = tempDir.appendingPathComponent("合同[终版].docx")
    try DocxNativeEngine.writeDocx(
        blocks: [DocxNativeEngine.DocxBlock(isHeading: false, text: "正文\u{0000}\u{0007}\u{001B}安全")],
        to: bracketDocx
    )
    let parsedBracket = try DocxNativeEngine.parseDocx(url: bracketDocx)
    assertCond(parsedBracket.first?.text == "正文安全", "含方括号 .docx 应安全解压且 writeDocx 应清洗非法 XML 控制字符（实际=\(parsedBracket.first?.text ?? "nil")）")

    // 校验关闭自动建子文件夹时批量转图半途失败也会精准回滚已提交的前序输出
    let flatDir = tempDir.appendingPathComponent("flat_rollback", isDirectory: true)
    try fm.createDirectory(at: flatDir, withIntermediateDirectories: true)
    let flatSample = try makePNG("flat_src.png", w: 40, h: 40)
    let flatGood = flatDir.appendingPathComponent("good1.png")
    try fm.copyItem(at: flatSample, to: flatGood)
    let flatBad = flatDir.appendingPathComponent("bad2.png")
    try Data("broken".utf8).write(to: flatBad)
    var flatSettings = settings
    flatSettings.createSubfolderForMultiOutput = false
    var threwFlat = false
    do {
        _ = try imgConv.convert(
            request: ConversionRequest(
                inputURLs: [flatGood, flatBad],
                action: ConversionAction(converterID: "image", operationID: "batchFormat", targetFormat: "jpg", quality: .balanced, displayTitle: "JPG"),
                settings: flatSettings
            ),
            progress: { _, _ in }
        )
    } catch { threwFlat = true }
    assertCond(threwFlat, "非子文件夹批量转图遇坏图应报错")
    let flatLeft = try fm.contentsOfDirectory(atPath: flatDir.path)
    assertCond(flatLeft.count == 2, "非子文件夹模式下失败必须回滚已写入的 good1.jpg 零残留（当前：\(flatLeft)）")
}
print("✓ [P1-7] '-' 开头/方括号文件名防注入、XML 非法控制字符清洗与非子文件夹批量回滚测试通过")

// [P1-8 & P2-3] 任意单文件校验入口 + 混选拦截 + MKV/TS 识别 + 目录/不存在路径校验 + 8-bit 灰度图缩放测试
do {
    let fakeOther = tempDir.appendingPathComponent("archive.dmg")
    try Data("x".utf8).write(to: fakeOther)
    assertCond(FileClassifier.classify(urls: [fakeOther]) == .otherSingleFile, "任意其他单文件（如 .dmg）应归类为 .otherSingleFile 以支持校验值计算")

    let fakeMKV = tempDir.appendingPathComponent("movie.mkv")
    let fakeTS = tempDir.appendingPathComponent("stream.ts")
    try Data("x".utf8).write(to: fakeMKV)
    try Data("x".utf8).write(to: fakeTS)
    assertCond(FileClassifier.classify(urls: [fakeMKV]) == .videoMedia && FileClassifier.classify(urls: [fakeTS]) == .videoMedia, ".mkv 与 .ts 应正确归类为视频媒体")
    assertCond(FileClassifier.classify(urls: [fakeOther, fakeMKV]) == .unsupported, "不支持的混选文件组合应归类为 .unsupported")

    let missingURL = tempDir.appendingPathComponent("does_not_exist.png")
    let subFolder = tempDir.appendingPathComponent("some_dir", isDirectory: true)
    try fm.createDirectory(at: subFolder, withIntermediateDirectories: true)
    let filtered = FileClassifier.validRegularFiles(from: [fakeOther, missingURL, subFolder])
    assertCond(filtered.count == 1 && filtered[0].lastPathComponent == "archive.dmg", "validRegularFiles 应精准过滤目录与不存在路径")

    // 8-bit 灰度图缩放校验（防止之前 colorSpace 不兼容导致静默不缩放）
    let gCtx = CGContext(data: nil, width: 2400, height: 1200, bitsPerComponent: 8, bytesPerRow: 2400,
                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    gCtx.setFillColor(gray: 0.5, alpha: 1)
    gCtx.fill(CGRect(x: 0, y: 0, width: 2400, height: 1200))
    let grayImg = gCtx.makeImage()!
    let resizedGray = ImagePipeline.resizedImage(grayImg, maxDimension: 1200)
    assertCond(resizedGray.width == 1200 && resizedGray.height == 600, "8-bit 灰度图必须正确等比缩放（实际 \(resizedGray.width)x\(resizedGray.height)）")
}
print("✓ [P1-8] 不支持容器过滤、目录/失效文件预检与灰度图缩放测试通过")

// ============================================================================
// PART C：原有全部 6 组核心端到端功能回归测试（确保零回归）
// ============================================================================

let img1 = try makePNG("p1.png", w: 600, h: 400, r: 0.85, g: 0.25, b: 0.25)
let img2 = try makePNG("p2.png", w: 600, h: 400, r: 0.20, g: 0.72, b: 0.35)
let img3 = try makePNG("p3.png", w: 400, h: 600, r: 0.20, g: 0.35, b: 0.85)
let pdf1 = try makePDF("doc1.pdf", pages: 2)
let pdf2 = try makePDF("doc2.pdf", pages: 1)

assertCond(registry.menuNodes(for: [img1]).count == 3, "单图一级菜单数（转格式/转PDF/校验值）")
assertCond(registry.menuNodes(for: [img1, img2]).count == 3, "多图一级菜单数")
assertCond(registry.menuNodes(for: [pdf1]).count == 6, "单 PDF 一级菜单数（转图片/压缩/提文本/去水印/转Word/校验值）")
assertCond(registry.menuNodes(for: [pdf1, pdf2]).first?.isLeaf == true, "多 PDF 叶子节点直出")

let imgConv = ImageConverter()
for fmt in ["jpg", "bmp", "ico", "tiff"] {
    let res = try imgConv.convert(
        request: ConversionRequest(
            inputURLs: [img1],
            action: ConversionAction(converterID: "image", operationID: "singleFormat", targetFormat: fmt, quality: .balanced, displayTitle: "转 \(fmt)"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    assertCond(fm.fileExists(atPath: res.outputURLs[0].path), "单图转 \(fmt)")
}
let batchRes = try imgConv.convert(
    request: ConversionRequest(
        inputURLs: [img1, img2],
        action: ConversionAction(converterID: "image", operationID: "batchFormat", targetFormat: "jpg", quality: .compact, displayTitle: "批量转 JPG"),
        settings: settings
    ),
    progress: { _, _ in }
)
assertCond(batchRes.outputURLs.count == 2 && batchRes.primaryRevealURL.lastPathComponent.hasPrefix("批量转换_JPG"), "多图批量转格式自动建文件夹")

let mergeImgPDF = try imgConv.convert(
    request: ConversionRequest(
        inputURLs: [img1, img2],
        action: ConversionAction(converterID: "image", operationID: "toPDF", targetFormat: "pdf", quality: .balanced, extraOptions: ["fitA4": "true"], displayTitle: "合并 PDF"),
        settings: settings
    ),
    progress: { _, _ in }
)
assertCond(PDFDocument(url: mergeImgPDF.outputURLs[0])?.pageCount == 2, "多图合并 PDF 页数")

// [P1-5] 流式多图拼接长图（竖向 + 横向）
let stitchV = try imgConv.convert(
    request: ConversionRequest(
        inputURLs: [img1, img2, img3],
        action: ConversionAction(converterID: "image", operationID: "stitch", targetFormat: "jpg", quality: .balanced, extraOptions: ["direction": "vertical"], displayTitle: "竖向拼长图"),
        settings: settings
    ),
    progress: { _, _ in }
)
let stitchedVCG = try ImagePipeline.loadCGImage(from: stitchV.outputURLs[0])
assertCond(stitchedVCG.height > stitchedVCG.width, "流式竖向长图高应大于宽")

let pdfConv = PDFConverter()
let pdfImgs = try pdfConv.convert(
    request: ConversionRequest(
        inputURLs: [pdf1],
        action: ConversionAction(converterID: "pdf", operationID: "toImages", targetFormat: "png", quality: .compact, displayTitle: "PDF 转 PNG"),
        settings: settings
    ),
    progress: { _, _ in }
)
assertCond(pdfImgs.outputURLs.count == 2 && pdfImgs.primaryRevealURL.lastPathComponent == "doc1_PNG", "PDF 转图片自动建同名文件夹")

// [P1-5] 流式多页 PDF 拼长图
let pdfLong = try pdfConv.convert(
    request: ConversionRequest(
        inputURLs: [pdf1],
        action: ConversionAction(converterID: "pdf", operationID: "toLongImage", targetFormat: "jpg", quality: .compact, displayTitle: "PDF 拼长图"),
        settings: settings
    ),
    progress: { _, _ in }
)
let pdfLongCG = try ImagePipeline.loadCGImage(from: pdfLong.outputURLs[0])
assertCond(pdfLongCG.height > pdfLongCG.width * 2, "2 页 PDF 流式长图高宽比正确")

let pdfMerged = try pdfConv.convert(
    request: ConversionRequest(
        inputURLs: [pdf1, pdf2],
        action: ConversionAction(converterID: "pdf", operationID: "mergePDFs", targetFormat: "pdf", displayTitle: "合并 PDF"),
        settings: settings
    ),
    progress: { _, _ in }
)
assertCond(PDFDocument(url: pdfMerged.outputURLs[0])?.pageCount == 3, "多 PDF 合并页数")

// 旋转 90° + 非零 cropBox 比例与 DPI 回归校验
let rotPDFURL = tempDir.appendingPathComponent("rotated_crop.pdf")
let rotDoc = PDFDocument(url: pdf1)!
let rotPage = rotDoc.page(at: 0)!
rotPage.setBounds(CGRect(x: 40, y: 60, width: 200, height: 320), for: .cropBox)
rotPage.rotation = 90
rotDoc.removePage(at: 1)
assertCond(rotDoc.write(to: rotPDFURL), "写出旋转裁剪测试 PDF")
let rotRes = try pdfConv.convert(
    request: ConversionRequest(
        inputURLs: [rotPDFURL],
        action: ConversionAction(converterID: "pdf", operationID: "toImages", targetFormat: "png", quality: .balanced, displayTitle: "旋转 PDF 转 PNG"),
        settings: settings
    ),
    progress: { _, _ in }
)
let rotCG = try ImagePipeline.loadCGImage(from: rotRes.outputURLs[0])
assertCond(rotCG.width > rotCG.height && abs(Double(rotCG.width) / Double(rotCG.height) - 1.6) < 0.01, "旋转 90° CropBox 比例精确回归")

// 96 DPI 扫描件防虚胖回归校验
let scan96PDF = tempDir.appendingPathComponent("scan96.pdf")
do {
    let sw = 794, sh = 1123
    let sCtx = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    sCtx.setFillColor(CGColor(red: 0.92, green: 0.92, blue: 0.92, alpha: 1))
    sCtx.fill(CGRect(x: 0, y: 0, width: sw, height: sh))
    var a4Box = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
    let pCtx = CGContext(consumer: CGDataConsumer(url: scan96PDF as CFURL)!, mediaBox: &a4Box, nil)!
    pCtx.beginPDFPage(nil); pCtx.draw(sCtx.makeImage()!, in: a4Box); pCtx.endPDFPage(); pCtx.closePDF()
}
let scanOrigRes = try pdfConv.convert(
    request: ConversionRequest(
        inputURLs: [scan96PDF],
        action: ConversionAction(converterID: "pdf", operationID: "toImages", targetFormat: "png", quality: .original, displayTitle: "96DPI原图"),
        settings: settings
    ),
    progress: { _, _ in }
)
let scanOrigCG = try ImagePipeline.loadCGImage(from: scanOrigRes.outputURLs[0])
assertCond(abs(scanOrigCG.width - 794) <= 12, "96 DPI 扫描件原图不虚胖回归")

// 双通道 PDF 压缩大幅瘦身回归校验
let heavyPDFURL = tempDir.appendingPathComponent("heavy_scan.pdf")
do {
    let hw = 1400, hh = 1900
    let hCtx = CGContext(data: nil, width: hw, height: hh, bitsPerComponent: 8, bytesPerRow: hw * 4,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let px = hCtx.data!.assumingMemoryBound(to: UInt8.self)
    for y in 0..<hh {
        for x in 0..<hw {
            let off = (y * hw + x) * 4
            px[off] = UInt8((x &* 13 ^ y &* 7) & 0xFF)
            px[off+1] = UInt8((x &+ y) & 0xFF)
            px[off+2] = UInt8((x &* 3 &+ y &* 11) & 0xFF)
            px[off+3] = 255
        }
    }
    var hBox = CGRect(x: 0, y: 0, width: 595, height: 842)
    let pCtx = CGContext(consumer: CGDataConsumer(url: heavyPDFURL as CFURL)!, mediaBox: &hBox, nil)!
    let hImg = hCtx.makeImage()!
    for _ in 0..<2 { pCtx.beginPDFPage(nil); pCtx.draw(hImg, in: hBox); pCtx.endPDFPage() }
    pCtx.closePDF()
}
let origHeavySize = ((try? fm.attributesOfItem(atPath: heavyPDFURL.path)[.size] as? NSNumber)?.int64Value) ?? 0
let pdfComp = try pdfConv.convert(
    request: ConversionRequest(
        inputURLs: [heavyPDFURL],
        action: ConversionAction(converterID: "pdf", operationID: "compress", targetFormat: "pdf", quality: .balanced, displayTitle: "压缩 PDF"),
        settings: settings
    ),
    progress: { _, _ in }
)
let newHeavySize = ((try? fm.attributesOfItem(atPath: pdfComp.outputURLs[0].path)[.size] as? NSNumber)?.int64Value) ?? 0
assertCond(newHeavySize < origHeavySize / 2, "双通道 PDF 压缩应缩小 50%+ 体积")

// Word ↔ PDF & Markdown 全链路回归
let docConv = DocumentConverter()
let mdURL = tempDir.appendingPathComponent("demo.md")
try "# HaloConvert 标题\n\n这是原生 **Swift** 转换测试。".write(to: mdURL, atomically: true, encoding: .utf8)
let mdPDF = try docConv.convert(
    request: ConversionRequest(
        inputURLs: [mdURL],
        action: ConversionAction(converterID: "document", operationID: "mdToPDF", targetFormat: "pdf", displayTitle: "MD 转 PDF"),
        settings: settings
    ),
    progress: { _, _ in }
)
assertCond((PDFDocument(url: mdPDF.outputURLs[0])?.pageCount ?? 0) >= 1, "MD 转 PDF")

let mdDocx = try docConv.convert(
    request: ConversionRequest(
        inputURLs: [mdURL],
        action: ConversionAction(converterID: "document", operationID: "mdToWord", targetFormat: "docx", displayTitle: "MD 转 DOCX"),
        settings: settings
    ),
    progress: { _, _ in }
)
let t0 = Date()
let wordPDF = try docConv.convert(
    request: ConversionRequest(
        inputURLs: [mdDocx.outputURLs[0]],
        action: ConversionAction(converterID: "document", operationID: "wordToPDF", targetFormat: "pdf", displayTitle: "Word 转 PDF"),
        settings: AppSettingsSnapshot(officeEnginePreference: .autoBest)
    ),
    progress: { _, _ in }
)
let elapsed = Date().timeIntervalSince(t0)
assertCond((PDFDocument(url: wordPDF.outputURLs[0])?.pageCount ?? 0) >= 1 && elapsed < 3.0, "Word → PDF 零弹窗极速回归")

// 校验带真实 Word 表格的 DOCX 经由 TextKit 保留表格内容并无弹窗导出 PDF
let styledDir = tempDir.appendingPathComponent("styled_docx_src", isDirectory: true)
try fm.createDirectory(at: styledDir.appendingPathComponent("_rels"), withIntermediateDirectories: true)
try fm.createDirectory(at: styledDir.appendingPathComponent("word"), withIntermediateDirectories: true)
try """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
</Types>
""".write(to: styledDir.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
try """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
</Relationships>
""".write(to: styledDir.appendingPathComponent("_rels/.rels"), atomically: true, encoding: .utf8)
try """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:body>
    <w:p><w:pPr><w:jc w:val="center"/></w:pPr><w:r><w:rPr><w:b/><w:color w:val="C00000"/><w:sz w:val="36"/></w:rPr><w:t>格式保留标题</w:t></w:r></w:p>
    <w:tbl><w:tr><w:tc><w:p><w:r><w:t>表格字段A</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>表格数值B</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
  </w:body>
</w:document>
""".write(to: styledDir.appendingPathComponent("word/document.xml"), atomically: true, encoding: .utf8)
let styledDocx = tempDir.appendingPathComponent("styled_table.docx")
_ = try SafeProcessRunner.run(executablePath: "/usr/bin/zip", arguments: ["-q", "-r", styledDocx.path, "[Content_Types].xml", "_rels", "word"], currentDirectoryURL: styledDir, timeoutSeconds: 10)
let styledPDFRes = try docConv.convert(
    request: ConversionRequest(
        inputURLs: [styledDocx],
        action: ConversionAction(converterID: "document", operationID: "wordToPDF", targetFormat: "pdf", displayTitle: "带表格 Word 转 PDF"),
        settings: settings
    ),
    progress: { _, _ in }
)
let styledPDFText = PDFDocument(url: styledPDFRes.outputURLs[0])?.page(at: 0)?.string ?? ""
assertCond(styledPDFText.contains("格式保留标题") && styledPDFText.contains("表格字段A") && styledPDFText.contains("表格数值B"), "TextKit 引擎应完整保留表格与标题文字")

let pdfDocx = try docConv.convert(
    request: ConversionRequest(
        inputURLs: [pdf1],
        action: ConversionAction(converterID: "document", operationID: "pdfToWord", targetFormat: "docx", displayTitle: "PDF 转 DOCX"),
        settings: settings
    ),
    progress: { _, _ in }
)
assertCond(fm.fileExists(atPath: pdfDocx.outputURLs[0].path), "PDF → Word 原生回归")

// 校验复杂合并单元格表格 + 表头灰底 + 斜向水印 PDF → 原生结构化 DOCX 还原能力
do {
    let complexPDF = tempDir.appendingPathComponent("complex_merged_table.pdf")
    var box = CGRect(x: 0, y: 0, width: 595, height: 842)
    guard let consumer = CGDataConsumer(url: complexPDF as CFURL),
          let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
        throw ConversionError.conversionFailed("无法创建复杂表格测试 PDF")
    }
    ctx.beginPDFPage(nil)

    func drawText(_ s: String, x: CGFloat, y: CGFloat, size: CGFloat, bold: Bool = false, gray: CGFloat = 0.1, alpha: CGFloat = 1.0) {
        let fontName = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let color = CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [gray, gray, gray, alpha])!
        let attr = NSAttributedString(string: s, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: color
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }

    // 表前标题
    drawText("网络规划现状", x: 50, y: 780, size: 16, bold: true)

    // 表格参数（PDF 左下角坐标系）：4 列 x 4 行
    // 列边界 x = [50, 170, 290, 410, 530]
    // 行边界 y（从上到下）= [750, 720, 690, 660, 630]
    // 第 0 行：列 0(设备), 列 1(接口), 列 2-3 跨列合并(End.X SID)
    // 第 1 行：列 0-1 与第 0 行独立；列 2(0/5/0), 列 3(0/5/1)
    // 第 2-3 行：列 0 跨行合并(Y_PE1)
    let xs: [CGFloat] = [50, 170, 290, 410, 530]
    let ys: [CGFloat] = [750, 720, 690, 660, 630]

    // 表头浅灰底纹（前两行）
    ctx.setFillColor(CGColor(red: 0.88, green: 0.88, blue: 0.88, alpha: 1))
    ctx.fill(CGRect(x: xs[0], y: ys[2], width: xs[4] - xs[0], height: ys[0] - ys[2]))

    ctx.setStrokeColor(CGColor(red: 0.65, green: 0.65, blue: 0.65, alpha: 1))
    ctx.setLineWidth(1.0)
    // 横线
    ctx.move(to: CGPoint(x: xs[0], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[0]))
    ctx.move(to: CGPoint(x: xs[0], y: ys[1])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[1]))
    ctx.move(to: CGPoint(x: xs[0], y: ys[2])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[2]))
    // 第 2-3 行之间，列 0 跨行合并所以不画 xs[0]..xs[1] 横线，只画 xs[1]..xs[4]
    ctx.move(to: CGPoint(x: xs[1], y: ys[3])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[3]))
    ctx.move(to: CGPoint(x: xs[0], y: ys[4])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[4]))

    // 竖线
    ctx.move(to: CGPoint(x: xs[0], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[0], y: ys[4]))
    ctx.move(to: CGPoint(x: xs[1], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[1], y: ys[4]))
    ctx.move(to: CGPoint(x: xs[2], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[2], y: ys[4]))
    // 第 0 行列 2-3 跨列合并，所以 xs[3] 竖线从 ys[1] 开始往下画
    ctx.move(to: CGPoint(x: xs[3], y: ys[1])); ctx.addLine(to: CGPoint(x: xs[3], y: ys[4]))
    ctx.move(to: CGPoint(x: xs[4], y: ys[0])); ctx.addLine(to: CGPoint(x: xs[4], y: ys[4]))
    ctx.strokePath()

    // 单元格文字
    drawText("设备", x: 60, y: 730, size: 10, bold: true)
    drawText("接口", x: 180, y: 730, size: 10, bold: true)
    drawText("End.X SID", x: 355, y: 730, size: 10, bold: true)
    drawText("0/5/0", x: 300, y: 700, size: 10)
    drawText("0/5/1", x: 420, y: 700, size: 10)
    drawText("Y_PE1", x: 60, y: 655, size: 10)
    drawText("OA", x: 180, y: 670, size: 10)
    drawText("::10", x: 300, y: 670, size: 10)
    drawText("::20", x: 420, y: 670, size: 10)
    drawText("R&D", x: 180, y: 640, size: 10)
    drawText("::30", x: 300, y: 640, size: 10)
    drawText("::40", x: 420, y: 640, size: 10)

    // 斜向淡灰水印（30度旋转）
    ctx.saveGState()
    ctx.translateBy(x: 200, y: 700)
    ctx.rotate(by: CGFloat.pi / 6.0)
    drawText("内部资料水印", x: 0, y: 0, size: 14, bold: false, gray: 0.85, alpha: 0.3)
    ctx.restoreGState()

    ctx.endPDFPage()
    ctx.closePDF()

    let tableDocxRes = try docConv.convert(
        request: ConversionRequest(
            inputURLs: [complexPDF],
            action: ConversionAction(converterID: "document", operationID: "pdfToWord", targetFormat: "docx", displayTitle: "复杂表格 PDF 转 DOCX"),
            settings: AppSettingsSnapshot(officeEnginePreference: .nativeOnly)
        ),
        progress: { _, _ in }
    )
    let xmlRes = try SafeProcessRunner.run(
        executablePath: "/usr/bin/unzip",
        arguments: ["-p", tableDocxRes.outputURLs[0].path, "word/document.xml"],
        timeoutSeconds: 10
    )
    let docXML = String(data: xmlRes.stdout, encoding: .utf8) ?? ""
    assertCond(docXML.contains("<w:tbl>"), "结构化 PDF→Word 必须生成 OpenXML 真表格 <w:tbl>")
    assertCond(docXML.contains("<w:gridSpan w:val=\"2\"/>"), "必须识别并还原跨列合并单元格 gridSpan=2")
    assertCond(docXML.contains("<w:vMerge w:val=\"restart\"/>") && docXML.contains("<w:vMerge/>"), "必须识别并还原跨行合并单元格 vMerge")
    assertCond(docXML.contains("<w:shd "), "必须保留表头灰底填充底纹")
    let okTitle = docXML.contains("网络规划现状")
    let okEndX = docXML.contains("End.X SID")
    let okYPE1 = docXML.contains("Y_PE1")
    let okRD = docXML.contains("R&amp;D")
    assertCond(okTitle && okEndX && okYPE1 && okRD, "必须完整保留表前标题与表格内各单元格文本（title=\(okTitle), endX=\(okEndX), ype1=\(okYPE1), rd=\(okRD), xmlTail=\(docXML.suffix(1200))）")
    assertCond(!docXML.contains("内部资料水印"), "斜向旋转浅灰水印应被自动过滤，不混入正文")

    // 校验 PDFWatermarkCleaner 矢量无损中转去水印（供 Word 重排前清洗）
    let cleanedPDF = tempDir.appendingPathComponent("complex_cleaned.pdf")
    let cleanRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: complexPDF, destinationURL: cleanedPDF)
    assertCond(cleanRes.didClean && cleanRes.removedStreamBlocks >= 1, "PDFWatermarkCleaner 应识别并剔除内容流中的斜向水印块")
    let cleanedDoc = PDFDocument(url: cleanedPDF)
    let cleanedText = (cleanedDoc?.page(at: 0)?.string ?? "").precomposedStringWithCompatibilityMapping
    assertCond(cleanedDoc?.pageCount == 1, "去水印后 PDF 必须 100% 合法可读且页数不变")
    assertCond(cleanedText.contains("网络规划现状") && cleanedText.contains("End.X SID") && cleanedText.contains("Y_PE1") && cleanedText.contains("R&D"), "去水印绝不能误伤正常标题与表格正文（实际cleanedText=[\(cleanedText)]）")
    assertCond(!cleanedText.contains("内部资料水印"), "去水印后的中转 PDF 必须彻底清除斜向水印文字")

    let plainCleanPDF = tempDir.appendingPathComponent("plain_cleaned.pdf")
    let plainCleanRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: pdf1, destinationURL: plainCleanPDF)
    assertCond(!plainCleanRes.didClean && fm.fileExists(atPath: plainCleanPDF.path), "无水印 PDF 应原样跳过清洗并安全复制到中转目录")

    // 校验独立的 PDFConverter.removeWatermark 动作端到端输出
    let wmActionRes = try pdfConv.convert(
        request: ConversionRequest(
            inputURLs: [complexPDF],
            action: ConversionAction(converterID: "pdf", operationID: "removeWatermark", targetFormat: "pdf", displayTitle: "PDF 智能去水印"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    let wmOutText = (PDFDocument(url: wmActionRes.outputURLs[0])?.page(at: 0)?.string ?? "").precomposedStringWithCompatibilityMapping
    assertCond(fm.fileExists(atPath: wmActionRes.outputURLs[0].path) && wmOutText.contains("网络规划现状") && !wmOutText.contains("内部资料水印"), "独立 PDF 去水印动作必须无损清除水印并保留正文")

    // 校验第三层：截图/扫描型 PDF 内嵌光栅图像浅色水印清洗（保留表格灰底、1px 细线与深色文字，且幂等不误伤照片）
    func makeImageBackedPDF(url: URL, width: Int, height: Int, rgb: [UInt8]) {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4] = rgb[i * 3]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let imgCtx = CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let cgImg = imgCtx.makeImage()!
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let pdfCtx = CGContext(url as CFURL, mediaBox: &box, nil)!
        pdfCtx.beginPDFPage(nil)
        pdfCtx.draw(cgImg, in: box)
        pdfCtx.endPDFPage()
        pdfCtx.closePDF()
    }

    let rw = 320, rh = 240
    var docRGB = [UInt8](repeating: 255, count: rw * rh * 3)
    func setPx(_ buf: inout [UInt8], _ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
        guard x >= 0 && x < rw && y >= 0 && y < rh else { return }
        let idx = (y * rw + x) * 3
        buf[idx] = r; buf[idx + 1] = g; buf[idx + 2] = b
    }
    // 灰底表头 (216)：30px 高 × 280px 宽
    for y in 40..<70 {
        for x in 20..<300 { setPx(&docRGB, x, y, 216, 216, 216) }
    }
    // 表头内深色文字 (38)
    for y in 48..<62 {
        for x in 50..<54 { setPx(&docRGB, x, y, 38, 38, 38) }
    }
    // 1px 浅灰表格横线 (231)：280px 宽
    for x in 20..<300 { setPx(&docRGB, x, 130, 231, 231, 231) }
    // 正文深色块 (38)
    for y in 95..<112 {
        for x in 40..<60 { setPx(&docRGB, x, y, 38, 38, 38) }
    }
    // 四象限浅灰斜向水印笔划 (238，每笔 6px 粗，绝不形成 48px 水平/垂直直线)
    for (ox, oy) in [(30, 10), (190, 10), (40, 155), (200, 165)] {
        for d in 0..<28 {
            for t in 0..<5 {
                setPx(&docRGB, ox + d, oy + d / 2 + t, 238, 238, 238)
            }
        }
    }

    let rasterWMPDF = tempDir.appendingPathComponent("raster_wm.pdf")
    makeImageBackedPDF(url: rasterWMPDF, width: rw, height: rh, rgb: docRGB)
    let rasterCleanedPDF = tempDir.appendingPathComponent("raster_wm_cleaned.pdf")
    let rasterRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: rasterWMPDF, destinationURL: rasterCleanedPDF)
    assertCond(rasterRes.didClean && rasterRes.removedRasterImages == 1, "应识别并清洗内嵌截图中的浅色水印（removedRasterImages=\(rasterRes.removedRasterImages)）")

    // 渲染清洗后的 PDF 逐像素验证：水印变纯白，表头 216、细线 231、深色字 38 完好无损
    if let rDoc = PDFDocument(url: rasterCleanedPDF), let rPage = rDoc.page(at: 0) {
        var outRGBA = [UInt8](repeating: 255, count: rw * rh * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let rCtx = CGContext(data: &outRGBA, width: rw, height: rh, bitsPerComponent: 8, bytesPerRow: rw * 4, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        rCtx.setFillColor(NSColor.white.cgColor)
        rCtx.fill(CGRect(x: 0, y: 0, width: rw, height: rh))
        rPage.draw(with: .mediaBox, to: rCtx)
        func outGray(_ x: Int, _ y: Int) -> Int {
            // Quartz 左下原点 → 翻转 y
            let qy = y
            let idx = (qy * rw + x) * 4
            return (Int(outRGBA[idx]) + Int(outRGBA[idx + 1]) + Int(outRGBA[idx + 2])) / 3
        }
        let wmSample = outGray(45, 19)       // 原 238 水印位置
        let headerSample = outGray(150, 55)  // 原 216 表头底色
        let borderSample = outGray(150, 130) // 原 231 表格 1px 横线
        let textSample = outGray(50, 102)    // 原 38 深色文字
        assertCond(wmSample >= 252, "光栅水印像素应被精准漂白至纯白（实际=\(wmSample)）")
        assertCond(headerSample >= 210 && headerSample <= 222, "表头灰底(216)必须完整保留（实际=\(headerSample)）")
        assertCond(borderSample >= 225 && borderSample <= 236, "1px 表格浅灰细线(231)必须完整保留（实际=\(borderSample)）")
        assertCond(textSample <= 50, "正文深色文字(38)必须完整保留（实际=\(textSample)）")
    } else {
        assertCond(false, "光栅去水印后 PDF 必须可读")
    }

    // 幂等性校验：对已清洗干净的截图 PDF 再次执行去水印必须返回 didClean == false
    let rasterSecondPDF = tempDir.appendingPathComponent("raster_wm_second.pdf")
    let rasterSecondRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: rasterCleanedPDF, destinationURL: rasterSecondPDF)
    assertCond(!rasterSecondRes.didClean, "已清洗干净的截图 PDF 再次去水印不应误触发")

    // 彩色照片保护校验：非白底照片 PDF 绝不能误触发去水印
    var photoRGB = [UInt8](repeating: 0, count: rw * rh * 3)
    for y in 0..<rh {
        for x in 0..<rw {
            let idx = (y * rw + x) * 3
            photoRGB[idx] = UInt8((x * 200) / rw)
            photoRGB[idx + 1] = UInt8((y * 180) / rh)
            photoRGB[idx + 2] = 140
        }
    }
    let photoPDF = tempDir.appendingPathComponent("photo_only.pdf")
    makeImageBackedPDF(url: photoPDF, width: rw, height: rh, rgb: photoRGB)
    let photoCleanPDF = tempDir.appendingPathComponent("photo_clean.pdf")
    let photoRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: photoPDF, destinationURL: photoCleanPDF)
    assertCond(!photoRes.didClean, "彩色照片 PDF 不应误触发白底文档去水印")
}

// 校验 3 档 Office 引擎路由策略与老配置向前兼容解码
do {
    let mockDetected = DetectedOfficeEngines(libreOfficePath: "/usr/local/bin/soffice", homebrewPath: "/usr/local/bin/brew", hasMicrosoftWord: true)
    assertCond(mockDetected.preferredWordToPDFOrder(for: .autoBest) == [.libreOffice, .nativeSwift], "智能无头模式应优先 LibreOffice → 原生")
    assertCond(mockDetected.preferredWordToPDFOrder(for: .microsoftWord) == [.microsoftWord], "手动选择 Word 模式应走 Microsoft Word")
    assertCond(mockDetected.preferredWordToPDFOrder(for: .nativeOnly) == [.nativeSwift], "纯原生模式应仅走内置引擎")
    assertCond(mockDetected.preferredPDFToWordOrder(for: .microsoftWord) == [.microsoftWord], "Word 模式下 PDF→Word 应严格走 Microsoft Word 且不静默回退")
    assertCond(mockDetected.preferredPDFToWordOrder(for: .autoBest) == [.libreOffice, .nativeSwift], "智能无头模式下 PDF→Word 应优先 LibreOffice → 结构化原生")

    // 校验双信号 Stall Watchdog：状态机 + 真机 CPU 活跃自动续期 + 真机静止卡死快速强杀
    var det = StallDetector(stallTimeoutSeconds: 45, hardTimeoutSeconds: 1800, activeCPUThresholdMs: 40)
    assertCond(det.evaluate(sampleInterval: 2, cpuDeltaMs: 10, outputBytesDelta: 0, totalElapsedSeconds: 2) == .idle(seconds: 2), "无活动应累加空闲")
    assertCond(det.evaluate(sampleInterval: 2, cpuDeltaMs: 120, outputBytesDelta: 0, totalElapsedSeconds: 4) == .active && det.idleSeconds == 0, "CPU 活跃应立即清零空闲计时")
    assertCond(det.evaluate(sampleInterval: 2, cpuDeltaMs: 0, outputBytesDelta: 4096, totalElapsedSeconds: 6) == .active && det.idleSeconds == 0, "输出增长应立即续期")
    assertCond(det.evaluate(sampleInterval: 45, cpuDeltaMs: 0, outputBytesDelta: 0, totalElapsedSeconds: 51) == .stalled, "连续 45 秒无进展应精确触发 stalled")

    // 真机验证 1：CPU 持续干活 1.8 秒的子进程，在 stallTimeoutSeconds=0.9 秒下必须被自动续期并圆满完成（绝不误杀！）
    let activeRes = try SafeProcessRunner.runWithWatchdog(
        executablePath: "/bin/sh",
        arguments: ["-c", "i=0; while [ $i -lt 35000 ]; do i=$((i+1)); done; echo ACTIVE_DONE"],
        sampleInterval: 0.3,
        stallTimeoutSeconds: 0.9,
        hardTimeoutSeconds: 15.0,
        activeCPUThresholdMs: 25.0
    )
    assertCond(activeRes.exitCode == 0 && (String(data: activeRes.stdout, encoding: .utf8)?.contains("ACTIVE_DONE") == true), "活跃 CPU 子进程必须自动续期直至完成")

    // 真机验证 2：完全静止 sleep 30 的卡死进程，在 stallTimeoutSeconds=1.2 秒下必须被精准识别并快速强杀
    var stalledTriggered = false
    let tStall = Date()
    do {
        _ = try SafeProcessRunner.runWithWatchdog(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30"],
            sampleInterval: 0.3,
            stallTimeoutSeconds: 1.2,
            hardTimeoutSeconds: 30.0,
            activeCPUThresholdMs: 25.0
        )
    } catch {
        stalledTriggered = true
    }
    let stallElapsed = Date().timeIntervalSince(tStall)
    assertCond(stalledTriggered && stallElapsed < 4.0, "静止卡死进程必须在 stallTimeout 后迅速中止（耗时 \(String(format: "%.2f", stallElapsed))s）")

    // 模拟缺字段的老版本 JSON 配置解码，验证不会崩溃或丢默认项（开机自启默认关闭，语言默认跟随系统）
    let legacyJSON = Data("{\"triggerModifier\":\"control\"}".utf8)
    let decoded = try JSONDecoder().decode(AppSettingsSnapshot.self, from: legacyJSON)
    assertCond(decoded.triggerModifier == .control && decoded.officeEnginePreference == .autoBest && decoded.createSubfolderForMultiOutput == true && decoded.launchAtLogin == false && decoded.appLanguage == .system, "老版本配置 JSON 向前兼容解码且默认值正确")

    // 校验零依赖 i18n 语言解析与中英热切换
    assertCond(L10n.resolveEffectiveLanguage(for: .system, preferredLanguages: ["zh-Hans-CN"]) == .zhHans, "系统中文应解析为简体中文")
    assertCond(L10n.resolveEffectiveLanguage(for: .system, preferredLanguages: ["en-US"]) == .en, "系统英文应解析为 English")
    assertCond(L10n.resolveEffectiveLanguage(for: .en, preferredLanguages: ["zh-Hans-CN"]) == .en, "手动选择 English 应覆盖系统中文")
    L10n.setLanguage(.en)
    assertCond(L10n.t("校验值", "Hash") == "Hash" && L10n.plural(2, zh: "2 张图片", enSingular: "1 Image", enPlural: "2 Images") == "2 Images", "英文模式文案与复数校验")
    L10n.setLanguage(.zhHans)
    assertCond(L10n.t("校验值", "Hash") == "校验值", "切换回简体中文应立即生效")

    // 校验开机自启 LaunchAgent 管理器（在隔离临时目录内测试，不污染宿主 ~/Library/LaunchAgents）
    let fakeAgentsDir = tempDir.appendingPathComponent("FakeLaunchAgents", isDirectory: true)
    assertCond(!LaunchAtLoginManager.isEnabled(in: fakeAgentsDir), "初始开机自启应为关闭状态")
    try LaunchAtLoginManager.setEnabled(true, executablePath: "/Applications/HaloConvert.app/Contents/MacOS/HaloConvert", in: fakeAgentsDir)
    assertCond(LaunchAtLoginManager.isEnabled(in: fakeAgentsDir), "开启开机自启后应生成 LaunchAgent plist")
    let plistData = try Data(contentsOf: LaunchAtLoginManager.plistURL(in: fakeAgentsDir))
    let plistObj = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
    assertCond(plistObj?["Label"] as? String == LaunchAtLoginManager.agentLabel, "plist Label 必须匹配")
    assertCond((plistObj?["RunAtLoad"] as? Bool) == true && (plistObj?["KeepAlive"] as? Bool) == false, "plist 应配置 RunAtLoad=true 且 KeepAlive=false")
    assertCond((plistObj?["ProgramArguments"] as? [String])?.first == "/Applications/HaloConvert.app/Contents/MacOS/HaloConvert", "plist ProgramArguments 必须指向应用路径")
    LaunchAtLoginManager.syncPathIfEnabled(executablePath: "/Users/test/HaloConvert.app/Contents/MacOS/HaloConvert", in: fakeAgentsDir)
    let updatedData = try Data(contentsOf: LaunchAtLoginManager.plistURL(in: fakeAgentsDir))
    let updatedObj = try PropertyListSerialization.propertyList(from: updatedData, options: [], format: nil) as? [String: Any]
    assertCond((updatedObj?["ProgramArguments"] as? [String])?.first == "/Users/test/HaloConvert.app/Contents/MacOS/HaloConvert", "移动应用后 syncPathIfEnabled 应自动更新 plist 路径")
    try LaunchAtLoginManager.setEnabled(false, in: fakeAgentsDir)
    assertCond(!LaunchAtLoginManager.isEnabled(in: fakeAgentsDir), "关闭开机自启后必须彻底移除 plist 零残留")
}

// 若本机已安装 FFmpeg，实测真实 MKV 与 TS 视频的全流程转换（MKV→MP4 无损秒转 / TS→MP4 压缩 / MKV→GIF / TS→M4A / MKV→MP3）
if let ffmpeg = MediaConverter.ffmpegExecutablePath {
    let sampleMKV = tempDir.appendingPathComponent("sample.mkv")
    let sampleTS = tempDir.appendingPathComponent("sample.ts")
    let genMKV = try SafeProcessRunner.run(
        executablePath: ffmpeg,
        arguments: ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                    "-f", "lavfi", "-i", "testsrc=duration=1.2:size=320x240:rate=15",
                    "-f", "lavfi", "-i", "sine=frequency=440:duration=1.2",
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", sampleMKV.path],
        timeoutSeconds: 15
    )
    assertCond(genMKV.exitCode == 0 && fm.fileExists(atPath: sampleMKV.path), "生成测试 MKV 样本失败")
    let genTS = try SafeProcessRunner.run(
        executablePath: ffmpeg,
        arguments: ["-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                    "-i", sampleMKV.path, "-c", "copy", "-f", "mpegts", sampleTS.path],
        timeoutSeconds: 15
    )
    assertCond(genTS.exitCode == 0 && fm.fileExists(atPath: sampleTS.path), "生成测试 TS 样本失败")

    let mediaConv = MediaConverter()
    let mkvNodes = mediaConv.menuNodes(for: [sampleMKV], kind: .videoMedia)
    assertCond(mkvNodes.count == 3, "视频径向菜单应包含 转MP4 / 转GIF / 提取音频 3 大项")

    // 1. MKV → MP4 原画无损秒转封装
    let mkvToMP4 = try mediaConv.convert(
        request: ConversionRequest(
            inputURLs: [sampleMKV],
            action: ConversionAction(converterID: "media", operationID: "toMP4", targetFormat: "mp4", quality: .original, displayTitle: "MKV 转 MP4"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    assertCond(fm.fileExists(atPath: mkvToMP4.outputURLs[0].path) && mkvToMP4.engineUsed.contains("无损"), "MKV 原画转 MP4 应走无损秒转封装（实际引擎：\(mkvToMP4.engineUsed)）")

    // 2. TS → MP4 均衡（1080p 通用）与轻巧（720p HEVC/自动回落）
    let tsToMP4 = try mediaConv.convert(
        request: ConversionRequest(
            inputURLs: [sampleTS],
            action: ConversionAction(converterID: "media", operationID: "toMP4", targetFormat: "mp4", quality: .balanced, displayTitle: "TS 转 MP4 均衡"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    let tsToMP4Compact = try mediaConv.convert(
        request: ConversionRequest(
            inputURLs: [sampleTS],
            action: ConversionAction(converterID: "media", operationID: "toMP4", targetFormat: "mp4", quality: .compact, displayTitle: "TS 转 MP4 轻巧"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    assertCond(fm.fileExists(atPath: tsToMP4.outputURLs[0].path) && fm.fileExists(atPath: tsToMP4Compact.outputURLs[0].path), "TS 转 MP4 均衡与轻巧输出均应存在")

    // 3. MKV → GIF 调色板动图
    let mkvToGIF = try mediaConv.convert(
        request: ConversionRequest(
            inputURLs: [sampleMKV],
            action: ConversionAction(converterID: "media", operationID: "toGIF", targetFormat: "gif", quality: .compact, displayTitle: "MKV 转 GIF"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    assertCond(fm.fileExists(atPath: mkvToGIF.outputURLs[0].path), "MKV 转 GIF 动图应成功生成")

    // 4. TS → M4A 与 MKV → MP3 音频提取
    let tsToM4A = try mediaConv.convert(
        request: ConversionRequest(
            inputURLs: [sampleTS],
            action: ConversionAction(converterID: "media", operationID: "extractAudio", targetFormat: "m4a", displayTitle: "TS 提取 M4A"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    let mkvToMP3 = try mediaConv.convert(
        request: ConversionRequest(
            inputURLs: [sampleMKV],
            action: ConversionAction(converterID: "media", operationID: "extractAudio", targetFormat: "mp3", displayTitle: "MKV 提取 MP3"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    assertCond(fm.fileExists(atPath: tsToM4A.outputURLs[0].path) && fm.fileExists(atPath: mkvToMP3.outputURLs[0].path), "TS 提取 M4A 与 MKV 提取 MP3 均应成功")

    // 校验免 sudo 本地导入 ffmpeg 的边界拦截（拒绝压缩包与非 ffmpeg 伪文件）与合法二进制导入
    let fakeZip = tempDir.appendingPathComponent("ffmpeg.zip")
    try Data("PK".utf8).write(to: fakeZip)
    var rejectedZip = false
    do { _ = try OfficeEngineDetector.installImportedFFmpeg(from: fakeZip, targetDirectory: tempDir.appendingPathComponent("bin_test")) } catch { rejectedZip = true }
    assertCond(rejectedZip, "导入 .zip 压缩包必须被友好拦截并提示先解压")

    let fakeBin = tempDir.appendingPathComponent("not_ffmpeg")
    try Data("#!/bin/sh\necho hello\n".utf8).write(to: fakeBin)
    var rejectedFake = false
    do { _ = try OfficeEngineDetector.installImportedFFmpeg(from: fakeBin, targetDirectory: tempDir.appendingPathComponent("bin_test")) } catch { rejectedFake = true }
    assertCond(rejectedFake, "导入非 ffmpeg 伪文件必须被 -version 校验拦截")

    let importedDest = try OfficeEngineDetector.installImportedFFmpeg(
        from: URL(fileURLWithPath: ffmpeg),
        targetDirectory: tempDir.appendingPathComponent("bin_valid")
    )
    assertCond(fm.isExecutableFile(atPath: importedDest.path), "导入合法 ffmpeg 后应具备可执行权限并落在目标 bin 目录")
    print("✓ [视频扩展] 真实 MKV/TS 全流程回归（原画无损转 MP4 / 压缩 MP4 / 调色板 GIF / 提取 M4A & MP3 / 免 sudo 导入校验）通过")
}

// 校验文件校验值模块（MD5 / SHA-1 / SHA-256 / SHA-512 标准向量、空文件、任意后缀菜单入口与官方值比对）
do {
    let abcFile = tempDir.appendingPathComponent("vector_abc.dmg")
    try Data("abc".utf8).write(to: abcFile)
    let nodes = DefaultConverterRegistry.make().menuNodes(for: [abcFile])
    assertCond(nodes.count == 1 && nodes[0].id == "utility.checksum" && nodes[0].isLeaf, "任意非转换后缀单文件（如 .dmg）应开放「校验值」叶子节点")

    let checksumConv = ChecksumConverter()
    let res = try checksumConv.convert(
        request: ConversionRequest(
            inputURLs: [abcFile],
            action: ConversionAction(converterID: "checksum", operationID: "computeChecksums", targetFormat: "checksum", displayTitle: "计算校验值"),
            settings: settings
        ),
        progress: { _, _ in }
    )
    guard let report = res.checksumReport else {
        assertCond(false, "校验值任务必须返回 FileChecksumReport")
        exit(1)
    }
    assertCond(report.md5 == "900150983cd24fb0d6963f7d28e17f72", "MD5(\"abc\") 必须精确匹配标准向量")
    assertCond(report.sha1 == "a9993e364706816aba3e25717850c26c9cd0d89d", "SHA-1(\"abc\") 必须精确匹配标准向量")
    assertCond(report.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256(\"abc\") 必须精确匹配标准向量")
    assertCond(report.sha512 == "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f", "SHA-512(\"abc\") 必须精确匹配标准向量")
    assertCond(report.matchedAlgorithm(for: "  BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD \n") == "SHA-256", "比对官方值应忽略大小写与空白并精准返回匹配算法")
    assertCond(report.matchedAlgorithm(for: "0000deadbeef") == nil, "不匹配的哈希必须返回 nil")
    assertCond(report.formattedCopyText().contains("vector_abc.dmg") && report.formattedCopyText().contains(report.sha256), "总复制文本应包含文件名与全部哈希")

    // 空文件（0 字节）边界测试
    let emptyFile = tempDir.appendingPathComponent("empty.bin")
    try Data().write(to: emptyFile)
    let emptyReport = try ChecksumConverter.computeReport(for: emptyFile)
    assertCond(emptyReport.md5 == "d41d8cd98f00b204e9800998ecf8427e" && emptyReport.fileSizeBytes == 0, "空文件 MD5 必须准确")

    // 校验 ChecksumPanelViewModel 点击「完成」回调关闭行为
    let vm = ChecksumPanelViewModel(report: report)
    var closed = false
    vm.onClose = { closed = true }
    vm.finishAndCopyAll()
    assertCond(closed, "点击「完成」必须执行复制并触发关闭回调")
    print("✓ [校验值] MD5 / SHA-1 / SHA-256 / SHA-512 标准向量、空文件、任意后缀入口与比对测试通过")
}

// ==================== P2 专项回归测试（路径安全 / 非普通文件 / 自启隔离 / 取消反注册 / Markdown XSS / 空白 PDF 拦截） ====================
do {
    // P2-1: 非普通文件与软链校验
    let regularSrc = tempDir.appendingPathComponent("p2_regular.txt")
    try Data("halo-p2".utf8).write(to: regularSrc)
    let goodLink = tempDir.appendingPathComponent("p2_good_link.txt")
    try? fm.removeItem(at: goodLink)
    try fm.createSymbolicLink(at: goodLink, withDestinationURL: regularSrc)
    let brokenLink = tempDir.appendingPathComponent("p2_broken_link.txt")
    try? fm.removeItem(at: brokenLink)
    try fm.createSymbolicLink(at: brokenLink, withDestinationURL: tempDir.appendingPathComponent("does_not_exist.txt"))

    let filtered = FileClassifier.validRegularFiles(from: [
        URL(string: "https://example.com/a.png")!,
        URL(fileURLWithPath: "/dev/null"),
        tempDir,
        brokenLink,
        goodLink
    ])
    assertCond(filtered.count == 1 && filtered[0].lastPathComponent == "p2_good_link.txt", "validRegularFiles 必须过滤非本地URL/设备节点/目录/悬空软链，仅放行指向普通文件的软链")

    var rejectedDevNull = false
    do { _ = try ChecksumConverter.computeReport(for: URL(fileURLWithPath: "/dev/null")) } catch { rejectedDevNull = true }
    assertCond(rejectedDevNull, "ChecksumConverter 必须拒绝 /dev/null 等非普通文件")
    let linkReport = try ChecksumConverter.computeReport(for: goodLink)
    assertCond(linkReport.fileSizeBytes == 7, "ChecksumConverter 应按软链目标真实读取字节数报告文件大小（实际 \(linkReport.fileSizeBytes)）")

    // P2-2: 路径净化、大小写不敏感保留锁与登记目录防误删
    let p2Dir = tempDir.appendingPathComponent("p2_paths", isDirectory: true)
    try fm.createDirectory(at: p2Dir, withIntermediateDirectories: true)
    let safeDotDot = OutputPathResolver.uniqueFileURL(in: p2Dir, baseName: "..", suffix: "../bad", extension: ".pdf/")
    assertCond(safeDotDot.deletingLastPathComponent().standardizedFileURL == p2Dir.standardizedFileURL, "baseName='..' 绝不能逃逸出目标目录")
    assertCond(safeDotDot.lastPathComponent.hasPrefix("output_") && safeDotDot.pathExtension == "pdf", "baseName='..' 应净化为 output 且扩展名应剔除斜杠（实际 \(safeDotDot.lastPathComponent)）")
    OutputPathResolver.releaseReservation(for: safeDotDot)
    let safeSingleDot = OutputPathResolver.uniqueFileURL(in: p2Dir, baseName: ".", suffix: nil, extension: "")
    assertCond(safeSingleDot.lastPathComponent == "output", "baseName='.' 且空扩展名时应净化为 output（无尾随点）")
    OutputPathResolver.releaseReservation(for: safeSingleDot)

    let caseA = OutputPathResolver.uniqueFileURL(in: p2Dir, baseName: "Report", extension: "pdf")
    let caseB = OutputPathResolver.uniqueFileURL(in: p2Dir, baseName: "report", extension: "pdf")
    assertCond(caseA.lastPathComponent.lowercased() != caseB.lastPathComponent.lowercased(), "并发保留锁必须大小写不敏感，防止 APFS 卷落盘碰撞")
    OutputPathResolver.releaseReservation(for: caseA)
    OutputPathResolver.releaseReservation(for: caseB)

    let userFolder = tempDir.appendingPathComponent("user_precious_dir", isDirectory: true)
    try fm.createDirectory(at: userFolder, withIntermediateDirectories: true)
    OutputPathResolver.rollbackFailedOutput(createdDirectory: userFolder)
    assertCond(fm.fileExists(atPath: userFolder.path), "未通过 uniqueOutputFolder 登记的用户目录绝不能被 rollbackFailedOutput 删除")
    let registeredDir = try OutputPathResolver.uniqueOutputFolder(near: regularSrc, folderName: "p2_registered_out")
    assertCond(fm.fileExists(atPath: registeredDir.path), "登记新建目录应存在")
    OutputPathResolver.rollbackFailedOutput(createdDirectory: registeredDir)
    assertCond(!fm.fileExists(atPath: registeredDir.path), "登记新建目录在失败回滚时应被彻底清理")

    // P2-4: LaunchAtLogin 拦截 App Translocation 且同路径 syncPathIfEnabled 幂等不重写
    let loginDir = tempDir.appendingPathComponent("p2_login", isDirectory: true)
    var rejectedTransloc = false
    do {
        try LaunchAtLoginManager.setEnabled(true, executablePath: "/private/var/folders/xx/AppTranslocation/ABC/d/HaloConvert.app/Contents/MacOS/HaloConvert", in: loginDir)
    } catch {
        rejectedTransloc = true
    }
    assertCond(rejectedTransloc, "App Translocation 临时隔离路径必须禁止写入开机自启 plist")
    try LaunchAtLoginManager.setEnabled(true, executablePath: "/Applications/HaloConvert.app/Contents/MacOS/HaloConvert", in: loginDir)
    let plistFile = LaunchAtLoginManager.plistURL(in: loginDir)
    let pastDate = Date(timeIntervalSinceNow: -3600)
    try fm.setAttributes([.modificationDate: pastDate], ofItemAtPath: plistFile.path)
    LaunchAtLoginManager.syncPathIfEnabled(executablePath: "/Applications/HaloConvert.app/Contents/MacOS/HaloConvert", in: loginDir)
    let mtimeAfter = (try fm.attributesOfItem(atPath: plistFile.path)[.modificationDate] as? Date) ?? Date()
    assertCond(abs(mtimeAfter.timeIntervalSince(pastDate)) < 2.0, "路径未变化时 syncPathIfEnabled 不得重写 plist")

    // P2-5: CancellationToken 回调反注册
    let cTok = CancellationToken()
    var firedRemoved = false
    var firedKept = false
    let removedID = cTok.onCancel { firedRemoved = true }
    _ = cTok.onCancel { firedKept = true }
    cTok.removeHandler(removedID)
    cTok.cancel()
    assertCond(!firedRemoved && firedKept, "removeHandler 后已反注册的取消回调不得被触发")

    // P2-7: Markdown HTML XSS 过滤
    let xssHTML = DocxNativeEngine.markdownToHTML(
        markdown: "[bad](javascript:alert(1)) [tab](java\tscript:alert(2)) [data](data:text/html,hi) [ok](https://example.com) [rel](docs/a.html) \"q\"",
        title: "A\"B"
    )
    assertCond(!xssHTML.contains("javascript:") && !xssHTML.contains("data:text/html"), "Markdown 转 HTML 必须拦截 javascript:/data: 等危险协议链接")
    assertCond(xssHTML.contains("href=\"https://example.com\"") && xssHTML.contains("href=\"docs/a.html\"") && xssHTML.contains("&quot;"), "合法链接与引号转义必须完整保留")

    // P2-8: 无文本 PDF 在关闭 OCR 时应明确报错而非静默写出空 TXT
    let blankPDF = tempDir.appendingPathComponent("p2_blank.pdf")
    var blankBox = CGRect(x: 0, y: 0, width: 200, height: 200)
    let blankCtx = CGContext(blankPDF as CFURL, mediaBox: &blankBox, nil)!
    blankCtx.beginPDFPage(nil)
    blankCtx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    blankCtx.fill(blankBox)
    blankCtx.endPDFPage()
    blankCtx.closePDF()
    var rejectedBlankText = false
    do {
        _ = try pdfConv.convert(
            request: ConversionRequest(
                inputURLs: [blankPDF],
                action: ConversionAction(converterID: "pdf", operationID: "toText", targetFormat: "txt", displayTitle: "空白PDF提文字"),
                settings: AppSettingsSnapshot(enableOCRForScannedPDF: false)
            ),
            progress: { _, _ in }
        )
    } catch {
        rejectedBlankText = true
    }
    assertCond(rejectedBlankText, "无文本层 PDF 在关闭 OCR 时必须友好报错而非静默保存 0 字节文件")

    // 回归防线：白底 PDF 含极小面积彩色元素（如 < 0.5% 红章/蓝标题）转图片（均衡/轻巧）与灰度检测均必须 100% 保留彩色
    let accentColorPDF = tempDir.appendingPathComponent("p2_small_color_accent.pdf")
    var accentBox = CGRect(x: 0, y: 0, width: 595, height: 842)
    let accentCtx = CGContext(accentColorPDF as CFURL, mediaBox: &accentBox, nil)!
    accentCtx.beginPDFPage(nil)
    accentCtx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    accentCtx.fill(accentBox)
    // 仅占整页面积 ~0.2% 的红色小印章块
    accentCtx.setFillColor(CGColor(red: 0.90, green: 0.12, blue: 0.12, alpha: 1))
    accentCtx.fill(CGRect(x: 280, y: 400, width: 32, height: 32))
    accentCtx.endPDFPage()
    accentCtx.closePDF()

    let colorOutDir = tempDir.appendingPathComponent("p2_color_pdf_out", isDirectory: true)
    try fm.createDirectory(at: colorOutDir, withIntermediateDirectories: true)
    let balancedImgs = try PDFUtilities.exportPDFToImages(
        pdfURL: accentColorPDF,
        outputDirectory: colorOutDir,
        format: "png",
        quality: .balanced,
        progress: { _, _ in }
    )
    let compactImgs = try PDFUtilities.exportPDFToImages(
        pdfURL: accentColorPDF,
        outputDirectory: colorOutDir,
        format: "jpg",
        quality: .compact,
        progress: { _, _ in }
    )
    for imgURL in [balancedImgs[0], compactImgs[0]] {
        let loaded = try ImagePipeline.loadCGImage(from: imgURL)
        assertCond(loaded.colorSpace?.model == .rgb, "彩色 PDF 导出图片绝不能变成黑白灰度（\(imgURL.lastPathComponent)）")
        // 检查画面中部红章像素确实仍为鲜红色
        var px = [UInt8](repeating: 0, count: 4)
        let probeCtx = CGContext(
            data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let cropX = Int(Double(loaded.width) * (296.0 / 595.0))
        let cropY = Int(Double(loaded.height) * ((842.0 - 416.0) / 842.0))
        if let cropped = loaded.cropping(to: CGRect(x: cropX, y: cropY, width: 1, height: 1)) {
            probeCtx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        assertCond(Int(px[0]) > 180 && Int(px[1]) < 90 && Int(px[2]) < 90, "导出图片中红色小印章必须保持红色而非灰色（RGB=\(px[0]),\(px[1]),\(px[2])）")
    }
    if let accentDoc = PDFDocument(url: accentColorPDF), let accentPage = accentDoc.page(at: 0) {
        let renderedAccent = try PDFUtilities.renderPage(accentPage, dpi: 150)
        let checkedAccent = PDFUtilities.convertToGrayscaleIfMonochrome(renderedAccent)
        assertCond(checkedAccent.colorSpace?.model == .rgb, "convertToGrayscaleIfMonochrome 对小面积彩色页也必须保留 RGB 全彩")
    }
    if let blankDoc = PDFDocument(url: blankPDF), let blankPage = blankDoc.page(at: 0) {
        let renderedBlank = try PDFUtilities.renderPage(blankPage, dpi: 150)
        let checkedBlank = PDFUtilities.convertToGrayscaleIfMonochrome(renderedBlank)
        assertCond(checkedBlank.colorSpace?.model == .monochrome, "纯黑白无彩页在深度压缩灰度优化中仍应正确识别为单色")
    }

    print("✓ [P2 专项] 非普通文件拦截 / 路径防穿越与防误删 / AppTranslocation 拦截 / 取消反注册 / Markdown XSS / 空白 PDF / 彩色 PDF 导出保真校验通过")
}

// ==================== 阶段 1 Must-Fix 专项回归测试（嵌套 q...Q 防清页 / JPEG 去水印 / HUD 状态机 / Zip Bomb） ====================
do {
    // 1. 嵌套外层 q...Q 包裹前置低透明水印 + 正文，绝不能把整页正文清空；同时验证内联 /ExtGState << /GS0 << /ca 0.2 >> >> 精准识别 /GS0
    func makeMinimalRawPDF(contentStream: String, extGState: String) -> Data {
        let obj1 = "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
        let obj2 = "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
        let obj3 = "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /F1 4 0 R >> /ExtGState \(extGState) >> /Contents 5 0 R >>\nendobj\n"
        let obj4 = "4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n"
        let streamBytes = Data(contentStream.utf8)
        let obj5 = "5 0 obj\n<< /Length \(streamBytes.count) >>\nstream\n\(contentStream)\nendstream\nendobj\n"
        var out = "%PDF-1.4\n"
        let objs = [obj1, obj2, obj3, obj4, obj5]
        var offsets: [Int] = []
        for o in objs {
            offsets.append(out.utf8.count)
            out += o
        }
        let xrefPos = out.utf8.count
        out += "xref\n0 \(objs.count + 1)\n0000000000 65535 f \n"
        for off in offsets {
            out += String(format: "%010d 00000 n \n", off)
        }
        out += "trailer\n<< /Size \(objs.count + 1) /Root 1 0 R >>\nstartxref\n\(xrefPos)\n%%EOF\n"
        return Data(out.utf8)
    }

    let nestedStream = "q q /GS0 gs 0.866 0.5 -0.5 0.866 50 150 cm BT /F1 18 Tf 0 0 Td (SECRET_WM) Tj ET Q BT /F1 12 Tf 50 220 Td (KEEP_BODY_TEXT) Tj ET Q"
    let nestedPDF = tempDir.appendingPathComponent("mustfix_nested_q.pdf")
    try makeMinimalRawPDF(contentStream: nestedStream, extGState: "<< /GS0 << /Type /ExtGState /ca 0.2 >> >>").write(to: nestedPDF)
    let nestedCleaned = tempDir.appendingPathComponent("mustfix_nested_q_cleaned.pdf")
    let nestedRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: nestedPDF, destinationURL: nestedCleaned, enableRasterImageCleaning: false)
    let nestedText = PDFDocument(url: nestedCleaned)?.page(at: 0)?.string ?? ""
    assertCond(nestedRes.didClean && !nestedText.contains("SECRET_WM") && nestedText.contains("KEEP_BODY_TEXT"), "外层 q...Q 包裹前置水印时，必须仅删水印而完整保留正文（实际文本：[\(nestedText)]）")

    // 2. 畸形超大 /Width /Height 图像 PDF 绝不触发整数溢出崩溃
    let overflowPDF = tempDir.appendingPathComponent("mustfix_overflow_img.pdf")
    let ovObj = "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << /XObject << /Im0 4 0 R >> >> >>\nendobj\n4 0 obj\n<< /Type /XObject /Subtype /Image /Width 4000000000 /Height 4000000000 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length 3 >>\nstream\nABC\nendstream\nendobj\nxref\n0 5\n0000000000 65535 f \n0000000009 00000 n \n0000000058 00000 n \n0000000115 00000 n \n0000000222 00000 n \ntrailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n388\n%%EOF\n"
    try Data(ovObj.utf8).write(to: overflowPDF)
    let overflowOut = tempDir.appendingPathComponent("mustfix_overflow_out.pdf")
    _ = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: overflowPDF, destinationURL: overflowOut)
    assertCond(fm.fileExists(atPath: overflowOut.path), "畸形超大宽高图像字典必须安全跳过而不崩溃")

    // 3. JPEG (DCTDecode) 图像水印清洗在 -O 优化下安全执行且不崩不花
    let jw = 240, jh = 180
    let jCtx = CGContext(data: nil, width: jw, height: jh, bitsPerComponent: 8, bytesPerRow: jw * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    jCtx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    jCtx.fill(CGRect(x: 0, y: 0, width: jw, height: jh))
    jCtx.setFillColor(CGColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1))
    jCtx.fill(CGRect(x: 30, y: 80, width: 20, height: 18))
    jCtx.setFillColor(CGColor(red: 0.93, green: 0.93, blue: 0.93, alpha: 1))
    for (ox, oy) in [(25, 15), (145, 15), (25, 130), (145, 130)] {
        jCtx.fill(CGRect(x: ox, y: oy, width: 22, height: 6))
    }
    let jpegData = NSMutableData()
    let jDest = CGImageDestinationCreateWithData(jpegData, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(jDest, jCtx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    assertCond(CGImageDestinationFinalize(jDest), "生成测试 JPEG 应成功")
    let jpegStreamCG = CGImage(jpegDataProviderSource: CGDataProvider(data: jpegData as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    let dctPDF = tempDir.appendingPathComponent("mustfix_dct_wm.pdf")
    var dctBox = CGRect(x: 0, y: 0, width: jw, height: jh)
    let dctCtx = CGContext(dctPDF as CFURL, mediaBox: &dctBox, nil)!
    dctCtx.beginPDFPage(nil)
    dctCtx.draw(jpegStreamCG, in: dctBox)
    dctCtx.endPDFPage()
    dctCtx.closePDF()
    let dctOut = tempDir.appendingPathComponent("mustfix_dct_wm_out.pdf")
    let dctRes = PDFWatermarkCleaner.prepareCleanPDF(sourceURL: dctPDF, destinationURL: dctOut)
    assertCond(dctRes.didClean && dctRes.removedRasterImages == 1 && (PDFDocument(url: dctOut)?.pageCount ?? 0) == 1, "DCTDecode JPEG 水印清洗必须在 -O 下安全完成并输出合法 PDF")

    // 4. ProgressHUD 状态机：防幽灵任务复活 + 并发任务不得冲掉失败横幅
    let hud = ProgressHUDController()
    let idA = UUID(), idB = UUID()
    hud.beginTask(taskID: idA, title: "任务A", queuedCount: 1)
    hud.showCancelled(taskID: idA, title: "任务A")
    hud.updateProgress(taskID: idA, title: "任务A", detail: "迟到的进度", progress: 0.5, queuedCount: 1)
    assertCond(hud.trackedRunningTaskCount == 0, "已取消任务的迟到 updateProgress 绝不能重新插回 runningTasks 复活")
    if case .cancelled = hud.currentState {} else {
        assertCond(false, "已取消任务迟到进度绝不能把 .cancelled 覆写回 .running")
    }
    hud.beginTask(taskID: idA, title: "任务A", queuedCount: 2)
    hud.beginTask(taskID: idB, title: "任务B", queuedCount: 2)
    hud.showFailure(taskID: idA, title: "任务A 失败", reason: "模拟错误")
    hud.updateProgress(taskID: idB, title: "任务B", detail: "50%", progress: 0.5, queuedCount: 1)
    if case .failure(let t, _) = hud.currentState, t == "任务A 失败" {} else {
        assertCond(false, "并发任务 B 的 updateProgress 绝不能冲掉任务 A 正在展示的失败横幅")
    }
    hud.dismiss()

    // 5. DocxNativeEngine.parseDocx Zip Bomb（> 50 MB 声明 XML）必须直接报错拒绝，绝不回落 textutil
    let bombDir = tempDir.appendingPathComponent("mustfix_zipbomb_src", isDirectory: true)
    let bombWordDir = bombDir.appendingPathComponent("word", isDirectory: true)
    try fm.createDirectory(at: bombWordDir, withIntermediateDirectories: true)
    // 52 MB 全空格 XML，经 zip 高压缩后仅约 50 KB，瞬间生成
    let bigSpaces = Data(repeating: 0x20, count: 52 * 1024 * 1024)
    try bigSpaces.write(to: bombWordDir.appendingPathComponent("document.xml"))
    let bombDocx = tempDir.appendingPathComponent("mustfix_bomb.docx")
    let zipBombRes = try SafeProcessRunner.run(
        executablePath: "/usr/bin/zip",
        arguments: ["-q", "-r", bombDocx.path, "word"],
        currentDirectoryURL: bombDir,
        timeoutSeconds: 20
    )
    assertCond(zipBombRes.exitCode == 0, "构造测试 Zip Bomb 应成功")
    var rejectedBomb = false
    do {
        _ = try DocxNativeEngine.parseDocx(url: bombDocx)
    } catch {
        rejectedBomb = true
    }
    assertCond(rejectedBomb, "parseDocx 对 > 50 MB 的 DOCX Zip Bomb 必须直接抛错拦截，绝不回落 textutil")
    print("✓ [阶段1 Must-Fix] 嵌套 q...Q 防清页 / 内联 GS 正则 / 畸形宽高防溢出 / JPEG DCT 安全清洗 / HUD 状态机 / Zip Bomb 预检拦截全部通过")
}

// ==================== 阶段 2 Should-Fix 专项回归测试（成功目录解绑 / run 取消强杀 / HaloWordTemp 清扫 / 快速摘要） ====================
do {
    // 1. OutputPathResolver.confirmOutputDirectory：成功完成后的子目录立即移出回滚白名单，后续误调用 rollbackFailedOutput 不得删除用户成果
    let confirmSrc = tempDir.appendingPathComponent("phase2_confirm.png")
    try Data("ok".utf8).write(to: confirmSrc)
    let confirmedDir = try OutputPathResolver.uniqueOutputFolder(near: confirmSrc, folderName: "phase2_confirmed_out")
    assertCond(fm.fileExists(atPath: confirmedDir.path), "新建输出子目录应存在")
    OutputPathResolver.confirmOutputDirectory(confirmedDir)
    OutputPathResolver.rollbackFailedOutput(createdDirectory: confirmedDir)
    assertCond(fm.fileExists(atPath: confirmedDir.path), "confirmOutputDirectory 后该目录不得再被 rollbackFailedOutput 删除")

    // 2. SafeProcessRunner.run 取消令牌应立刻终止进程组并返回 .cancelled（验证统一 spawnProcess 与 pipeDrain.abort）
    let runCancelTok = CancellationToken()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
        runCancelTok.cancel()
    }
    let tCancel = Date()
    var runCancelled = false
    do {
        _ = try SafeProcessRunner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30"],
            timeoutSeconds: 15.0,
            cancellationToken: runCancelTok
        )
    } catch ConversionError.cancelled {
        runCancelled = true
    } catch {}
    let cancelElapsed = Date().timeIntervalSince(tCancel)
    assertCond(runCancelled && cancelElapsed < 2.5, "SafeProcessRunner.run 收到取消令牌后应迅速终止并返回 .cancelled（耗时 \(String(format: "%.2f", cancelElapsed))s）")

    // 3. TempWorkspaceCleaner 必须清扫残留的 HaloWordTemp_* 临时目录
    let staleWordDir = fm.temporaryDirectory.appendingPathComponent("HaloWordTemp_test_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: staleWordDir, withIntermediateDirectories: true)
    TempWorkspaceCleaner.cleanupStaleTempItems()
    assertCond(!fm.fileExists(atPath: staleWordDir.path), "TempWorkspaceCleaner 必须自动清扫残留的 HaloWordTemp_* 目录")

    // 4. FileClassifier.hubSummary(for:includeSize:false) 无需 stat 文件即可生成多选快速摘要
    let ghostURLs = (1...25).map { tempDir.appendingPathComponent("ghost_\($0).png") }
    let quickSum = FileClassifier.hubSummary(for: ghostURLs, includeSize: false)
    assertCond(quickSum.badge == "×25" && !quickSum.subtitle.isEmpty, "includeSize: false 应返回非空多选快速占位摘要")
    print("✓ [阶段2 Should-Fix] 成功目录解绑 / SafeProcessRunner 取消强杀 / HaloWordTemp 清扫 / 快速摘要回归通过")
}

print("✓ [回归] 全部 6 大核心功能模块（图片/流式长图/PDF/旋转90°/96DPI防虚胖/双通道压缩/Word↔PDF/Markdown）零回归通过")
print("🎉 P0 + P1 + P2 全部审计加固项与核心回归测试 100% 通过！")
EOF

swiftc -sdk "$SDK" -target "$TARGET_TRIPLE" -I "$BUILD_MOD_DIR" \
  "$RUNNER_SRC" \
  "$BUILD_MOD_DIR/HaloCore.o" \
  "$BUILD_MOD_DIR/HaloConverters.o" \
  "$BUILD_MOD_DIR/HaloEventMonitor.o" \
  "$BUILD_MOD_DIR/HaloRadialUI.o" \
  -framework AppKit -framework SwiftUI -framework PDFKit -framework Quartz -framework Vision \
  -framework AVFoundation -framework CoreText -framework ImageIO -framework CoreGraphics \
  -framework CoreImage -framework ApplicationServices -framework CryptoKit \
  -o "$RUNNER_BIN"

"$RUNNER_BIN"
