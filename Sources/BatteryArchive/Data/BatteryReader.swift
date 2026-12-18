import Foundation
import AppKit
import IOKit
import IOKit.ps
import os

private let batteryReaderLogger = Logger(subsystem: AppBrand.bundleIdentifier, category: "BatteryReader")

final class BatteryReader: @unchecked Sendable {
    struct PowerSourceInfo {
        let level: Double
        let isCharging: Bool
        let isPluggedIn: Bool
        /// IOPS public power-source description may omit this charge reason.
        let chargeStatus: String?
        let timeRemaining: Int
        var sourceStateAvailable = true
        var chargingStateAvailable = true
    }

    /// 同一轮采样的 IOPS 与 IORegistry 结果。调用方必须消费这一个快照，避免先后
    /// 两次读取跨过插拔边界，也避免每秒重复调用 IOPSCopyPowerSourcesInfo。
    struct BatteryReading {
        let powerSource: PowerSourceInfo
        let batteryInfo: BatteryInfo?
        /// 各字段的真实来源（provenance）
        let provenance: ReadingProvenance
        /// App 实际完成本轮读取的时刻。IORegistry/IOPS 不提供硬件时间戳，
        /// 这是唯一可信的「读取于」口径。
        let readAt: Date

        var resolvedExternalConnected: Bool? {
            guard powerSource.sourceStateAvailable, powerSource.chargingStateAvailable,
                  powerSource.isPluggedIn || !powerSource.isCharging else { return nil }
            if let info = batteryInfo {
                guard info.externalConnected == powerSource.isPluggedIn,
                      info.isCharging == powerSource.isCharging else { return nil }
            }
            return powerSource.isPluggedIn
        }

        /// 可信系统负载（与 BatterySnapshot.trustedSystemLoad 同一规则）：
        /// 实测遥测独立可信；估算负载只在明确离电时可信。
        var trustedSystemLoad: Double? {
            guard let info = batteryInfo, info.systemPowerAvailable, info.systemPower > 0, info.systemPower < 500 else { return nil }
            if !info.systemPowerIsEstimated { return info.systemPower }
            return resolvedExternalConnected == false ? info.systemPower : nil
        }

        /// UI、质量诊断与积分使用相同的有效域。电池和输入通道允许可信零瓦。
        var validBatteryPower: Double? {
            guard let info = batteryInfo, info.batteryPowerAvailable, (0..<500).contains(info.batteryPower) else { return nil }
            return info.batteryPower
        }

        var validInputPower: Double? {
            guard resolvedExternalConnected == true, let info = batteryInfo, info.adapterInputPowerAvailable,
                  (0..<500).contains(info.adapterInputPower) else { return nil }
            return info.adapterInputPower
        }

        var validTemperature: Double? {
            guard let value = batteryInfo?.temperature, (-20...100).contains(value), abs(value) > 0.25 else { return nil }
            return value
        }

        /// 电池功率方向通道规则：
        /// 1. 接电且充电、功率可用 → charge；
        /// 2. 明确离电且未充电、功率可用 → discharge；
        /// 3. 接电未充电、状态自相矛盾（如离电却在充电）、来源未知或功率不可用 → unknown；
        /// 4. unknown 不累计任何一侧的 seconds/Wh。
        var batteryChannel: WindowTelemetryAggregator.BatteryChannel {
            guard let external = resolvedExternalConnected, let watts = validBatteryPower else { return .unknown }
            switch (external, powerSource.isCharging) {
            case (true, true):
                return .charge(watts)
            case (false, false):
                return .discharge(watts)
            case (true, false), (false, true):
                // 接电未充电（满电保持/优化充电暂停/80% 上限）与矛盾状态
                // 都不得进入任何一侧积分
                return .unknown
            }
        }
    }

    /// 一轮读取中关键字段的来源标注。IORegistry 没有硬件时间戳，
    /// 因此这里没有 sourceSampleAt 字段——App 读取时间不得冒充传感器时间。
    struct ReadingProvenance: Equatable {
        var systemLoadSource: TelemetrySource = .unavailable
        var systemLoadIsEstimated: Bool = true
        var batteryPowerSource: TelemetrySource = .unavailable
        var inputPowerSource: TelemetrySource = .unavailable
        /// 温度来源；nil 表示本轮温度不可读
        var temperatureSource: TelemetrySource?

        static let empty = ReadingProvenance()
    }

    /// 适配器信息缓存：5 秒短 TTL 避免每次都遍历 IORegistry，同时确保 PD 延迟握手（如 5V→20V 升压）迅速收敛。
    private let adapterCacheLock = NSLock()
    private var adapterCache: (value: AdapterInfo, checkedAt: Date)?
    private let adapterCacheTTL: TimeInterval = 5
    /// 零特权 AppleSMC 1Hz 实时功率传感器（PSTR / PDTR），不可用时平滑回退 IORegistry。
    private let smcReader = SMCReader()
    /// IORegistry 1Hz 硬件累加器差分追踪器（SMC 不可用时的精准回退通道）。
    private let accumulatorLock = NSLock()
    private var systemLoadAccumulator = SystemLoadAccumulatorTracker()

