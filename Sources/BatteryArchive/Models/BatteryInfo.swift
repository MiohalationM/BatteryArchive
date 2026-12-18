import Foundation

/// 物理供电接口类型（来自 IORegistry `IOPort` / `IOPortFeaturePowerSource`）。
enum AdapterPortKind: String, Equatable, Sendable {
    case magSafe3
    case usbC
    case magSafeLegacy
    case other

    var displayName: String {
        switch self {
        case .magSafe3: "MagSafe 3"
        case .usbC: "USB-C"
        case .magSafeLegacy: "MagSafe"
        case .other: L("外接电源")
        }
    }
}

/// 快速换口时，两次采样都可能显示正在充电。只比较可靠的接口和额定功率信息，
/// 不把电脑负载、瞬时输入功率、缺失字段或 PPS 电流微调当成换充电器。
struct ChargingSourceTracker {
    private var kind: AdapterPortKind?
    private var number: Int?
    private var rating: Double?

    mutating func observe(port: AdapterPortKind?, number: Int?, ratedWatts: Double?) -> Bool {
        let newKind = port == .other ? nil : port
        let newNumber = number.flatMap { $0 > 0 ? $0 : nil }
        let newRating = ratedWatts.flatMap { (1...500).contains($0) ? $0 : nil }
        let portChanged = kind != nil && newKind != nil && kind != newKind
            || self.number != nil && newNumber != nil && self.number != newNumber
        var changed = portChanged
        if let rating, let newRating, abs(rating - newRating) >= max(5, max(rating, newRating) * 0.2) {
            changed = true
        }
        if changed { self = Self() }
        if let newKind { kind = newKind }
        if let newNumber { self.number = newNumber }
        if let newRating { rating = newRating }
        return changed
    }
}

/// 充电器广播的单个供电档位（PDO / HVC，单位 mV / mA / mW）。
struct AdapterPowerOption: Equatable, Sendable, Identifiable {
    let voltageMillivolts: Int
    let maxCurrentMilliamps: Int
    let maxPowerMilliwatts: Int
    let isPPS: Bool
    let isActive: Bool

    var id: String {
        "\(voltageMillivolts)-\(maxCurrentMilliamps)-\(isPPS ? "pps" : "fix")"
    }

    var voltageVolts: Double { Double(voltageMillivolts) / 1_000.0 }
    var currentAmps: Double { Double(maxCurrentMilliamps) / 1_000.0 }
    var watts: Double {
        if maxPowerMilliwatts > 0 { return Double(maxPowerMilliwatts) / 1_000.0 }
        return voltageVolts * currentAmps
    }

    /// 紧凑电压电流标签，如 `"20V · 2.25A"` / `"9V · 3A"` / `"28V · 5A"`。
    var compactVoltageCurrentLabel: String {
        "\(Self.formatDecimal(voltageVolts))V · \(Self.formatDecimal(currentAmps))A"
    }

    /// 超紧凑斜杠格式，供窄副标题使用，如 `"20V/2.25A"`。
    var slashVoltageCurrentLabel: String {
        "\(Self.formatDecimal(voltageVolts))V/\(Self.formatDecimal(currentAmps))A"
    }

    /// 紧凑功率标签，如 `"45W"` / `"27W"` / `"140W"`。
    var compactWattsLabel: String {
        let rounded = watts.rounded()
        if abs(watts - rounded) < 0.05 {
            return "\(Int(rounded))W"
        }
        return String(format: "%.1fW", watts)
    }

    private static func formatDecimal(_ value: Double) -> String {
        let roundedInt = value.rounded()
        if abs(value - roundedInt) < 0.005 {
            return "\(Int(roundedInt))"
        }
        let oneDecimal = (value * 10).rounded() / 10
        if abs(value - oneDecimal) < 0.005 {
            return String(format: "%.1f", oneDecimal)
        }
        return String(format: "%.2f", value)
    }
}

