import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import TelemetryCore

/// 内核电源断言类型抽象（隔离 IOKit，避免单元测试触碰本机真实 `powerd`）。
enum WakeAssertionKind: String, Equatable, Sendable {
    case preventUserIdleSystemSleep = "PreventUserIdleSystemSleep"
    case preventUserIdleDisplaySleep = "PreventUserIdleDisplaySleep"
}

protocol WakeAssertionManaging: Sendable {
    func create(kind: WakeAssertionKind, name: String, timeoutSeconds: Int) -> UInt32?
    func release(_ id: UInt32)
}

struct SystemWakeAssertionManager: WakeAssertionManaging {
    func create(kind: WakeAssertionKind, name: String, timeoutSeconds: Int) -> UInt32? {
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithDescription(
            kind.rawValue as CFString,
            "BatteryArchive: \(name)" as CFString,
            nil,
            nil,
            nil,
            Double(max(0, timeoutSeconds)),
            "TimeoutActionRelease" as CFString,
            &id
        )
        return result == kIOReturnSuccess ? id : nil
    }

    func release(_ id: UInt32) {
        _ = IOPMAssertionRelease(id)
    }
}

/// 进程级 App Nap 豁免凭证边界：主应用为 LSUIElement，无可见窗口时若不持有 activity，
/// macOS 会节流合盖心跳或有限时长到期定时器；仅使用 `.userInitiatedAllowingIdleSystemSleep`
/// 禁用 App Nap，不施加更激进的 `.latencyCritical` 调度优先级。
protocol ProcessActivityManaging: Sendable {
    func beginActivity(reason: String) -> NSObjectProtocol
    func endActivity(_ token: NSObjectProtocol)
}

struct SystemProcessActivityManager: ProcessActivityManaging {
    func beginActivity(reason: String) -> NSObjectProtocol {
        ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: reason
        )
    }

    func endActivity(_ token: NSObjectProtocol) {
        ProcessInfo.processInfo.endActivity(token)
    }
}

/// 异步触发显示器息屏（后台执行带 3s 超时控制，绝不在 MainActor 阻塞）。
protocol DisplaySleepTriggering: Sendable {
    func requestDisplaySleep() async -> Bool
}

struct SystemDisplaySleepTrigger: DisplaySleepTriggering {
    func requestDisplaySleep() async -> Bool {
        await Task.detached(priority: .utility) {
            guard let result = TimedProcessRunner.run(
                executablePath: "/usr/bin/pmset",
                arguments: ["displaysleepnow"],
                timeout: 3.0,
                killGrace: 1.0,
                captureStderr: true
            ) else {
                return false
            }
            return result.succeeded && result.stderr.isEmpty
        }.value
    }
}

/// 机盖与在线显示器状态快照。
/// 修复旧原型 Bug：当合盖且无外接显示器导致 `onlineDisplayCount == 0` 时，
/// `displaysAsleep` 视为 `true`（`hasAwakeOnlineDisplay == false`），绝不误触发 `pmset displaysleepnow`。
struct ClosedLidDisplaySnapshot: Equatable, Sendable {
    let lidClosed: Bool?
    let internalAvailable: Bool
    let externalAvailable: Bool
    let onlineDisplayCount: Int
    let displaysAsleep: Bool

    var hasAwakeOnlineDisplay: Bool {
        onlineDisplayCount > 0 && !displaysAsleep
    }

    init(
        lidClosed: Bool?,
        internalAvailable: Bool,
        externalAvailable: Bool,
        onlineDisplayCount: Int? = nil,
        displaysAsleep: Bool
    ) {
        self.lidClosed = lidClosed
        self.internalAvailable = internalAvailable
        self.externalAvailable = externalAvailable
        let inferredCount = (internalAvailable ? 1 : 0) + (externalAvailable ? 1 : 0)
        let resolvedCount = onlineDisplayCount ?? inferredCount
        self.onlineDisplayCount = resolvedCount
        self.displaysAsleep = resolvedCount == 0 ? true : displaysAsleep
    }

