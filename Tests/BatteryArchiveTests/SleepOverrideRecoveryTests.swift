import Foundation
import TelemetryCore
import Testing
@testable import BatteryArchive

/// 覆盖 TelemetryCore 的协议契约、SleepOverrideSession 状态机、双通道断连 5s 宽限、
/// 保护防抖策略、非易失持久化与旧 /var/run 迁移自愈、以及子进程超时强杀。
@Suite struct SleepOverrideRecoveryTests {
    private final class MockSleepEnvironment {
        var sleepDisabled: Bool? = false
        var recorded: SleepOverrideRecord?
        var writes: [Bool] = []
        var events: [String] = []
        var allowsWrite = true
        var allowsClear = true
        var snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .nominal)

        func makeSession(
            hasRecord: Bool? = nil,
            leaseTimeout: TimeInterval = 30,
            disconnectGracePeriod: TimeInterval = 5,
            unknownPowerGraceSeconds: TimeInterval = 15,
            seriousThermalRequiredSamples: Int = 2
        ) -> SleepOverrideSession {
            SleepOverrideSession(
                hasRecord: hasRecord ?? (recorded != nil),
                read: { self.sleepDisabled },
                write: { disabled in
                    self.writes.append(disabled)
                    guard self.allowsWrite else { return false }
                    if self.sleepDisabled != nil || disabled {
                        self.sleepDisabled = disabled
                    }
                    return true
                },
                record: { rec in
                    self.recorded = rec
                    return true
                },
                clearRecord: {
                    guard self.allowsClear else { return false }
                    self.recorded = nil
                    return true
                },
                readProtection: { self.snapshot },
                leaseTimeout: leaseTimeout,
                disconnectGracePeriod: disconnectGracePeriod,
                unknownPowerGraceSeconds: unknownPowerGraceSeconds,
                seriousThermalRequiredSamples: seriousThermalRequiredSamples,
                logEvent: { self.events.append($0) }
            )
        }
    }

    @Test func transientSleepRestoreSurvivesPowerChangeWithoutRewritingSystemSettings() {
        let env = MockSleepEnvironment()
        var session = env.makeSession()
        let id = UUID()
        _ = session.request(.start, id: id, seconds: 0, connectionID: 1, now: 0)
        env.snapshot = .init(powerSource: .battery(percent: 58), thermal: .nominal)
        env.sleepDisabled = false
        session.check(now: 5)
        #expect(session.nextRestoreCheck == 6)
        let pending = session.request(.renew, id: id, seconds: 0, connectionID: 1, now: 5.5)
        #expect(pending.status == .active && pending.sleepDisabled == false)
        #expect(session.nextRestoreCheck == 6)
        session.check(now: 6)
        #expect(session.nextRestoreCheck == 8)
        env.sleepDisabled = true
        session.check(now: 8)
        #expect(session.activeSessionID == id)
        #expect(session.nextRestoreCheck == nil)
        #expect(env.recorded?.sessionID == id)
        #expect(env.writes == [true])
        #expect(env.events.contains("power AC -> battery"))
        let eventCount = env.events.count
        for t in 9...14 { session.check(now: Double(t)) }
        #expect(env.events.count == eventCount)
        env.sleepDisabled = false
        session.check(now: 15)
        #expect(session.nextRestoreCheck == 16)
    }

    @Test func persistentSleepRestoreEndsOnceDespiteRenewalsAndReconnect() {
        let env = MockSleepEnvironment()
        var session = env.makeSession()
        let id = UUID()
        _ = session.request(.start, id: id, seconds: 0, connectionID: 1, now: 0)
        env.sleepDisabled = false
        session.check(now: 10)
        session.connectionDidInvalidate(1, now: 10.5)
        _ = session.request(.renew, id: id, seconds: 0, connectionID: 2, now: 11)
        #expect(session.nextRestoreCheck == 13)
        session.check(now: 12.99)
        #expect(session.activeSessionID == id)
        let reply = session.request(.renew, id: id, seconds: 0, connectionID: 2, now: 13)
        #expect(reply.status == .interrupted)
        #expect(session.nextRestoreCheck == nil && !session.needsService)
        #expect(env.recorded == nil && env.writes == [true])
        #expect(session.request(.status, id: id, seconds: 0, connectionID: 2, now: 14).status == .interrupted)
        let missing = session.request(.renew, id: UUID(), seconds: 0, connectionID: 3, now: 15)
        #expect(missing.status == .sessionLost)
        #expect(SleepOverrideReply(dictionary: missing.toDictionary()) == missing)
        #expect(SleepControlPolicy.terminationReason(from: missing.status, lowBatteryThreshold: 20) == .sessionLost)
    }

    @Test func pendingSleepRecheckNeverDelaysProtectionOrManualStop() {
        for reason in [SleepOverrideStatus.lowBattery, .acDisconnected, .hot, .stopped, .expired, .disconnected, .unavailable] {
            let env = MockSleepEnvironment()
            var session = env.makeSession(leaseTimeout: reason == .disconnected ? 6 : 120)
            let id = UUID()
            let policy = SleepOverridePolicy(acOnly: reason == .acDisconnected)
            _ = session.request(.start, id: id, seconds: 60, policy: policy, connectionID: 1, now: 0)
            env.sleepDisabled = false
            let start: Double = reason == .expired ? 59 : 5
            session.check(now: start)
            #expect(session.nextRestoreCheck == start + 1)
            switch reason {
            case .lowBattery: env.snapshot = .init(powerSource: .battery(percent: 18), thermal: .nominal)
            case .acDisconnected: env.snapshot = .init(powerSource: .battery(percent: 80), thermal: .nominal)
            case .hot: env.snapshot = .init(powerSource: .acPower, thermal: .critical)
            case .unavailable: env.sleepDisabled = nil
            default: break
            }
            let reply = session.request(reason == .stopped ? .stop : .status, id: id, seconds: 0, connectionID: 1, now: start + 1)
            #expect(reply.status == reason)
            #expect(session.nextRestoreCheck == nil && session.activeSessionID == nil)
        }
    }

    @Test func replyDictionaryRoundTripsAndRejectsMalformedPayloads() throws {
        let id = UUID()
        let reply = SleepOverrideReply(
            protocolVersion: HelperProtocolVersion.current,
            status: .active,
            activeSessionID: id,
            sleepDisabled: true,
            needsRecovery: true
        )
        let parsed = try #require(SleepOverrideReply(dictionary: reply.toDictionary()))
        #expect(parsed == reply)
        #expect(SleepOverrideReply(dictionary: ["status": "active"] as NSDictionary) == nil)
        #expect(SleepOverrideReply(dictionary: ["protocolVersion": HelperProtocolVersion.current, "status": "bogus"] as NSDictionary) == nil)
    }

    @Test func batteryPercentMatchesMainAppRoundingBoundary() {
        // 20.4% -> 20% (triggers <= 20% consistently on both app and helper)
        #expect(SleepProtectionSnapshot.batteryPercent(currentCapacity: 204, maxCapacity: 1000) == 20)
        #expect(BatteryLevelPresentation.percent(20.4) == 20)
        // 20.5% -> 21%
        #expect(SleepProtectionSnapshot.batteryPercent(currentCapacity: 205, maxCapacity: 1000) == 21)
        #expect(BatteryLevelPresentation.percent(20.5) == 21)
        #expect(SleepProtectionSnapshot.batteryPercent(currentCapacity: -1, maxCapacity: 100) == nil)
        #expect(SleepProtectionSnapshot.batteryPercent(currentCapacity: 50, maxCapacity: 0) == nil)
    }

    @Test func acceptsCustomDurationRangeAndRejectsInvalidThresholdOrSeconds() {
        let env = MockSleepEnvironment()
        var session = env.makeSession()
        let id = UUID()

        #expect(session.request(.start, id: id, seconds: 30, connectionID: 1, now: 0).status == .failed)
        #expect(session.request(.start, id: id, seconds: 700_000, connectionID: 1, now: 0).status == .failed)
        #expect(session.request(.start, id: id, seconds: 600, policy: .init(acOnly: false, lowBatteryPercent: 10), connectionID: 1, now: 0).status == .failed)
        #expect(session.request(.start, id: id, seconds: 600, policy: .init(acOnly: false, lowBatteryPercent: 35), connectionID: 1, now: 0).status == .failed)

        // 合法任意自定义限时（例如 45 分钟 = 2700 秒）应被接受，持续心跳续约并在精确到期时结束
        let started = session.request(.start, id: id, seconds: 2700, policy: .init(acOnly: false, lowBatteryPercent: 25), connectionID: 1, now: 0)
        #expect(started.status == .active)
        #expect(env.writes == [true])
        for time in stride(from: 15.0, to: 2700, by: 15) {
            #expect(session.request(.renew, id: id, seconds: 0, connectionID: 1, now: time).status == .active)
        }
        #expect(session.request(.renew, id: id, seconds: 0, connectionID: 1, now: 2699).status == .active)
        #expect(session.request(.renew, id: id, seconds: 0, connectionID: 1, now: 2700).status == .expired)
        #expect(env.sleepDisabled == false)
        #expect(env.recorded == nil)
    }

    @Test func unboundShortConnectionDisconnectNeverKillsBoundLease() {
        let env = MockSleepEnvironment()
        var session = env.makeSession(leaseTimeout: 30, disconnectGracePeriod: 5)
        let id = UUID()

        #expect(session.request(.start, id: id, seconds: 0, connectionID: 10, now: 0).status == .active)
        #expect(session.boundConnectionID == 10)

        // 短连接（如 getComponentPower / getVersion）connID=11 断开，绝不能触发 5 秒宽限
        session.connectionDidInvalidate(11, now: 1)
        #expect(!session.hasPendingDisconnectGrace)
        session.check(now: 10)
        #expect(env.sleepDisabled == true)
        #expect(session.activeSessionID == id)

        // 绑定长连接 connID=10 断开 -> 启动 5 秒宽限倒计时
        session.connectionDidInvalidate(10, now: 10)
        #expect(session.hasPendingDisconnectGrace)
        session.check(now: 14.9)
        #expect(env.sleepDisabled == true)

        // 若在 5 秒内用相同 sessionID 在新连接 connID=12 重连 -> 迁绑并取消宽限倒计时
        #expect(session.request(.renew, id: id, seconds: 0, connectionID: 12, now: 14.9).status == .active)
        #expect(session.boundConnectionID == 12)
        #expect(!session.hasPendingDisconnectGrace)
        session.check(now: 25)
        #expect(env.sleepDisabled == true)

        // 新连接 connID=12 断开且 5 秒内未重连 -> 立即恢复休眠
        session.connectionDidInvalidate(12, now: 25)
        session.check(now: 30)
        #expect(env.sleepDisabled == false)
        #expect(env.recorded == nil)
        #expect(session.request(.status, id: id, seconds: 0, connectionID: 13, now: 30).status == .disconnected)
    }

    @Test func heartbeatLeaseTimeoutActsAsHangBackupEvenWithoutDisconnect() {
        let env = MockSleepEnvironment()
        var session = env.makeSession(leaseTimeout: 30, disconnectGracePeriod: 5)
        let id = UUID()
        #expect(session.request(.start, id: id, seconds: 0, connectionID: 1, now: 0).status == .active)
        session.check(now: 29.5)
        #expect(env.sleepDisabled == true)
        session.check(now: 30.0)
        #expect(env.sleepDisabled == false)
        #expect(session.request(.renew, id: id, seconds: 0, connectionID: 1, now: 30.1).status == .disconnected)
    }

    @Test func thermalDebounceAndUnknownPowerGraceBehavePerSpec() {
        let env = MockSleepEnvironment()
        var session = env.makeSession(unknownPowerGraceSeconds: 15, seriousThermalRequiredSamples: 2)
        let id = UUID()

        // 启动时瞬时 serious 或 unknownPower 必须立即拒绝
        env.snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .serious)
        #expect(session.request(.start, id: id, seconds: 0, connectionID: 1, now: 0).status == .hot)
        env.snapshot = SleepProtectionSnapshot(powerSource: .unknown, thermal: .nominal)
        #expect(session.request(.start, id: id, seconds: 0, connectionID: 1, now: 0).status == .unknownPower)

        // 正常启动后：单次 serious 不误杀，恢复 fair 后计数归零；连续两次 serious 触发 .hot
        env.snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .nominal)
        #expect(session.request(.start, id: id, seconds: 0, connectionID: 1, now: 0).status == .active)

        env.snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .serious)
        session.check(now: 5)
        #expect(session.activeSessionID == id)

        env.snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .fair)
        session.check(now: 10)
        #expect(session.activeSessionID == id)

        // 未知供电短时抖动（< 15s）不误杀，恢复 AC 后清零
        env.snapshot = SleepProtectionSnapshot(powerSource: .unknown, thermal: .nominal)
        session.check(now: 12)
        session.check(now: 22) // 10s < 15s
        #expect(session.activeSessionID == id)

        env.snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .nominal)
        #expect(session.request(.renew, id: id, seconds: 0, connectionID: 1, now: 24).status == .active)

        // 连续 2 次 serious -> 立即停止并恢复休眠
        env.snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .serious)
        session.check(now: 29)
        #expect(session.activeSessionID == id)
        session.check(now: 34)
        #expect(session.activeSessionID == nil)
        #expect(env.sleepDisabled == false)
        #expect(session.request(.status, id: id, seconds: 0, connectionID: 1, now: 35).status == .hot)
    }

    @Test func sustainedUnknownPowerAndDynamicACOnlyPolicyStopSession() {
        let env = MockSleepEnvironment()
        var session = env.makeSession(unknownPowerGraceSeconds: 15)
        let id = UUID()
        env.snapshot = SleepProtectionSnapshot(powerSource: .battery(percent: 50), thermal: .nominal)
        #expect(session.request(.start, id: id, seconds: 0, policy: .init(acOnly: false, lowBatteryPercent: 20), connectionID: 1, now: 0).status == .active)

        // 动态开启 acOnly，在电池供电下立即触发 .acDisconnected
        let updated = session.request(
            .updatePolicy,
            id: id,
            seconds: SleepOverridePolicy.preserveDeadlineSeconds,
            policy: .init(acOnly: true, lowBatteryPercent: 20),
            connectionID: 1,
            now: 5
        )
        #expect(updated.status == .acDisconnected)
        #expect(env.sleepDisabled == false)

        // 再次启动并验证持续 15 秒 unknownPower 触发 .unknownPower
        let id2 = UUID()
        env.snapshot = SleepProtectionSnapshot(powerSource: .acPower, thermal: .nominal)
        #expect(session.request(.start, id: id2, seconds: 0, connectionID: 2, now: 10).status == .active)
        env.snapshot = SleepProtectionSnapshot(powerSource: .unknown, thermal: .nominal)
        session.check(now: 15)
        session.check(now: 29)
        #expect(session.activeSessionID == id2)
        session.check(now: 30)
        #expect(session.activeSessionID == nil)
        #expect(session.request(.status, id: id2, seconds: 0, connectionID: 2, now: 31).status == .unknownPower)
    }

    @Test func recoverDoesNotInfiniteLoopWhenSleepDisabledPropertyIsNil() {
        let env = MockSleepEnvironment()
        env.sleepDisabled = nil
        env.recorded = SleepOverrideRecord(sessionID: UUID())
        var session = env.makeSession(hasRecord: true)
        #expect(session.needsRecovery == true)

        // 旧原型在 read() == nil 时永久返回 false 死循环；现执行一次 write(false) 且回读不为 true 即清记录完成自愈
        #expect(session.recover() == true)
        #expect(session.needsRecovery == false)
        #expect(!session.needsService)
        #expect(env.writes == [false])
        #expect(env.recorded == nil)
    }

    @Test func persistentStoreSupportsAtomicWriteLegacyMigrationCorruptRecoveryAndSymlinkRejection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SleepOverrideStore-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("AppSupport", isDirectory: true)
        let legacy = root.appendingPathComponent("legacy-var-run-record")
        let store = SleepOverrideRecordStore(directoryURL: dir, legacyRecordURL: legacy, enforceRootOwnership: false)

        // 1. 原子写入与读取
        let rec = SleepOverrideRecord(sessionID: UUID(), createdAt: Date(timeIntervalSince1970: 1_793_200_000), previousSleepDisabled: false)
        #expect(store.writeRecord(rec) == true)
        #expect(store.hasRecoveryRecord() == true)
        #expect(store.readRecord()?.sessionID == rec.sessionID)

        // 2. 重启后（新建无内存 lease 的 session）自动恢复并清理非易失文件
        var sleepFlag = true
        var bootSession = SleepOverrideSession(
            hasRecord: store.hasRecoveryRecord(),
            read: { sleepFlag },
            write: { sleepFlag = $0; return true },
            record: { store.writeRecord($0) },
            clearRecord: { store.clearRecord() },
            readProtection: { .init(powerSource: .acPower, thermal: .nominal) }
        )
        #expect(bootSession.recover() == true)
        #expect(sleepFlag == false)
        #expect(store.hasRecoveryRecord() == false)

        // 3. 兼容旧 /var/run 标记迁移恢复
        try Data().write(to: legacy)
        #expect(store.hasRecoveryRecord() == true)
        sleepFlag = true
        var legacyBootSession = SleepOverrideSession(
            hasRecord: store.hasRecoveryRecord(),
            read: { sleepFlag },
            write: { sleepFlag = $0; return true },
            record: { store.writeRecord($0) },
            clearRecord: { store.clearRecord() },
            readProtection: { .init(powerSource: .acPower, thermal: .nominal) }
        )
        #expect(legacyBootSession.recover() == true)
        #expect(sleepFlag == false)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))

        // 4. 损坏 JSON 文件容错恢复
        try Data("{corrupt".utf8).write(to: store.recordURL)
        #expect(store.hasRecoveryRecord() == true)
        #expect(store.readRecord() == nil)
        #expect(store.clearRecord() == true)
        #expect(store.hasRecoveryRecord() == false)

        // 5. 符号链接防御：目标文件或目录为符号链接时拒绝写入
        let decoy = root.appendingPathComponent("decoy")
        try Data("untouched".utf8).write(to: decoy)
        try FileManager.default.createSymbolicLink(at: store.recordURL, withDestinationURL: decoy)
        #expect(store.writeRecord(rec) == false)
        #expect(try String(contentsOf: decoy, encoding: .utf8) == "untouched")
    }

    @Test func timedProcessRunnerKillsHungSubprocessWithinTimeout() throws {
        let ok = try #require(TimedProcessRunner.run(executablePath: "/usr/bin/true", arguments: [], timeout: 2.0))
        #expect(ok.succeeded == true)
        #expect(ok.timedOut == false)

        let startedAt = ProcessInfo.processInfo.systemUptime
        let hung = try #require(TimedProcessRunner.run(
            executablePath: "/bin/sleep",
            arguments: ["5"],
            timeout: 0.15,
            killGrace: 0.1
        ))
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        #expect(hung.timedOut == true)
        #expect(hung.succeeded == false)
        #expect(elapsed < 2.0)
    }
}