    /// 电源事件或插拔切换后主动失效适配器缓存，确保换口（如 USB-C ↔ MagSafe 3）即时刷新。
    func invalidateAdapterCache() {
        adapterCacheLock.lock()
        adapterCache = nil
        adapterCacheLock.unlock()
    }

    /// 休眠前重置硬件累加器基线，避免唤醒后跨休眠产生无效差分。
    func resetPowerAccumulators() {
        accumulatorLock.lock()
        systemLoadAccumulator.reset()
        accumulatorLock.unlock()
    }

    func readPowerSource() -> PowerSourceInfo? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [Any],
              !list.isEmpty
        else {
            return nil
        }

        let descriptions = list.compactMap {
            IOPSGetPowerSourceDescription(info, $0 as CFTypeRef)?.takeUnretainedValue() as? [String: Any]
        }
        guard let desc = descriptions.first(where: {
            ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType
        }) ?? descriptions.first(where: {
            // 仅在缺失类型键的旧条目下回退，绝不把外接 UPS 冒充为本机内置电池。
            $0[kIOPSTypeKey] == nil
        }),
              let capacity = desc[kIOPSCurrentCapacityKey] as? Int,
              let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
              let level = Self.normalizedBatteryLevel(capacity, maxCapacity: maxCap) else { return nil }

        let isCharging = desc[kIOPSIsChargingKey] as? Bool ?? false
        let powerSource = desc[kIOPSPowerSourceStateKey] as? String ?? ""
        let isPluggedIn = powerSource == kIOPSACPowerValue
        let timeRemaining = (isCharging
            ? desc[kIOPSTimeToFullChargeKey] as? Int
            : desc[kIOPSTimeToEmptyKey] as? Int) ?? -1
        // IOPM.h 的 kIOPMPSBatteryChargeStatusKey 定义为公开字串 "ChargeStatus"；
        // Swift module map 未暴露宏名，因此通过 IOPS 公共字典键读取。
        let chargeStatus = desc["ChargeStatus"] as? String