/// 当前已连接电源适配器的完整握手详情（物理端口 + 握手协议 + 当前档位 + 支持档位列表）。
struct AdapterHandshakeDetails: Equatable, Sendable {
    let portKind: AdapterPortKind?
    let portNumber: Int?
    let protocolName: String
    let negotiatedVoltageMillivolts: Int?
    let negotiatedCurrentMilliamps: Int?
    let ratedWatts: Double
    let isEPR: Bool
    let isPPS: Bool
    let hasEMarkerCable: Bool
    /// 按电压升序去重排列的支持档位（当前生效档位 `isActive == true`）。
    let supportedOptions: [AdapterPowerOption]

    /// 物理接口完整标签，如 `"MagSafe 3"`、`"USB-C（端口 2）"`、`"USB-C"`。
    var portLabel: String? {
        guard let portKind else { return nil }
        switch portKind {
        case .magSafe3:
            return "MagSafe 3"
        case .usbC:
            if let portNumber, portNumber > 0 {
                return Lf("USB-C（端口 %d）", portNumber)
            }
            return "USB-C"
        case .magSafeLegacy:
            return "MagSafe"
        case .other:
            return nil
        }
    }

    /// 精简物理接口名（供副标题使用）：`"MagSafe 3"` / `"USB-C"`。
    var shortPortLabel: String? {
        guard let portKind, portKind != .other else { return nil }
        return portKind.displayName
    }

    /// 当前协商电压电流标签，如 `"20V · 2.25A"`。
    var negotiatedLabel: String? {
        guard let mv = negotiatedVoltageMillivolts, mv > 0,
              let ma = negotiatedCurrentMilliamps, ma > 0
        else { return nil }
        return AdapterPowerOption(
            voltageMillivolts: mv,
            maxCurrentMilliamps: ma,
            maxPowerMilliwatts: 0,
            isPPS: isPPS,
            isActive: true
        ).compactVoltageCurrentLabel
    }

    /// 当前协商档位的功率（W）：优先用 V × A 精确计算，缺失时回退额定功率。
    var negotiatedWatts: Double {
        if let mv = negotiatedVoltageMillivolts, mv > 0,
           let ma = negotiatedCurrentMilliamps, ma > 0
        {
            return Double(mv) * Double(ma) / 1_000_000.0
        }
        return ratedWatts
    }

    /// 紧凑握手功率文本，如 `"45W"` / `"67W"` / `"140W"`。
    var negotiatedWattsLabel: String? {
        let w = negotiatedWatts
        guard w > 0 else { return nil }
        let rounded = w.rounded()
        if abs(w - rounded) < 0.05 {
            return "\(Int(rounded))W"
        }
        return String(format: "%.1fW", w)
    }

    /// 功率前置的握手标签，无需心算，如 `"45W (20V/2.25A)"`。
    var negotiatedWithWattsLabel: String? {
        if let watts = negotiatedWattsLabel,
           let mv = negotiatedVoltageMillivolts, mv > 0,
           let ma = negotiatedCurrentMilliamps, ma > 0
        {
            let opt = AdapterPowerOption(
                voltageMillivolts: mv,
                maxCurrentMilliamps: ma,
                maxPowerMilliwatts: 0,
                isPPS: isPPS,
                isActive: true
            )
            return "\(watts) (\(opt.slashVoltageCurrentLabel))"
        }
        return negotiatedWattsLabel
    }

    private var hasKnownProtocolName: Bool {
        !protocolName.isEmpty
            && protocolName != "未知"
            && protocolName != "未连接"
            && protocolName != L("未知")
            && protocolName != L("未连接")
    }

