import AppKit
import Darwin
import HaloCore

// 强制单实例锁：防止重复启动注册多个全局 CGEventTap 相互抢夺鼠标事件
let instanceLock = SingleInstanceLock(identifier: "com.haloconvert.macos")
guard instanceLock.tryAcquire() else {
    // 已有实例运行，直接安静退出
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate(instanceLock: instanceLock)
app.delegate = delegate
app.setActivationPolicy(.accessory) // 菜单栏常驻应用，不占用 Dock 图标

// 注册 SIGTERM / SIGINT 信号源，确保通过终端 kill 时即便存在模态窗口也能优雅清理并彻底退出
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
var isShuttingDown = false
let gracefulShutdown: () -> Void = {
    guard !isShuttingDown else { return }
    isShuttingDown = true
    sigTermSource.cancel()
    sigIntSource.cancel()
    if NSApp.modalWindow != nil {
        NSApp.abortModal()
    }
    delegate.performGracefulCleanup()
    NSApp.terminate(nil)
    // 若 AppKit 因模态会话拒绝 terminate，1 秒后强制安全退出，绝不残留僵尸进程
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
        exit(0)
    }
}
sigTermSource.setEventHandler(handler: gracefulShutdown)
sigIntSource.setEventHandler(handler: gracefulShutdown)
sigTermSource.resume()
sigIntSource.resume()

app.run()