        return PowerSourceInfo(
            level: level,
            isCharging: isCharging,
            isPluggedIn: isPluggedIn,
            chargeStatus: chargeStatus,
            timeRemaining: timeRemaining,
            sourceStateAvailable: powerSource == kIOPSACPowerValue || powerSource == kIOPSBatteryPowerValue,
            chargingStateAvailable: desc[kIOPSIsChargingKey] is Bool
        )
    }

    /// 返回 nil 表示本轮 IOPS 读取失败：调用方必须保留上次状态，
    /// 不能把失败合成为 0%/离电污染插拔状态机。
    func readBatteryReading() -> BatteryReading? {
        guard let powerSource = readPowerSource() else { return nil }
        let (info, provenance) = readBatteryInfoWithProvenance(powerSource: powerSource)
        // readAt 在本轮 IOPS + IORegistry 全部读取完成后取得：
        // 它是「App 完成读取」的时刻，不是传感器采样时间（IORegistry 无硬件时间戳）。
        return BatteryReading(
            powerSource: powerSource,
            batteryInfo: info,
            provenance: info == nil ? .empty : provenance,
            readAt: Date()
        )
    }

    private func readBatteryInfoWithProvenance(powerSource: PowerSourceInfo?) -> (info: BatteryInfo?, provenance: ReadingProvenance) {
        var provenance = ReadingProvenance.empty
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return (nil, .empty) }
        defer { IOObjectRelease(service) }

        // macOS 27+：顶层 DesignCapacity 已移除，改放到 BatteryData 嵌套字典里
        // 新系统把温度等 pack 级数据移到了 AppleSmartBatteryPack/BatteryData；
        // 按需惰性打开 packService，仅在 AppleSmartBattery/BatteryData 未命中时再跨 IOKit 查询。
        var packService: io_registry_entry_t = 0
        var didLookupPackService = false
        var packBatteryData: [String: Any]?
        var didLookupPackBatteryData = false
        defer { if packService != 0 { IOObjectRelease(packService) } }

        func resolvedPackService() -> io_registry_entry_t {
            if !didLookupPackService {
                didLookupPackService = true
                packService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBatteryPack"))
            }
            return packService
        }

        func resolvedPackBatteryData() -> [String: Any]? {
            if !didLookupPackBatteryData {
                didLookupPackBatteryData = true
                packBatteryData = readDictionary(resolvedPackService(), "BatteryData")
            }
            return packBatteryData
        }

        // 同一轮只把大型嵌套字典从 IORegistry 复制一次；短接候选链避免构建临时数组与多余内核调用。
        let batteryData = readDictionary(service, "BatteryData")
        let telemetryData = readDictionary(service, "PowerTelemetryData")

        let designCap = Self.validCapacity(readInt(service, "DesignCapacity"))
            ?? Self.validCapacity(dictionaryInt(batteryData, key: "DesignCapacity"))
            ?? Self.validCapacity(dictionaryInt(resolvedPackBatteryData(), key: "DesignCapacity"))
            ?? 0
        // 顶层 MaxCapacity 语义随系统版本变化：
        //   - 旧系统：mAh（>1000）
        //   - macOS 27+：健康度百分比（≤100）
        let maxCapRaw = readInt(service, "MaxCapacity")
        // 实际满充容量（mAh）：优先 BatteryData.FullChargeCapacity（macOS 27+），
        // 其次 FccComp1（部分旧系统），再退到旧版顶层 mAh 或百分比推算
        let fcc = Self.validCapacity(dictionaryInt(batteryData, key: "FullChargeCapacity"))
            ?? Self.validCapacity(dictionaryInt(batteryData, key: "FccComp1"))
            ?? Self.validCapacity(dictionaryInt(resolvedPackBatteryData(), key: "FullChargeCapacity"))
            ?? Self.validCapacity(dictionaryInt(resolvedPackBatteryData(), key: "FccComp1"))
            ?? 0
        let fullChargeCapInfo = Self.resolvedFullChargeCapacityInfo(fcc: fcc, rawMax: maxCapRaw, design: designCap)
        let actualMaxCap = fullChargeCapInfo.capacity
        let nominalCap = Self.validCapacity(dictionaryInt(batteryData, key: "NominalChargeCapacity"))
            ?? Self.validCapacity(dictionaryInt(resolvedPackBatteryData(), key: "NominalChargeCapacity"))
            ?? Self.validCapacity(readInt(service, "NominalChargeCapacity"))
            ?? 0

        let cycles = Self.validCycleCount(readInt(service, "CycleCount"))
            ?? Self.validCycleCount(dictionaryInt(resolvedPackBatteryData(), key: "CycleCount"))
            ?? 0
        let designCycles = Self.validCycleCount(readInt(service, "DesignCycleCount9C"))
            ?? Self.validCycleCount(dictionaryInt(batteryData, key: "DesignCycleCount9C"))
            ?? Self.validCycleCount(dictionaryInt(resolvedPackBatteryData(), key: "DesignCycleCount9C"))
            ?? 0
        let voltage = Self.validVoltage(readDouble(service, "Voltage"))
            ?? Self.validVoltage(dictionaryDouble(batteryData, key: "Voltage"))
            ?? Self.validVoltage(dictionaryDouble(resolvedPackBatteryData(), key: "Voltage"))
            ?? 0
        let amperage = Self.validCurrent(readDouble(service, "InstantAmperage"))
            ?? Self.validCurrent(readDouble(service, "Amperage"))
            ?? Self.validCurrent(dictionaryDouble(batteryData, key: "InstantAmperage"))
            ?? Self.validCurrent(dictionaryDouble(batteryData, key: "Amperage"))
            ?? Self.validCurrent(dictionaryDouble(resolvedPackBatteryData(), key: "InstantAmperage"))
            ?? Self.validCurrent(dictionaryDouble(resolvedPackBatteryData(), key: "Amperage"))
            ?? 0
        // 温度来源必须如实区分 SmartBattery 与 Pack 节点；IORegistry 无硬件时间戳，
        // sourceSampleAt 恒为 nil（质量模型层面强制）。
        let temperature: Double
        if let smartTemp = Self.validIORegistryTemperature(readDouble(service, "Temperature"))
            ?? Self.validIORegistryTemperature(dictionaryDouble(batteryData, key: "Temperature"))
        {
            temperature = smartTemp
            provenance.temperatureSource = .smartBatteryTemperature
        } else if let packTemp = Self.validIORegistryTemperature(readDouble(resolvedPackService(), "Temperature"))
            ?? Self.validIORegistryTemperature(dictionaryDouble(resolvedPackBatteryData(), key: "Temperature"))
            ?? Self.validIORegistryTemperature(dictionaryDouble(resolvedPackBatteryData(), key: "VirtualTemperature"))
        {
            temperature = packTemp
            provenance.temperatureSource = .smartBatteryPackTemperature
        } else {
            temperature = 0
            provenance.temperatureSource = nil
        }
        let isCharging = readOptionalBool(service, "IsCharging") ?? powerSource?.isCharging ?? false
        let externalConnected = readOptionalBool(service, "ExternalConnected") ?? powerSource?.isPluggedIn ?? false
        // IOPS 公共描述缺键时保持未知；不从 IORegistry 私有原因位回推状态。
        let chargeStatus = powerSource?.chargeStatus

        // 电池包功率必须区分「可信的有效 0W」与「没有读到功率」，不得用普通
        // Double=0 同时表达两者。来源选择（优先级/0 立即胜出/坏值跳过/V×I 兜底）
        // 见 BatteryPowerSelection（纯逻辑选择规则）。兼容哨兵 0 只允许进入
        // BatterySnapshot 兼容字段，不得进入质量模型或分钟积分。
        let directBatteryPower = Self.validDirectBatteryPowerRaw(dictionaryDouble(telemetryData, key: "BatteryPower"))
            ?? Self.validDirectBatteryPowerRaw(dictionaryDouble(batteryData, key: "BatteryPower"))
            ?? Self.validDirectBatteryPowerRaw(dictionaryDouble(resolvedPackBatteryData(), key: "BatteryPower"))
        let batteryPowerResult = BatteryPowerSelection.resolve(
            directCandidates: [(directBatteryPower, .batteryPowerTelemetry)],
            voltage: voltage,
            amperage: amperage
        )
        var batteryPower = batteryPowerResult.value
        var batteryPowerAvailable = batteryPowerResult.available
        if batteryPowerAvailable {
            provenance.batteryPowerSource = batteryPowerResult.source
        }

        // AppleSMC 1Hz 实时传感器（零特权）：
        // `AppleSmartBattery.PowerTelemetryData.SystemLoad` 在 Apple Silicon 上每 35~60 秒才刷新一次并锁存单点瞬时值，
        // 容易把 1 秒脉冲放大成整分钟高功耗；优先读取 SMC `PSTR`（1Hz 实时，实测与硬件累加器误差 <1%），
        // 不可用时再用硬件 1Hz 累加器差分（ΔAccumulatedSystemLoad / ΔCount），最后回退旧 SystemLoad。
        let smcSystemPower = smcReader.readSystemTotalPower()
        let smcAdapterInput = externalConnected ? smcReader.readAdapterInputPower() : nil

        let accLoad = dictionaryInt64(telemetryData, key: "AccumulatedSystemLoad")
        let accCount = dictionaryInt64(telemetryData, key: "SystemLoadAccumulatorCount")
        let accumulatorWatts: Double? = accumulatorLock.withLock {
            systemLoadAccumulator.observe(
                accumulatedMilliwattSeconds: accLoad,
                count: accCount,
                monotonic: ProcessInfo.processInfo.systemUptime
            )
        }

        let telemetrySystemLoad = Self.normalizedTelemetryMilliwatts(
            dictionaryDouble(telemetryData, key: "SystemLoad")
        )
        let telemetryInputPower = Self.normalizedInputMilliwatts(
            dictionaryDouble(telemetryData, key: "SystemPowerIn")
        )

        let resolvedInputPower: Double?
        if externalConnected,
           let smcAdapterInput,
           smcAdapterInput > 0 || telemetryInputPower == nil || telemetryInputPower == 0
        {
            resolvedInputPower = smcAdapterInput
            provenance.inputPowerSource = .smcAdapterInputPower
        } else if let telemetryInputPower {
            resolvedInputPower = telemetryInputPower
            provenance.inputPowerSource = .telemetrySystemInput
        } else {
            resolvedInputPower = nil
            provenance.inputPowerSource = .unavailable
        }

        let systemPower: Double
        let systemPowerAvailable: Bool
        let systemPowerIsEstimated: Bool
        if let smcSystemPower {
            systemPower = smcSystemPower
            systemPowerAvailable = true
            systemPowerIsEstimated = false
            provenance.systemLoadSource = .smcSystemTotalPower
            provenance.systemLoadIsEstimated = false
            // 离电放电时，整机功率即电池放出功率；同步采用 1Hz SMC 读数，避免电池功率仍停留在 60 秒前的旧值，
            // 同时让续航估算的放电积分同步受益。接电充电时仍保持电池包实测充入功率。
            if !externalConnected && !isCharging {
                batteryPower = smcSystemPower
                batteryPowerAvailable = true
                provenance.batteryPowerSource = .smcSystemTotalPower
            }
        } else if let accumulatorWatts {
            systemPower = accumulatorWatts
            systemPowerAvailable = true
            systemPowerIsEstimated = false
            provenance.systemLoadSource = .telemetryAccumulatorDelta
            provenance.systemLoadIsEstimated = false
            if !externalConnected && !isCharging {
                batteryPower = accumulatorWatts
                batteryPowerAvailable = true
                provenance.batteryPowerSource = .telemetryAccumulatorDelta
            }
        } else if telemetrySystemLoad > 0 {
            systemPower = telemetrySystemLoad
            systemPowerAvailable = true
            systemPowerIsEstimated = false
            provenance.systemLoadSource = .telemetrySystemLoad
            provenance.systemLoadIsEstimated = false
        } else {
            let legacySystemPower = Self.normalizedTelemetryPower(
                dictionaryDouble(batteryData, key: "SystemPower")
            )
            if legacySystemPower > 0 {
                systemPower = legacySystemPower
                systemPowerAvailable = true
                systemPowerIsEstimated = false
                provenance.systemLoadSource = .batteryDataSystemPower
                provenance.systemLoadIsEstimated = false
            } else if !externalConnected {
                // 离电时，电池包输出功率可作为整机负载的近似值（含转换损耗）；
                // 不再使用离电后可能残留上次接电数值的 BatteryData.AdapterPower。
                systemPower = batteryPower
                systemPowerAvailable = batteryPower > 0
                systemPowerIsEstimated = true
                if systemPowerAvailable {
                    provenance.systemLoadSource = provenance.batteryPowerSource == .voltageCurrentDerived
                        ? .voltageCurrentDerived
                        : .batteryPowerTelemetry
                } else {
                    provenance.systemLoadSource = .unavailable
                }
            } else {
                // 接电时不能用电池充电功率代替整机负载；宁可明确不可用，也不显示假精度。
                systemPower = 0
                systemPowerAvailable = false
                systemPowerIsEstimated = false
                provenance.systemLoadSource = .unavailable
            }
        }

        let adapter = cachedAdapterInfo(isConnected: externalConnected, smartBatteryService: service)

        return (
            BatteryInfo(
                designCapacity: designCap,
                maxCapacity: actualMaxCap,
                cycleCount: cycles,
                voltage: voltage,
                instantAmperage: amperage,
                temperature: temperature,
                isCharging: isCharging,
                externalConnected: externalConnected,
                chargeStatus: chargeStatus,
                systemPower: systemPower,
                batteryPower: batteryPower,
                batteryPowerAvailable: batteryPowerAvailable,
                adapterInputPower: resolvedInputPower ?? 0,
                adapterInputPowerAvailable: resolvedInputPower != nil,
                systemPowerAvailable: systemPowerAvailable,
                systemPowerIsEstimated: systemPowerIsEstimated,
                adapterWatts: adapter.watts,
                adapterProtocol: adapter.protocolName,
                nominalCapacity: nominalCap,
                designCycleCount: designCycles,
                maxCapacityIsEstimated: fullChargeCapInfo.isEstimated,
                adapterDetails: adapter.handshake
            ),
            provenance
        )
    }

    /// IORegistry 的 PowerTelemetryData 使用 mW；少数旧节点可能直接给 W。
    /// 统一为瓦特并拒绝无效/溢出哨兵值。
    static func normalizedTelemetryPower(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw > 0 else { return 0 }
        let watts = raw > 250 ? raw / 1000.0 : raw
        guard watts > 0, watts < 500 else { return 0 }
        return watts
    }

    /// PowerTelemetryData 的单位由节点定义为 mW；显式换算避免小于 250mW 时被启发式误判为 W。
    static func normalizedTelemetryMilliwatts(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw > 0, raw < 500_000 else { return 0 }
        let watts = raw / 1_000
        return watts > 0 && watts < 500 ? watts : 0
    }

    /// Input telemetry has explicit availability; a reported zero is valid.
    static func normalizedInputMilliwatts(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, raw >= 0, raw < 500_000 else { return nil }
        return raw / 1_000
    }

    /// 电池包直接功率允许正负号（充入/放出），对外统一返回绝对瓦数。
    static func normalizedBatteryPower(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, abs(raw) > 0, abs(raw) < 500_000 else { return 0 }
        let watts = abs(raw) / 1_000
        return watts > 0 && watts < 500 ? watts : 0
    }

    /// IORegistry Temperature/VirtualTemperature 使用百分之一摄氏度；兼容少数直接给 °C 的节点。
    /// 合法域 -20...100（与 v5 tAvg/tMax 远端校验一致）；冬季户外电池可达负温度，
    /// 不得用 raw > 0 当哨兵丢弃。0 兼任「不可读」哨兵（下游 >0.25 门槛丢弃），
    /// 真实 0°C 极罕见且不会改变趋势判断；与历史口径保持一致。
    static func normalizedBatteryTemperature(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw != 0 else { return 0 }
        let celsius = abs(raw) > 100 ? raw / 100 : raw
        return (celsius >= -20 && celsius <= 100) ? celsius : 0
    }

    /// IORegistry `Temperature` / `VirtualTemperature` 始终以百分之一摄氏度上报，
    /// 显式按 `raw / 100` 换算，避免 `100` (1.0°C) 或 `-100` (-1.0°C) 被启发式误判为直给 °C。
    static func normalizedIORegistryTemperature(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw != 0 else { return 0 }
        let celsius = raw / 100.0
        return (celsius >= -20 && celsius <= 100) ? celsius : 0
    }

    static func normalizedBatteryVoltage(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw >= 5_000, raw <= 30_000 else { return 0 }
        return raw
    }

    static func normalizedBatteryCurrent(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, abs(raw) <= 30_000 else { return 0 }
        return raw
    }

    static func normalizedBatteryLevel(_ capacity: Int, maxCapacity: Int) -> Double? {
        guard capacity >= 0, maxCapacity > 0 else { return nil }
        // Scale before dividing: IOPS 58/100 must stay 58, not 57.999999999999993.
        return min(100, Double(capacity) * 100 / Double(maxCapacity))
    }

    static func normalizedCapacity(_ raw: Int?) -> Int {
        guard let raw, raw > 0, raw <= 100_000 else { return 0 }
        return raw
    }

    static func normalizedCycleCount(_ raw: Int?) -> Int {
        guard let raw, raw >= 0, raw <= 10_000 else { return 0 }
        return raw
    }

    private static func validCapacity(_ raw: Int?) -> Int? {
        let value = normalizedCapacity(raw)
        return value > 0 ? value : nil
    }

    private static func validCycleCount(_ raw: Int?) -> Int? {
        let value = normalizedCycleCount(raw)
        return value > 0 ? value : nil
    }

    private static func validVoltage(_ raw: Double?) -> Double? {
        let value = normalizedBatteryVoltage(raw)
        return value > 0 ? value : nil
    }

    private static func validCurrent(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, abs(raw) <= 30_000 else { return nil }
        return normalizedBatteryCurrent(raw)
    }

    private static func validIORegistryTemperature(_ raw: Double?) -> Double? {
        let value = normalizedIORegistryTemperature(raw)
        return abs(value) > 0.25 ? value : nil
    }

    private static func validDirectBatteryPowerRaw(_ raw: Double?) -> Double? {
        guard let raw else { return nil }
        if raw == 0 || normalizedBatteryPower(raw) > 0 { return raw }
        return nil
    }

    /// 按既定来源优先级解析有效电池温度（允许 -20…100°C，含冬季负温；0 附近仍视作不可读哨兵）。
    static func resolveTemperature(
        smartBatteryCandidates: [Double?],
        packCandidates: [Double?]
    ) -> (value: Double, source: TelemetrySource?) {
        if let value = firstValidValue(
            smartBatteryCandidates,
            normalize: normalizedIORegistryTemperature,
            where: { abs($0) > 0.25 }
        ) {
            return (value, .smartBatteryTemperature)
        }
        if let value = firstValidValue(
            packCandidates,
            normalize: normalizedIORegistryTemperature,
            where: { abs($0) > 0.25 }
        ) {
            return (value, .smartBatteryPackTemperature)
        }
        return (0, nil)
    }

    /// 与 firstValidDouble 相同的候选顺序，但返回首个满足断言的有效值本身（允许负值等非正合法域）。
    private static func firstValidValue(
        _ candidates: [Double?],
        normalize: (Double?) -> Double,
        where isValid: (Double) -> Bool = { $0 > 0 }
    ) -> Double? {
        for raw in candidates {
            let value = normalize(raw)
            if isValid(value) { return value }
        }
        return nil
    }

    // MARK: - system_profiler 进程执行（供系统健康度后台读取）

    /// 跨线程安全收集子进程 stdout 的小盒子（Swift 6 严格并发下禁止在
    /// @Sendable 闭包里直接捕获局部 var）。
    private final class StdoutBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) {
            lock.lock()
            data = value
            lock.unlock()
        }
        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    /// 运行子进程并捕获 stdout，带超时与管道死锁保护：
    /// - 先并发读管道再等待退出——否则输出超过管道缓冲（64KB）时子进程
    ///   阻塞在 write、父进程死锁在 `waitUntilExit`；
    /// - 超时先 SIGTERM（宽限 2s）再 SIGKILL，防止 system_profiler 偶发挂起
    ///   在后台按 TTL 节奏累积成排不掉的僵尸调用。
    /// 只允许在 detached 工具线程调用；失败返回 nil。
    private static func runProcessCapturingStdout(
        path: String,
        arguments: [String],
        timeout: TimeInterval
    ) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return nil
        }

        // 先并发读满管道，再等待退出（消除 write 阻塞死锁模式）
        let box = StdoutBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            box.set(pipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        var timedOut = false
        if exitSemaphore.wait(timeout: .now() + timeout) == .timedOut, process.isRunning {
            timedOut = true
            process.terminate()
            if exitSemaphore.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 2)

        guard !timedOut else { return nil }
        let captured = box.get()
        guard !captured.isEmpty else { return nil }
        return captured
    }

    // MARK: - 电源适配器 / 充电协议

    /// 电源适配器信息（含物理接口、精确协议版本、当前握手档位与支持档位列表）
    struct AdapterInfo {
        let watts: Double           // 适配器额定功率 (W)
        let protocolName: String    // 充电协议: "USB-PD 3.0", "USB-PD 3.1 EPR", "Type-C", "未知", "未连接"
        let handshake: AdapterHandshakeDetails?
    }

    /// 读取电源适配器/充电协议信息。
    /// 优先通过 `AdapterProtocolReader` 融合 `IOPortFeaturePowerSource`（MagSafe 3 / USB-C 端口、
    /// 当前胜出档位、PDO 列表与 E-Marker）和 `AppleSmartBattery`（修正 0-based `FedPdSpecRevision`）。
    func readAdapterInfo() -> AdapterInfo {
        readAdapterInfo(smartBatteryService: 0, isConnected: nil)
    }

    private func readAdapterInfo(smartBatteryService: io_registry_entry_t, isConnected: Bool?) -> AdapterInfo {
        if let handshake = AdapterProtocolReader.readCurrentHandshake(smartBatteryService: smartBatteryService) {
            return AdapterInfo(
                watts: handshake.ratedWatts,
                protocolName: handshake.protocolName,
                handshake: handshake
            )
        }

        // 方式1: AppleSmartBattery（旧节点回退；禁止扁平回退读取电池自身 Voltage/Amperage）
        // 复用调用方已打开的服务句柄，避免重复 IOServiceGetMatchingService。
        if smartBatteryService != 0 {
            if let info = extractAdapterDetails(from: smartBatteryService, allowFlatFallback: false) {
                return info
            }
        } else {
            let smartBattery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            if smartBattery != 0 {
                defer { IOObjectRelease(smartBattery) }
                if let info = extractAdapterDetails(from: smartBattery, allowFlatFallback: false) {
                    return info
                }
            }
        }

        // 方式2: AppleTypeCPUPMU
        let pmuService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleTypeCPUPMU"))
        if pmuService != 0 {
            defer { IOObjectRelease(pmuService) }
            if let info = extractAdapterDetails(from: pmuService, allowFlatFallback: true) {
                return info
            }
        }

        // 方式3: AppleACAdapter
        let adapterService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleACAdapter"))
        if adapterService != 0 {
            defer { IOObjectRelease(adapterService) }
            if let info = extractAdapterDetails(from: adapterService, allowFlatFallback: true) {
                return info
            }
        }

        // Fallback
        let pluggedIn = isConnected ?? (readPowerSource()?.isPluggedIn == true)
        return AdapterInfo(
            watts: 0,
            protocolName: pluggedIn ? L("未知") : L("未连接"),
            handshake: nil
        )
    }

    private func cachedAdapterInfo(isConnected: Bool, smartBatteryService: io_registry_entry_t) -> AdapterInfo {
        guard isConnected else {
            adapterCacheLock.lock()
            adapterCache = nil
            adapterCacheLock.unlock()
            return AdapterInfo(watts: 0, protocolName: L("未连接"), handshake: nil)
        }

        adapterCacheLock.lock()
        let cached = adapterCache
        adapterCacheLock.unlock()
        if let cached {
            let age = Date().timeIntervalSince(cached.checkedAt)
            if age >= 0, age < adapterCacheTTL {
                return cached.value
            }
        }

        let refreshed = readAdapterInfo(smartBatteryService: smartBatteryService, isConnected: isConnected)
        adapterCacheLock.lock()
        adapterCache = (refreshed, Date())
        adapterCacheLock.unlock()
        return refreshed
    }

    private func extractAdapterDetails(from service: io_registry_entry_t, allowFlatFallback: Bool) -> AdapterInfo? {
        if let dict = IORegistryEntryCreateCFProperty(service, "AdapterDetails" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] {
            let watts = extractDouble(from: dict, keys: ["Watts", "AdapterWatts", "RatedPower"]) ?? 0
            let hasVoltageOrCurrent = (extractDouble(from: dict, keys: ["AdapterVoltage", "Voltage", "Volts"]) ?? 0) > 0
                || (extractDouble(from: dict, keys: ["Current", "Amps", "Amperage"]) ?? 0) > 0

            if watts > 0 || hasVoltageOrCurrent {
                var protocolName = "USB-PD"
                if let fedDetails = IORegistryEntryCreateCFProperty(service, "FedDetails" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [[String: Any]],
                   let firstFed = fedDetails.first(where: { ($0["FedPdSpecRevision"] as? Int ?? 0) > 0 }),
                   let pdRev = firstFed["FedPdSpecRevision"] as? Int {
                    // FedPdSpecRevision 为 USB-PD 报文头 0-based 编码：1=PD 2.0, 2=PD 3.0, 3=PD 3.1
                    protocolName = pdRev >= 3 ? "USB-PD 3.1" : (pdRev == 2 ? "USB-PD 3.0" : "USB-PD 2.0")
                }
                batteryReaderLogger.info("Adapter: watts=\(watts), protocol=\(protocolName, privacy: .public)")
                return AdapterInfo(watts: watts, protocolName: protocolName, handshake: nil)
            }
            batteryReaderLogger.info("Adapter: AdapterDetails dict exists but all values are 0")
        } else {
            batteryReaderLogger.info("Adapter: AdapterDetails property not found")
        }

        guard allowFlatFallback else { return nil }

        let watts = readDouble(service, "Watts")
            ?? readDouble(service, "AdapterWatts")
            ?? Double(readInt(service, "Watts") ?? 0)
        if watts > 0 {
            batteryReaderLogger.info("Adapter(flat): watts=\(watts)")
            return AdapterInfo(watts: watts, protocolName: L("未知"), handshake: nil)
        }
        return nil
    }

    /// 从字典中按候选键名抽取数值（兼容 Double/Int/NSNumber）。
    private func extractDouble(from dict: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let v = dict[key] as? Double { return v }
            if let v = dict[key] as? Int { return Double(v) }
            if let v = dict[key] as? NSNumber { return v.doubleValue }
        }
        return nil
    }

    static func resolvedFullChargeCapacityInfo(fcc: Int, rawMax: Int?, design: Int) -> (capacity: Int, isEstimated: Bool) {
        if normalizedCapacity(fcc) > 0 { return (fcc, false) }
        guard let rawMax else { return (0, false) }
        if rawMax > 1000 { return (normalizedCapacity(rawMax), false) }
        guard (1...100).contains(rawMax), normalizedCapacity(design) > 0 else { return (0, false) }
        let estimated = normalizedCapacity(design * rawMax / 100)
        return (estimated, estimated > 0)
    }

    static func resolvedFullChargeCapacity(fcc: Int, rawMax: Int?, design: Int) -> Int {
        resolvedFullChargeCapacityInfo(fcc: fcc, rawMax: rawMax, design: design).capacity
    }

    static func normalizedComponentPower(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw >= 0, raw < 500 else { return 0 }
        return raw
    }

    // MARK: - 系统电池健康（system_profiler 口径）

    /// 健康度进程内缓存：避免重复 spawn system_profiler；
    /// 刷新节奏（小时级 TTL / 唤醒后）由 PowerSampler 决定，不进入采样路径。
    /// 解析与口径选择纯函数见 BatteryHealthMetric。
    private let healthCacheLock = NSLock()
    private var cachedSystemHealth: SystemHealthReading?

    /// 后台读取系统健康度。耗时 1–3s，只允许在 detached 任务中调用，
    /// 绝不进入 5/15 秒采样路径。60 秒进程内缓存防止重复 spawn。
    func readSystemHealth() -> SystemHealthReading? {
        healthCacheLock.lock()
        let cached = cachedSystemHealth
        healthCacheLock.unlock()
        if let cached {
            let age = Date().timeIntervalSince(cached.readAt)
            if age >= 0, age < 60 {
                return cached
            }
        }

        guard let data = Self.runProcessCapturingStdout(
            path: "/usr/sbin/system_profiler",
            arguments: ["SPPowerDataType", "-json"],
            timeout: 15
        ) else {
            // 解析失败不缓存失败态：下次 TTL 到期重试；调用方负责回退口径。
            return nil
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let percent = BatteryHealthMetric.systemProfilerHealthPercent(json: json) {
            let reading = SystemHealthReading(percent: percent, readAt: Date())
            healthCacheLock.lock()
            cachedSystemHealth = reading
            healthCacheLock.unlock()
            return reading
        }

        // 解析失败不缓存失败态：下次 TTL 到期重试；调用方负责回退口径。
        return nil
    }

    /// 打开系统电池设置
    func openBatterySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - IORegistry helpers

    private func readInt(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard entry != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    }

    private func readDouble(_ entry: io_registry_entry_t, _ key: String) -> Double? {
        guard entry != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Double
    }

    private func readOptionalBool(_ entry: io_registry_entry_t, _ key: String) -> Bool? {
        guard entry != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    private func readDictionary(_ entry: io_registry_entry_t, _ key: String) -> [String: Any]? {
        guard entry != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
    }

    private func dictionaryInt(_ dictionary: [String: Any]?, key: String) -> Int? {
        dictionary?[key] as? Int
    }

    private func dictionaryInt64(_ dictionary: [String: Any]?, key: String) -> Int64? {
        guard let number = dictionary?[key] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return number.int64Value
    }

    private func dictionaryDouble(_ dictionary: [String: Any]?, key: String) -> Double? {
        dictionary?[key] as? Double
    }

}
