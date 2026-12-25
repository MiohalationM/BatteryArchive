import Foundation
import IOKit
import IOKit.ps
import TelemetryCore
import os

private let sleepLogger = Logger(subsystem: "io.github.miohalationm.batteryarchive.helper", category: "SleepOverride")

final class SleepOverrideService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.github.miohalationm.batteryarchive.helper.sleep-override")
    private let store: SleepOverrideRecordStore
    private var session: SleepOverrideSession
    private var timer: DispatchSourceTimer?
    private var restoreCheck: DispatchWorkItem?
    private var restoreCheckAt: TimeInterval?
    private var timerIntervalSeconds: Double = 0

    init(store: SleepOverrideRecordStore = SleepOverrideRecordStore()) {
        self.store = store
        self.session = Self.makeSession(store: store)
    }

    /// 开机（RunAtLoad）或 Helper 崩溃重启时、在接收任何 XPC 连接前先自愈孤立的 `SleepDisabled = 1`。
    /// 针对 early-boot `powerd` 尚未就绪的情况，最多做 3 次退避重试（0.5s / 1.0s / 1.0s）。
    func recoverIfOrphanedOnBoot() {
        queue.sync {
            guard session.needsRecovery else { return }
            let backoffs: [TimeInterval] = [0.5, 1.0, 1.0]
            if session.recover() {
                updateTimerLocked()
                return
            }
            for delay in backoffs {
                Thread.sleep(forTimeInterval: delay)
                if session.recover() {
                    break
                }
            }
            updateTimerLocked()
        }
    }

    func request(
        _ actionRaw: String,
        token: String,
        seconds: Int,
        acOnly: Bool,
        lowBatteryPercent: Int,
        connectionID: UInt64,
        reply: @escaping @Sendable (NSDictionary) -> Void
    ) {
        guard let action = SleepOverrideAction(rawValue: actionRaw),
              let id = UUID(uuidString: token)
        else {
            reply(SleepOverrideReply(status: .failed).toDictionary())
            return
        }
        let policy = SleepOverridePolicy(acOnly: acOnly, lowBatteryPercent: lowBatteryPercent)
        queue.async { [self] in
            let response = session.request(
                action,
                id: id,
                seconds: seconds,
                policy: policy,
                connectionID: connectionID,
                now: uptime
            )
            updateTimerLocked()
            reply(response.toDictionary())
        }
    }

    func connectionDidInvalidate(_ connectionID: UInt64) {
        queue.async { [self] in
            session.connectionDidInvalidate(connectionID, now: uptime)
            updateTimerLocked()
        }
    }

    /// 供 HelperTool 空闲退出门控同步查询（锁顺序：powerQueue -> queue -> connectionLock）。
    func needsServiceSync() -> Bool {
        queue.sync {
            session.check(now: uptime)
            updateTimerLocked()
            return session.needsService
        }
    }

    static func restoreAfterUnload(store: SleepOverrideRecordStore = SleepOverrideRecordStore()) -> Bool {
        guard geteuid() == 0 else { return false }
        var session = makeSession(store: store)
        if !session.needsRecovery {
            return true
        }
        return session.recover()
    }

    private var uptime: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    private func checkLocked() {
        session.check(now: uptime)
        updateTimerLocked()
    }

    /// 仅在设置发生变化时安排一次性复查，不改变正常巡检和断连保护的节奏。
    private func scheduleRestoreCheckLocked() {
        let deadline = session.nextRestoreCheck
        guard restoreCheckAt != deadline else { return }
        restoreCheck?.cancel()
        restoreCheck = nil
        restoreCheckAt = deadline
        guard let deadline else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.restoreCheckAt == deadline else { return }
            self.restoreCheckAt = nil
            self.restoreCheck = nil
            self.checkLocked()
        }
        restoreCheck = work
        queue.asyncAfter(deadline: .now() + max(0, deadline - uptime), execute: work)
    }

    private func updateTimerLocked() {
        scheduleRestoreCheckLocked()
        guard session.needsService else {
            timer?.cancel()
            timer = nil
            timerIntervalSeconds = 0
            return
        }
        // 绑定的租约连接异常断开期间切换到 1 秒检查周期，保证 5~6 秒宽限 SLA 及时恢复；正常态 5 秒巡检。
        let desiredInterval: Double = session.hasPendingDisconnectGrace ? 1.0 : 5.0
        if timer != nil, timerIntervalSeconds == desiredInterval {
            return
        }
        timer?.cancel()
        let nextTimer = DispatchSource.makeTimerSource(queue: queue)
        let leeway: DispatchTimeInterval = desiredInterval <= 1.0 ? .milliseconds(200) : .seconds(1)
        nextTimer.schedule(deadline: .now() + desiredInterval, repeating: desiredInterval, leeway: leeway)
        nextTimer.setEventHandler { [weak self] in
            self?.checkLocked()
        }
        timer = nextTimer
        timerIntervalSeconds = desiredInterval
        nextTimer.resume()
    }

    private static func makeSession(store: SleepOverrideRecordStore) -> SleepOverrideSession {
        SleepOverrideSession(
            hasRecord: store.hasRecoveryRecord(),
            read: readSleepDisabled,
            write: writeSleepDisabled,
            record: { store.writeRecord($0) },
            clearRecord: { store.clearRecord() },
            readProtection: readProtectionSnapshot,
            logEvent: { sleepLogger.notice("\($0, privacy: .public)") }
        )
    }

    private static func readSleepDisabled() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }

    private static func writeSleepDisabled(_ disabled: Bool) -> Bool {
        guard let result = TimedProcessRunner.run(
            executablePath: "/usr/bin/pmset",
            arguments: ["-a", "disablesleep", disabled ? "1" : "0"],
            timeout: 3.0,
            killGrace: 1.0
        ), result.succeeded else {
            return false
        }

        let isApplied: () -> Bool = {
            let current = readSleepDisabled()
            return disabled ? (current == true) : (current != true)
        }
        for _ in 0..<30 {
            if isApplied() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return isApplied()
    }

    private static func readProtectionSnapshot() -> SleepProtectionSnapshot {
        let thermal: SleepProtectionSnapshot.ThermalLevel = switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }

        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [Any],
              !sources.isEmpty
        else {
            return SleepProtectionSnapshot(powerSource: .unknown, thermal: thermal)
        }

        let descriptions = sources.compactMap {
            IOPSGetPowerSourceDescription(info, $0 as CFTypeRef)?.takeUnretainedValue() as? [String: Any]
        }
        let battery = descriptions.first {
            ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType
        } ?? descriptions.first {
            // 与 BatteryReader 一致：仅在旧条目缺失类型键时回退，绝不把外接 UPS 当成内置电池。
            $0[kIOPSTypeKey] == nil
        }

        let powerSource: SleepProtectionSnapshot.PowerSource
        switch battery?[kIOPSPowerSourceStateKey] as? String {
        case kIOPSACPowerValue:
            powerSource = .acPower
        case kIOPSBatteryPowerValue:
            if let current = battery?[kIOPSCurrentCapacityKey] as? Int,
               let full = battery?[kIOPSMaxCapacityKey] as? Int,
               let percent = SleepProtectionSnapshot.batteryPercent(currentCapacity: current, maxCapacity: full) {
                powerSource = .battery(percent: percent)
            } else {
                powerSource = .unknown
            }
        default:
            powerSource = .unknown
        }

        return SleepProtectionSnapshot(powerSource: powerSource, thermal: thermal)
    }
}
