import Foundation
import Testing
@testable import BatteryArchive

@Suite struct AdaptiveEstimateTests {
    /// 同一块 60 Wh 电池，倒推 60 分钟的真实能量，再将电量量化成 IOPS 整数读数。
    private func fixture(charging: Bool, previous: Double, recent: Double, minutes: Int,
                         level: Double = 60, goal: Double = 80, pattern: [Double] = []) -> RuntimeEstimator.Inputs {
        var input = RuntimeEstimator.Inputs()
        input.now = Date(timeIntervalSince1970: 1_800_000_000)
        input.currentLevel = level
        input.voltageMV = 12_000
        input.fullChargeCapacityMah = 5_000
        input.externalConnected = charging
        input.isCharging = charging
        input.chargeTargetPercent = charging ? goal : nil
        input.liveChargeWatts = charging ? (pattern.first ?? recent) : nil
        var percent = level
        for age in 0...60 {
            let date = input.now.addingTimeInterval(-Double(age) * 60)
            let watts = age >= minutes ? previous : (pattern.isEmpty ? recent : pattern[age % pattern.count])
            input.snapshots.append(BatterySnapshot(
                timestamp: date, level: percent.rounded(), isCharging: charging, wattage: charging ? 8 : watts,
                systemPowerAvailable: true, systemPowerIsEstimated: false, externalConnected: charging
            ))
            if age < 15 {
                input.minuteAggregates.append(MinuteAggregate(
                    windowStart: date.addingTimeInterval(-60),
                    systemEnergyWh: nil, systemPowerAverage: nil, systemPowerPeak: nil, systemCoverage: 0,
                    batteryChargeSeconds: charging ? 60 : 0, batteryDischargeWh: charging ? 0 : watts / 60,
                    batteryDischargeSeconds: charging ? 0 : 60, temperatureAverage: nil, temperatureMaximum: nil,
                    temperatureCoverage: 0, batteryChargeWh: charging ? watts / 60 : 0
                ))
            }
            percent += (charging ? -1 : 1) * watts / 36
        }
        input.snapshots.reverse()
        input.minuteAggregates.reverse()
        return input
    }

    @Test func shortBuildDoesNotBecomeTheNextHoursWorkload() throws {
        for duration in [1, 2] {
            var input = fixture(charging: false, previous: 6, recent: 36, minutes: duration)
            let estimate = try #require(RuntimeEstimator.dischargeEstimate(input))
            #expect(estimate.valueHours > 5)
            input.snapshots = []
            let powerOnly = try #require(RuntimeEstimator.dischargeEstimate(input))
            #expect(powerOnly.valueHours > 4.8)
            #expect(input.minuteAggregates.last?.batteryDischargeWh == 0.6)
        }
    }

    @Test func sustainedChangeNeedsConsistentMinutesAndSupportsBothDirections() throws {
        let high = fixture(charging: false, previous: 6, recent: 24, minutes: 15)
        let low = fixture(charging: false, previous: 24, recent: 6, minutes: 15)
        let busy = try #require(RuntimeEstimator.dischargeEstimate(high))
        let quiet = try #require(RuntimeEstimator.dischargeEstimate(low))
        #expect((1.4...1.9).contains(busy.valueHours))
        #expect((4.8...6.2).contains(quiet.valueHours))
        var mixed = high
        for i in mixed.minuteAggregates.indices where i.isMultiple(of: 2) {
            mixed.minuteAggregates[i].batteryDischargeWh = 6.0 / 60
        }
        let estimate = try #require(RuntimeEstimator.dischargeEstimate(mixed))
        #expect(estimate.valueHours > busy.valueHours)
        #expect(estimate.valueHours < quiet.valueHours)
    }

    @Test func sustainedHighPowerDoesNotBringBackTheOldLightLoad() throws {
        for watts in [59.0, 60, 65, 75, 90] {
            let load = fixture(charging: false, previous: 6, recent: watts, minutes: 15)
            let estimate = try #require(RuntimeEstimator.dischargeEstimate(load))
            // 剩余 36 Wh。超过每小时一整块电池时仍有连续的真实掉电作为佐证。
            #expect(abs(estimate.valueHours - 36 / watts) < 0.02)
        }
        var partial = fixture(charging: false, previous: 6, recent: 65, minutes: 15)
        partial.minuteAggregates.remove(at: 11)
        let estimate = try #require(RuntimeEstimator.dischargeEstimate(partial))
        #expect(abs(estimate.valueHours - 36.0 / 65) < 0.02)
    }