    static func read() -> Self {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { if root != 0 { IOObjectRelease(root) } }
        let lidClosed: Bool? = root == 0 ? nil : IORegistryEntryCreateCFProperty(
            root,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? Bool

        var count: UInt32 = 0
        var displays: [CGDirectDisplayID] = []
        if CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 {
            displays = Array(repeating: 0, count: Int(count))
            if CGGetOnlineDisplayList(count, &displays, &count) == .success {
                displays = Array(displays.prefix(Int(count)))
            } else {
                displays = []
            }
        }
        let allAsleep = displays.isEmpty || displays.allSatisfy { CGDisplayIsAsleep($0) != 0 }
        return Self(
            lidClosed: lidClosed,
            internalAvailable: displays.contains { CGDisplayIsBuiltin($0) != 0 },
            externalAvailable: displays.contains { CGDisplayIsBuiltin($0) == 0 },
            onlineDisplayCount: displays.count,
            displaysAsleep: allAsleep
        )
    }
}

/// 事件驱动的机盖与显示器变化监听器（零 1 秒主线程轮询）。
/// 生产实现通过 IOKit `IOPMrootDomain` `kIOGeneralInterest` + CoreGraphics 显示器重配置回调即时响应；
/// 测试可注入可控事件源。
@MainActor
protocol LidDisplayEventMonitoring: AnyObject {
    func readSnapshot() -> ClosedLidDisplaySnapshot
    func start(onChange: @escaping @MainActor (ClosedLidDisplaySnapshot) -> Void)
    func stop()
}

@MainActor
final class SystemLidDisplayEventMonitor: LidDisplayEventMonitoring {
    private var onChange: (@MainActor (ClosedLidDisplaySnapshot) -> Void)?
    private var notificationPort: IONotificationPortRef?
    private var interestNotifier: io_object_t = 0
    private var isStarted = false
    private var callbackContext: UnsafeMutableRawPointer?

    private final class WeakBox: @unchecked Sendable {
        weak var monitor: SystemLidDisplayEventMonitor?
        init(_ monitor: SystemLidDisplayEventMonitor) { self.monitor = monitor }
    }

    func readSnapshot() -> ClosedLidDisplaySnapshot {
        ClosedLidDisplaySnapshot.read()
    }

    func start(onChange: @escaping @MainActor (ClosedLidDisplaySnapshot) -> Void) {
        self.onChange = onChange
        guard !isStarted else { return }
        isStarted = true

        let box = WeakBox(self)
        let rawContext = Unmanaged.passRetained(box).toOpaque()
        callbackContext = rawContext

        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if root != 0 {
            defer { IOObjectRelease(root) }
            if let port = IONotificationPortCreate(kIOMainPortDefault) {
                let runLoopSource = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
                CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
                let ioCallback: IOServiceInterestCallback = { refcon, _, _, _ in
                    guard let refcon else { return }
                    let box = Unmanaged<WeakBox>.fromOpaque(refcon).takeUnretainedValue()
                    MainActor.assumeIsolated {
                        box.monitor?.emitCurrentSnapshot()
                    }
                }
                var notifier: io_object_t = 0
                let status = IOServiceAddInterestNotification(
                    port,
                    root,
                    kIOGeneralInterest,
                    ioCallback,
                    rawContext,
                    &notifier
                )
                if status == KERN_SUCCESS {
                    notificationPort = port
                    interestNotifier = notifier
                } else {
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
                    IONotificationPortDestroy(port)
                }
            }
        }

        CGDisplayRegisterReconfigurationCallback(Self.displayReconfigCallback, rawContext)
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        onChange = nil

        if let rawContext = callbackContext {
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, rawContext)
        }
        if interestNotifier != 0 {
            IOObjectRelease(interestNotifier)
            interestNotifier = 0
        }
        if let port = notificationPort {
            let runLoopSource = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            IONotificationPortDestroy(port)
            notificationPort = nil
        }
        if let rawContext = callbackContext {
            Unmanaged<WeakBox>.fromOpaque(rawContext).release()
            callbackContext = nil
        }
    }

    private func emitCurrentSnapshot() {
        guard isStarted else { return }
        onChange?(ClosedLidDisplaySnapshot.read())
    }

    private static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo else { return }
        // 仅在配置完成阶段读取，避免 beginConfiguration 瞬态抖动。
        guard !flags.contains(.beginConfigurationFlag) else { return }
        let box = Unmanaged<WeakBox>.fromOpaque(userInfo).takeUnretainedValue()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                box.monitor?.emitCurrentSnapshot()
            }
        }
    }
}
