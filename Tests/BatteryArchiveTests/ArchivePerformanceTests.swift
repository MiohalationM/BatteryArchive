import Foundation
import Testing
@testable import BatteryArchive

/// 单独在 Release 下运行，避免其他并行测试争用主线程或磁盘。仅输出耗时，不依赖固定的机器性能。
@Suite struct ArchivePerformanceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BA_RUN_BENCHMARKS"] == "1"))
    @MainActor func archiveCosts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ArchivePerformance-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let health = BatteryHealthStore(directory: dir)
        for day in (-1_094)...0 {
            _ = health.record(date: now.addingTimeInterval(Double(day) * 86_400), systemHealthPercent: nil,
                fullChargeCapacityMah: 4800, nominalCapacityMah: nil, designCapacityMah: 5100,
                cycleCount: 100, designCycleCount: nil, temperatureC: 33)
        }
        let history = UsageHistoryStore(directory: dir)
        let epoch = history.measurementEpoch
        let run = UUID()
        let zone = TimeZone.current.identifier
        let end = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 300) * 300)
        history.append((-8_640 ..< 0).map { i in
            let start = end.addingTimeInterval(Double(i) * 300)
            return UsageBucket(measurementEpoch: epoch, runID: run, timeZoneID: zone,
                               start: start, end: start.addingTimeInterval(300), screenOnSeconds: 300)
        }, now: end)
        let store = DataStore(directory: dir)
        let model = UsageReportModel(dataStore: store)
        try #require(store.healthRecordCount() > 1_000)
        for _ in 1...3 {
            let clock = ContinuousClock()
            let healthElapsed = clock.measure {
                for _ in 0..<500 {
                    store.recordHealthSample(date: now, systemHealthPercent: nil, fullChargeCapacityMah: 4800,
                                             nominalCapacityMah: nil, designCapacityMah: 5100, cycleCount: 100,
                                             designCycleCount: nil, temperatureC: 33)
                }
                store.flushNow()
            }
            var totalRead = 0
            let readElapsed = clock.measure {
                for _ in 0..<100 {
                    let page = history.read(in: DateInterval(start: end.addingTimeInterval(-3600), end: end), now: end)
                    totalRead += page.buckets.count
                }
            }
            try #require(totalRead == 1_200)
            let todayElapsed = clock.measure {
                for _ in 0..<500 { model.refreshTodayTotalOnly(live: [], now: now) }
            }
            let reloadElapsed = clock.measure { _ = UsageHistoryStore(directory: dir, now: end) }
            print("500 health samples \(healthElapsed), 100 one-hour queries \(readElapsed), "
                  + "500 daily totals \(todayElapsed), 30-day reload \(reloadElapsed)")
        }
    }
}