    @Test func repeatedWorkCountsEvenWhenTheLatestMinuteIsQuiet() throws {
        for pattern in [[6.0, 36], [36.0, 6], [6.0, 6, 6, 6, 36], [36.0, 6, 6, 6, 6]] {
            let average = pattern.reduce(0, +) / Double(pattern.count)
            let load = fixture(charging: false, previous: 6, recent: 6, minutes: 15, pattern: pattern)
            let discharge = try #require(RuntimeEstimator.dischargeEstimate(load))
            #expect(abs(discharge.valueHours * average / 36 - 1) < 0.1)
            let input = fixture(charging: true, previous: 6, recent: 6, minutes: 15, pattern: pattern)
            let charge = try #require(RuntimeEstimator.chargeEstimate(input))
            #expect(abs(charge.valueHours * average / 12 - 1) < 0.1)
        }
    }

    @Test func heavyVariableLoadDoesNotJumpBackToIdleBetweenBursts() throws {
        let watts = [40.0, 80, 60, 80, 55, 100]
        for offset in watts.indices {
            let pattern = Array(watts.dropFirst(offset) + watts.prefix(offset))
            let load = fixture(charging: false, previous: 6, recent: 6, minutes: 15, pattern: pattern)
            let estimate = try #require(RuntimeEstimator.dischargeEstimate(load))
            #expect((27...36).contains(estimate.valueHours * 60))
        }
    }

    @Test func almostNoNetChargeDoesNotKeepOldCountdownAlive() throws {
        for watts in [0.0, 0.5, 1.0] {
            let dip = fixture(charging: true, previous: 30, recent: watts, minutes: 2)
            let estimate = try #require(RuntimeEstimator.chargeEstimate(dip))
            #expect(abs(estimate.valueHours * 60 - 24) < 3)
            let stalled = fixture(charging: true, previous: 30, recent: watts, minutes: 5)
            #expect(RuntimeEstimator.chargeEstimate(stalled) == nil)
            var spike = stalled
            spike.liveChargeWatts = 90
            #expect(RuntimeEstimator.chargePowerEvidence(spike) == nil)
            // 自然分钟刚过但尚未轮询收尾上一分钟（minutes[0].start 距今 122s）：停滞守卫不得短暂失效闪回旧倒计时。
            var boundaryStalled = stalled
            boundaryStalled.now = stalled.now.addingTimeInterval(62)
            #expect(RuntimeEstimator.chargeEstimate(boundaryStalled) == nil)
        }
    }

    @Test func aSingleSustainedChangeDoesNotLookLikeRepeatingBursts() throws {
        for watts in [15.0, 25, 35] {
            var previous = Double.infinity
            for minutes in 5...15 {
                let load = fixture(charging: false, previous: 6, recent: watts, minutes: minutes)
                let estimate = try #require(RuntimeEstimator.dischargeEstimate(load))
                #expect(estimate.valueHours <= previous + 0.001)
                previous = estimate.valueHours
            }
        }
    }

    @Test func sustainedFastChargeUsesMeasuredGainAcrossAllTargets() throws {
        for target in ChargeLimitTarget.allCases {
            var previous = Double.infinity
            for watts in [70.0, 72, 75, 85] {
                let input = fixture(charging: true, previous: 6, recent: watts, minutes: 10,
                                    goal: Double(target.rawValue))
                let estimate = try #require(RuntimeEstimator.chargeEstimate(input))
                #expect(estimate.goalPercent == Double(target.rawValue))
                #expect(estimate.valueHours < previous)
                previous = estimate.valueHours
            }
        }
    }

    @Test func extremePowerAloneCannotOverrideMissingOrContradictoryLevels() {
        for charging in [false, true] {
            var input = fixture(charging: charging, previous: 6, recent: 85, minutes: 15)
            let evidence = charging ? RuntimeEstimator.chargePowerEvidence : RuntimeEstimator.batteryPowerEvidence
            input.snapshots = fixture(charging: charging, previous: 6, recent: 6, minutes: 15).snapshots
            #expect(evidence(input) == nil)
            input.snapshots = []
            #expect(evidence(input) == nil)
            input.minuteAggregates = []
            #expect(evidence(input) == nil)
        }
    }