    /// 概览 / 功耗页副标题用的一行摘要（功率前置），如 `"USB-C · USB-PD 3.0 · 45W (20V/2.25A)"`。
    var conciseInlineSummary: String? {
        var parts: [String] = []
        if let shortPortLabel { parts.append(shortPortLabel) }
        if hasKnownProtocolName {
            parts.append(protocolName)
        }
        if let powerDetail = negotiatedWithWattsLabel {
            parts.append(powerDetail)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 状态栏小窗「电源输入」行胶囊徽章（极简紧凑，如 `"USB-C · 45W"`、`"MagSafe 3 · 140W"`）。
    var compactPopoverBadge: String? {
        var parts: [String] = []
        if let shortPortLabel { parts.append(shortPortLabel) }
        if let watts = negotiatedWattsLabel {
            parts.append(watts)
        } else if hasKnownProtocolName {
            parts.append(protocolName)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 状态栏小窗专用极简协议缩写（主窗口仍保留完整协议名）：
    /// - `USB-PD ...` 统一简写为 `PD ...`（避免与 `USB-C` 重复 `USB-`，也缩短 MagSafe 3 EPR 宽度）；
    /// - `USB-PD 3.1 EPR · PPS` 在 312pt 小窗收束为 `PD 3.1 EPR`（避免出现三个分隔点）；
    /// - `Apple Brick ID` 简写为 `Brick ID`；
    /// - `Type-C` / `USB` 与 `USB-C` 接口重复时省略协议名（如 `USB-C · 15W`）。
    private var compactPopoverProtocolLabel: String? {
        guard hasKnownProtocolName else {
            return nil
        }
        if shortPortLabel == "USB-C", (protocolName == "Type-C" || protocolName == "USB") {
            return nil
        }
        if protocolName == "USB-PD 3.1 EPR · PPS" {
            return "PD 3.1 EPR"
        }
        if protocolName.hasPrefix("USB-PD") {
            return String(protocolName.dropFirst(4)) // "PD 3.0" / "PD 3.1 EPR" / "PD 3.0 PPS" / "PD"
        }
        if protocolName == "Apple Brick ID" {
            return "Brick ID"
        }
        return protocolName
    }

    /// 状态栏小窗顶部充电副标题（精简合并接口 + 简写协议 + 功率，如 `"USB-C · PD 3.0 · 45W"`、`"MagSafe 3 · PD 3.1 EPR · 140W"`）。
    var compactPopoverSubtitle: String? {
        var parts: [String] = []
        if let shortPortLabel { parts.append(shortPortLabel) }
        if let compactProto = compactPopoverProtocolLabel {
            parts.append(compactProto)
        }
        if let watts = negotiatedWattsLabel {
            parts.append(watts)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 状态栏小窗「外接电源直供」辅助短标（如 `"USB-C 45W"`、`"MagSafe 3 140W"`）。
    var compactPopoverInlinePortPower: String? {
        var parts: [String] = []
        if let shortPortLabel { parts.append(shortPortLabel) }
        if let watts = negotiatedWattsLabel {
            parts.append(watts)
        } else if hasKnownProtocolName {
            parts.append(protocolName)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// 电池实时与静态硬件信息（仅保留界面与算法真实消费的字段）。
/// Equatable：PowerSampler 用它门控 Observation 写入（元数据未变不触发视图失效）。
struct BatteryInfo: Equatable {
    let designCapacity: Int     // mAh
    let maxCapacity: Int        // mAh（实际满充容量）
    let cycleCount: Int
    let voltage: Double         // mV
    let instantAmperage: Double // mA
    let temperature: Double     // 摄氏度
    let isCharging: Bool
    let externalConnected: Bool
    /// IOPS 公共描述中的 IOPM.h ChargeStatus；缺失或未知字符串不推断暂停原因。
    let chargeStatus: String?
    let systemPower: Double     // 当前系统负载（瓦特）
    let batteryPower: Double    // 电池包当前充入/放出功率绝对值（瓦特；available=false 时为兼容哨兵 0，不得进入质量模型或积分）
    /// 本轮电池包功率是否真实可用（含可信的有效 0W）。false = 没有读到功率。
    let batteryPowerAvailable: Bool
    let adapterInputPower: Double // 适配器输入功率（瓦特，遥测不可用时为 0）
    var adapterInputPowerAvailable: Bool = false
    let systemPowerAvailable: Bool
    let systemPowerIsEstimated: Bool
    let adapterWatts: Double    // 电源适配器额定功率 (W)，0 表示未连接或未知
    let adapterProtocol: String // 充电协议: "USB-PD 3.0"/"USB-PD 3.1 EPR"/"Type-C"/"未知"/"未连接"
    var nominalCapacity: Int = 0    // mAh（标称满充容量 NominalChargeCapacity）
    var designCycleCount: Int = 0   // 设计循环次数（DesignCycleCount9C）
    /// true = maxCapacity 由顶层健康百分比 × designCapacity 反推估算，而非硬件直接上报的满充容量。
    var maxCapacityIsEstimated: Bool = false
    /// 接电时的物理接口、精确协议版本、当前握手档位与支持档位（离电时为 nil）。
    var adapterDetails: AdapterHandshakeDetails? = nil
}

/// 电池健康口径：UI 首选 macOS system_profiler 报告的「最大容量」；
/// FullChargeCapacity÷DesignCapacity 仅作回退并标注「容量比估算」。
/// percent==0 表示不可用——不默认 100，不用 StateOfCharge 冒充。
struct BatteryHealthMetric: Equatable {
    var percent: Double = 0
    /// true = 系统报告（system_profiler 最大容量）；false = 容量比估算
    var sourceIsSystem: Bool = false
    var readAt: Date?

    /// 展示来源标注；nil = 不可用
    var sourceLabel: String? {
        guard percent > 0 else { return nil }
        return sourceIsSystem ? L("系统最大容量") : L("容量比估算")
    }

    /// 健康口径选择（纯函数，可注入反例）：
    /// - 系统值存在 → 永远优先（source=system，如 98%）；
    /// - 系统值缺失但容量可算 → 容量比估算（96.3% 这类，标 estimated）；
    /// - 全部缺失 → 不可用（percent=0），不默认 100。
    static func resolved(
        systemReading: SystemHealthReading?,
        maxCapacityMah: Int,
        designCapacityMah: Int
    ) -> BatteryHealthMetric {
        if let system = systemReading {
            return BatteryHealthMetric(percent: system.percent, sourceIsSystem: true, readAt: system.readAt)
        }
        guard maxCapacityMah > 0, designCapacityMah > 0 else {
            return BatteryHealthMetric()
        }
        return BatteryHealthMetric(
            percent: Double(maxCapacityMah) / Double(designCapacityMah) * 100,
            sourceIsSystem: false,
            readAt: Date()
        )
    }

    /// 系统健康刷新的纯 TTL 决策：未取过→刷新；TTL 内→不刷新；到期→刷新；
    /// 时钟回拨按需要刷新处理。
    static func shouldRefresh(lastFetchAt: Date?, now: Date, ttl: TimeInterval) -> Bool {
        guard let last = lastFetchAt else { return true }
        let elapsed = now.timeIntervalSince(last)
        return !(elapsed >= 0 && elapsed < ttl)
    }

    /// system_profiler SPPowerDataType 健康度解析（纯函数，fixture 可测）。
    /// 只接受 0 < value <= 100 的百分比；解析失败返回 nil，不得默认 100。
    static func systemProfilerHealthPercent(json: [String: Any]) -> Double? {
        guard let powerArray = json["SPPowerDataType"] as? [[String: Any]],
              let power = powerArray.first(where: { $0["sppower_battery_health_info"] != nil }),
              let healthInfo = power["sppower_battery_health_info"] as? [String: Any],
              let healthStr = healthInfo["sppower_battery_health_maximum_capacity"] as? String
        else { return nil }
        let cleaned = healthStr
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let percent = Double(cleaned),
              percent.isFinite, percent > 0, percent <= 100
        else { return nil }
        return percent
    }
}

/// system_profiler 健康读取结果：percent 来自 macOS 报告的「Maximum Capacity」
/// （如 98%），是 UI 健康度的首选口径。
struct SystemHealthReading: Equatable {
    let percent: Double
    let readAt: Date
}