    @Test func allChargeTargetsReactToPersistentChangeButIgnoreOneMinuteDip() throws {
        for (old, new) in [(30.0, 12.0), (12.0, 30.0)] {
            var last = 0.0
            for goal in ChargeLimitTarget.allCases.map({ Double($0.rawValue) }) {
                let input = fixture(charging: true, previous: old, recent: new, minutes: 5, goal: goal)
                let result = try #require(RuntimeEstimator.chargeEstimate(input))
                let steady = try #require(RuntimeEstimator.chargeHoursWithCCCV(
                    from: 60, to: goal, observedRatePercentPerHour: new * 100 / 60, observedAtLevel: 60
                ))
                #expect(abs(result.valueHours / steady - 1) < 0.15)
                #expect(result.goalPercent == goal)
                #expect(result.valueHours > last)
                last = result.valueHours
            }
        }
        let dip = fixture(charging: true, previous: 30, recent: 6, minutes: 1)
        let estimate = try #require(RuntimeEstimator.chargeEstimate(dip))
        #expect(abs(estimate.valueHours * 60 - 24) < 3)
    }

    @Test func chargeTargetAndNewConnectionCutOffOldEvidence() throws {
        var input = fixture(charging: true, previous: 30, recent: 12, minutes: 0)
        input.stateObservedSince = input.now.addingTimeInterval(-10)
        let result = try #require(RuntimeEstimator.chargeEstimate(input))
        #expect(result.basis == .batteryPower)
        #expect(result.evidenceDuration == 0)
        #expect(abs(result.valueHours - 1) < 0.001)
        input.chargeTargetPercent = 60
        #expect(RuntimeEstimator.chargeEstimate(input) == nil)
        input.chargeTargetPercent = nil
        #expect(RuntimeEstimator.chargeEstimate(input) == nil)
    }
}

extension AdaptiveEstimateTests {
    @Test func fastSwapRecognizesPortOrRatingButIgnoresMissingDataAndSmallChanges() {
        var tracker = ChargingSourceTracker()
        func changed(port: AdapterPortKind?, number: Int?, ratedWatts: Double?) -> Bool {
            tracker.observe(port: port, number: number, ratedWatts: ratedWatts)
        }
        #expect(!changed(port: .usbC, number: 1, ratedWatts: 65))
        #expect(!changed(port: nil, number: nil, ratedWatts: 0))
        #expect(!changed(port: .usbC, number: 1, ratedWatts: 64))
        #expect(changed(port: .usbC, number: 2, ratedWatts: 65))
        #expect(changed(port: .usbC, number: 2, ratedWatts: 30))
        #expect(!changed(port: .usbC, number: 2, ratedWatts: 30))
        #expect(changed(port: .magSafe3, number: nil, ratedWatts: 30))
    }

    @Test func unknownTargetNeverImpliesFullAndReachedTargetsStopCounting() {
        #expect(PowerStatePresentation.pendingChargeText(goal: nil, level: 60) == L("目标未知"))
        for target in ChargeLimitTarget.allCases {
            let level = Double(target.rawValue)
            let label = PowerStatePresentation.pendingChargeText(goal: target.rawValue, level: level)
            #expect(label == L("已达到充电目标"))
        }
    }

    @Test func oneSpikeAfterChangingLoadCannotReviveObsoleteTrend() throws {
        for age in 0..<7 {
            var load = fixture(charging: false, previous: 24, recent: 6, minutes: 15)
            load.minuteAggregates[14 - age].batteryDischargeWh = 24.0 / 60
            let discharge = try #require(RuntimeEstimator.dischargeEstimate(load))
            #expect(discharge.valueHours > 5)
            var charging = fixture(charging: true, previous: 30, recent: 12, minutes: 7)
            charging.minuteAggregates[14 - age].batteryChargeWh = 4.0 / 60
            let charge = try #require(RuntimeEstimator.chargeEstimate(charging))
            #expect(abs(charge.valueHours - 1) < 0.05)
        }
    }

    @Test func steadyPowerDoesNotRevertWhenOldSamplesExpire() throws {
        for duration in [12, 15, 20, 25, 30, 35, 40, 50] {
            let charging = fixture(charging: true, previous: 30, recent: 12, minutes: duration)
            let charge = try #require(RuntimeEstimator.chargeEstimate(charging))
            #expect(abs(charge.valueHours - 1) < 0.05)
            let light = fixture(charging: false, previous: 24, recent: 6, minutes: duration)
            let discharge = try #require(RuntimeEstimator.dischargeEstimate(light))
            #expect(abs(discharge.valueHours - 6) < 0.3)
        }
    }
}
