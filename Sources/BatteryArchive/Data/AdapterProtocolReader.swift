import Foundation
import IOKit

/// 零特权解析 macOS IORegistry 充电端口与握手协议详情：
/// 1. 优先读取 `IOPortFeaturePowerSource`（`WinningPowerSourceOption` + `PowerSourceOptions`），
///    精准识别 `MagSafe 3` vs `USB-C` 端口号、当前胜出协议、协商电压电流及充电器广播的全部 PDO 档位；
/// 2. 联合同端口 `IOPortTransportComponentCCUSBPDSOP`（1-based `Specification Revision`）与 `SOP'`（E-Marker 线缆）；
/// 3. 回退并融合 `AppleSmartBattery` 的 `AdapterDetails` / `FedDetails`（修正 0-based `FedPdSpecRevision`：2 = PD 3.0）
///    / `PortControllerInfo`（`PortControllerNEprPDOs`），兼容旧版 macOS 与 Intel MacBook。
enum AdapterProtocolReader {
    /// 供纯单元测试注入的端口供电快照（与 IORegistry 属性字典一一对应）。
    struct PortPowerSnapshot: Sendable {
        let portTypeDescription: String?
        let portNumber: Int?
        let powerSourceName: String?
        let winningVoltageMV: Int?
        let winningCurrentMA: Int?
        let winningPowerMW: Int?
        let winningClass: String?
        let winningUUID: String?
        let options: [RawPowerOption]
        /// 来自同端口 `IOPortTransportComponentCCUSBPDSOP` 的 1-based 规范版本（1=PD 1.0, 2=PD 2.0, 3=PD 3.0）。
        let sopSpecRevision: Int?
        /// 同端口是否存在 `IOPortTransportComponentCCUSBPDSOPp`（带 E-Marker 芯片线缆）。
        let hasEMarkerCable: Bool
    }

    struct RawPowerOption: Equatable, Sendable {
        let voltageMV: Int
        let maxCurrentMA: Int
        let maxPowerMW: Int
        let optionClass: String?
        let uuid: String?
    }

    /// 供纯单元测试注入的 `AppleSmartBattery` 侧适配器补充快照。
    struct SmartBatteryAdapterSnapshot: Sendable {
        let watts: Double
        let voltageMV: Int?
        let currentMA: Int?
        let description: String?
        /// `FedDetails.FedPdSpecRevision`（USB-PD 报文头 0-based 编码：0=PD 1.0, 1=PD 2.0, 2=PD 3.0, 3=PD 3.1）。
        let fedPdSpecRevision: Int?
        /// `PortControllerInfo.PortControllerNEprPDOs` 是否 > 0。
        let hasEprPDOs: Bool
        let hvcMenu: [RawPowerOption]
        let activeHvcIndex: Int?
    }

    // MARK: - 实时 IORegistry 读取

    static func readCurrentHandshake(smartBatteryService: io_registry_entry_t) -> AdapterHandshakeDetails? {
        let portSnapshot = readActivePortPowerSnapshot()
        let batterySnapshot = readSmartBatterySnapshot(service: smartBatteryService)
        return resolve(port: portSnapshot, battery: batterySnapshot)
    }

    // MARK: - 纯解析融合引擎（单测全覆盖）

    static func resolve(
        port: PortPowerSnapshot?,
        battery: SmartBatteryAdapterSnapshot?
    ) -> AdapterHandshakeDetails? {
        guard port != nil || battery != nil else { return nil }

        let portKind = resolvePortKind(
            portTypeDescription: port?.portTypeDescription,
            adapterDescription: battery?.description
        )
        let portNumber = port?.portNumber

        let negotiatedMV = positiveInt(port?.winningVoltageMV) ?? positiveInt(battery?.voltageMV)
        let negotiatedMA = positiveInt(port?.winningCurrentMA) ?? positiveInt(battery?.currentMA)

        let rawOptions: [RawPowerOption]
        if let portOptions = port?.options, !portOptions.isEmpty {
            rawOptions = portOptions
        } else if let hvc = battery?.hvcMenu, !hvc.isEmpty {
            rawOptions = hvc
        } else {
            rawOptions = []
        }

        let isWinningPPS = isProgrammableOptionClass(port?.winningClass)
        let maxOptionVoltage = rawOptions.map(\.voltageMV).max() ?? 0
        let isEPR = (battery?.hasEprPDOs == true)
            || (negotiatedMV ?? 0) > 21_000
            || maxOptionVoltage > 21_000

        let protocolName = resolveProtocolName(
            powerSourceName: port?.powerSourceName,
            adapterDescription: battery?.description,
            sopSpecRevision: port?.sopSpecRevision,
            fedPdSpecRevision: battery?.fedPdSpecRevision,
            isEPR: isEPR,
            isPPS: isWinningPPS
        )

        let normalizedOptions = normalizeOptions(
            rawOptions,
            winningUUID: port?.winningUUID,
            winningVoltageMV: negotiatedMV,
            winningCurrentMA: negotiatedMA,
            activeHvcIndex: (port?.options.isEmpty ?? true) ? battery?.activeHvcIndex : nil
        )

        let ratedWatts: Double = {
            if let bw = battery?.watts, bw > 0 { return bw }
            if let mw = port?.winningPowerMW, mw > 0 { return Double(mw) / 1_000.0 }
            if let mv = negotiatedMV, let ma = negotiatedMA {
                return Double(mv) * Double(ma) / 1_000_000.0
            }
            return 0
        }()

        guard ratedWatts > 0 || negotiatedMV != nil || portKind != nil || (protocolName != "未知" && protocolName != L("未知")) else {
            return nil
        }

        return AdapterHandshakeDetails(
            portKind: portKind,
            portNumber: portNumber,
            protocolName: protocolName,
            negotiatedVoltageMillivolts: negotiatedMV,
            negotiatedCurrentMilliamps: negotiatedMA,
            ratedWatts: ratedWatts,
            isEPR: isEPR,
            isPPS: isWinningPPS,
            hasEMarkerCable: port?.hasEMarkerCable == true,
            supportedOptions: normalizedOptions
        )
    }

    static func resolvePortKind(
        portTypeDescription: String?,
        adapterDescription: String?
    ) -> AdapterPortKind? {
        if let raw = portTypeDescription?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty
        {
            if raw.contains("magsafe 3") || raw.contains("magsafe3") {
                return .magSafe3
            }
            if raw.contains("magsafe") {
                return .magSafeLegacy
            }
            if raw.contains("usb-c") || raw.contains("usbc") || raw.contains("type-c") || raw.contains("typec") {
                return .usbC
            }
            return .other
        }
        if let desc = adapterDescription?.lowercased() {
            if desc.contains("magsafe 3") || desc.contains("magsafe3") {
                return .magSafe3
            }
            if desc.contains("magsafe") {
                return .magSafeLegacy
            }
        }
        return nil
    }

    static func resolveProtocolName(
        powerSourceName: String?,
        adapterDescription: String?,
        sopSpecRevision: Int?,
        fedPdSpecRevision: Int?,
        isEPR: Bool,
        isPPS: Bool
    ) -> String {
        let source = powerSourceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerSource = source.lowercased()
        let lowerDesc = adapterDescription?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        let isPD = lowerSource.contains("usb-pd")
            || lowerSource == "pd"
            || lowerDesc.contains("pd charger")
            || lowerDesc.contains("usb-pd")
            || (lowerSource.isEmpty && (sopSpecRevision != nil || fedPdSpecRevision != nil))

        if isPD {
            if isEPR {
                return isPPS ? "USB-PD 3.1 EPR · PPS" : "USB-PD 3.1 EPR"
            }
            // SOP Specification Revision 为 1-based（1=1.0, 2=2.0, 3=3.0）；
            // FedPdSpecRevision 为 USB-PD 报文头 0-based 编码（0=1.0, 1=2.0, 2=3.0, 3=3.1）。
            let versionLabel: String
            if let sop = sopSpecRevision, sop > 0 {
                switch sop {
                case 4...: versionLabel = "USB-PD 3.1"
                case 3: versionLabel = "USB-PD 3.0"
                case 2: versionLabel = "USB-PD 2.0"
                default: versionLabel = "USB-PD"
                }
            } else if let fed = fedPdSpecRevision {
                switch fed {
                case 3...: versionLabel = "USB-PD 3.1"
                case 2: versionLabel = "USB-PD 3.0"
                case 1: versionLabel = "USB-PD 2.0"
                default: versionLabel = "USB-PD"
                }
            } else {
                versionLabel = "USB-PD"
            }
            return isPPS ? "\(versionLabel) PPS" : versionLabel
        }

        if lowerSource == "typec" || lowerSource.contains("type-c") || lowerSource.contains("usb-c") {
            return "Type-C"
        }
        if lowerSource.contains("brick") {
            return "Apple Brick ID"
        }
        if !source.isEmpty {
            return source
        }
        if lowerDesc.contains("usb") {
            return "USB"
        }
        return L("未知")
    }

    static func normalizeOptions(
        _ rawOptions: [RawPowerOption],
        winningUUID: String?,
        winningVoltageMV: Int?,
        winningCurrentMA: Int?,
        activeHvcIndex: Int?
    ) -> [AdapterPowerOption] {
        guard !rawOptions.isEmpty else { return [] }

        var matchedAny = false
        var deduplicated: [String: AdapterPowerOption] = [:]

        for (index, raw) in rawOptions.enumerated() {
            guard raw.voltageMV > 0, raw.maxCurrentMA > 0 else { continue }
            let isPPS = isProgrammableOptionClass(raw.optionClass)
            let isActive: Bool
            if let winningUUID, let uuid = raw.uuid, !winningUUID.isEmpty {
                isActive = (uuid == winningUUID)
            } else if let activeHvcIndex {
                isActive = (index == activeHvcIndex)
            } else if let wv = winningVoltageMV, let wa = winningCurrentMA {
                isActive = (raw.voltageMV == wv && raw.maxCurrentMA == wa)
            } else {
                isActive = false
            }
            if isActive { matchedAny = true }

            let option = AdapterPowerOption(
                voltageMillivolts: raw.voltageMV,
                maxCurrentMilliamps: raw.maxCurrentMA,
                maxPowerMilliwatts: raw.maxPowerMW > 0
                    ? raw.maxPowerMW
                    : Int((Double(raw.voltageMV) * Double(raw.maxCurrentMA) / 1_000.0).rounded()),
                isPPS: isPPS,
                isActive: isActive
            )
            if let existing = deduplicated[option.id] {
                if option.isActive && !existing.isActive {
                    deduplicated[option.id] = option
                }
            } else {
                deduplicated[option.id] = option
            }
        }

        // 若按精确电流未命中（例如充电头上报电流微差），回退按电压匹配最接近的当前档位
        if !matchedAny, let wv = winningVoltageMV {
            if let best = deduplicated.values
                .filter({ $0.voltageMillivolts == wv })
                .max(by: { $0.maxCurrentMilliamps < $1.maxCurrentMilliamps })
            {
                deduplicated[best.id] = AdapterPowerOption(
                    voltageMillivolts: best.voltageMillivolts,
                    maxCurrentMilliamps: best.maxCurrentMilliamps,
                    maxPowerMilliwatts: best.maxPowerMilliwatts,
                    isPPS: best.isPPS,
                    isActive: true
                )
            }
        }

        return deduplicated.values.sorted { lhs, rhs in
            if lhs.voltageMillivolts != rhs.voltageMillivolts {
                return lhs.voltageMillivolts < rhs.voltageMillivolts
            }
            if lhs.maxCurrentMilliamps != rhs.maxCurrentMilliamps {
                return lhs.maxCurrentMilliamps < rhs.maxCurrentMilliamps
            }
            return !lhs.isPPS && rhs.isPPS
        }
    }

    private static func isProgrammableOptionClass(_ rawClass: String?) -> Bool {
        guard let lower = rawClass?.lowercased() else { return false }
        return lower.contains("programmable") || lower.contains("pps") || lower.contains("apdo")
    }

    private static func positiveInt(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    // MARK: - IORegistry 遍历读取（零特权）

    private struct PortKey: Hashable {
        let portType: Int
        let portNumber: Int
    }

    private static func readActivePortPowerSnapshot() -> PortPowerSnapshot? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOPortFeaturePowerSource"),
            &iterator
        ) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var winningDict: [String: Any]?
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            guard let props = readProperties(entry),
                  props["WinningPowerSourceOption"] is [String: Any]
            else { continue }
            winningDict = props
            break
        }

        guard let props = winningDict,
              let winningOption = props["WinningPowerSourceOption"] as? [String: Any]
        else {
            return nil
        }

        let portTypeDescription = (props["ParentBuiltInPortTypeDescription"] as? String)
            ?? (props["ParentPortTypeDescription"] as? String)
        let portNumber = intValue(props["ParentBuiltInPortNumber"])
            ?? intValue(props["ParentPortNumber"])
        let portType = intValue(props["ParentBuiltInPortType"])
            ?? intValue(props["ParentPortType"])

        let optionsArray = (props["PowerSourceOptions"] as? [[String: Any]] ?? []).compactMap { dict -> RawPowerOption? in
            guard let mv = intValue(dict["Voltage (mV)"]),
                  let ma = intValue(dict["Max Current (mA)"]),
                  mv > 0, ma > 0
            else { return nil }
            let mw = intValue(dict["Max Power (mW)"]) ?? 0
            return RawPowerOption(
                voltageMV: mv,
                maxCurrentMA: ma,
                maxPowerMW: mw,
                optionClass: dict["Class"] as? String,
                uuid: dict["UUID"] as? String
            )
        }

        let matchedKey: PortKey? = if let portType, let portNumber {
            PortKey(portType: portType, portNumber: portNumber)
        } else {
            nil
        }
        let sopSpecRevision = matchedKey.flatMap { readSOPSpecRevision(for: $0) }
        let hasEMarker = matchedKey.map { hasSOPPrimeComponent(for: $0) } ?? false

        return PortPowerSnapshot(
            portTypeDescription: portTypeDescription,
            portNumber: portNumber,
            powerSourceName: props["PowerSourceName"] as? String,
            winningVoltageMV: intValue(winningOption["Voltage (mV)"]),
            winningCurrentMA: intValue(winningOption["Max Current (mA)"]),
            winningPowerMW: intValue(winningOption["Max Power (mW)"]),
            winningClass: winningOption["Class"] as? String,
            winningUUID: winningOption["UUID"] as? String,
            options: optionsArray,
            sopSpecRevision: sopSpecRevision,
            hasEMarkerCable: hasEMarker
        )
    }

    private static func readSOPSpecRevision(for target: PortKey) -> Int? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOPortTransportComponentCCUSBPDSOP"),
            &iterator
        ) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            guard let props = readProperties(entry),
                  let portType = intValue(props["ParentBuiltInPortType"]) ?? intValue(props["ParentPortType"]),
                  let portNumber = intValue(props["ParentBuiltInPortNumber"]) ?? intValue(props["ParentPortNumber"]),
                  PortKey(portType: portType, portNumber: portNumber) == target
            else { continue }
            if let rev = intValue(props["Specification Revision"]), rev > 0 {
                return rev
            }
        }
        return nil
    }

    private static func hasSOPPrimeComponent(for target: PortKey) -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOPortTransportComponentCCUSBPDSOPp"),
            &iterator
        ) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            guard let props = readProperties(entry),
                  let portType = intValue(props["ParentBuiltInPortType"]) ?? intValue(props["ParentPortType"]),
                  let portNumber = intValue(props["ParentBuiltInPortNumber"]) ?? intValue(props["ParentPortNumber"]),
                  PortKey(portType: portType, portNumber: portNumber) == target
            else { continue }
            return true
        }
        return false
    }

    private static func readSmartBatterySnapshot(service: io_registry_entry_t) -> SmartBatteryAdapterSnapshot? {
        let resolvedService: io_registry_entry_t
        let ownsService: Bool
        if service != 0 {
            resolvedService = service
            ownsService = false
        } else {
            resolvedService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            ownsService = resolvedService != 0
        }
        guard resolvedService != 0 else { return nil }
        defer { if ownsService { IOObjectRelease(resolvedService) } }

        let adapterDict = IORegistryEntryCreateCFProperty(
            resolvedService,
            "AdapterDetails" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? [String: Any]

        let watts = doubleValue(adapterDict?["Watts"])
            ?? doubleValue(adapterDict?["AdapterWatts"])
            ?? doubleValue(adapterDict?["RatedPower"])
            ?? 0
        let voltageMV = intValue(adapterDict?["AdapterVoltage"])
            ?? intValue(adapterDict?["Voltage"])
        let currentMA = intValue(adapterDict?["Current"])
            ?? intValue(adapterDict?["Amperage"])
        let description = adapterDict?["Description"] as? String
        let activeHvcIndex = intValue(adapterDict?["UsbHvcHvcIndex"])
        let hvcMenu = (adapterDict?["UsbHvcMenu"] as? [[String: Any]] ?? []).compactMap { dict -> RawPowerOption? in
            guard let mv = intValue(dict["MaxVoltage"]),
                  let ma = intValue(dict["MaxCurrent"]),
                  mv > 0, ma > 0
            else { return nil }
            return RawPowerOption(
                voltageMV: mv,
                maxCurrentMA: ma,
                maxPowerMW: Int((Double(mv) * Double(ma) / 1_000.0).rounded()),
                optionClass: nil,
                uuid: nil
            )
        }

        // 优先取外接已连接且报告 PD 版本的 FedDetails 条目
        var fedRevision: Int?
        if let fedDetails = IORegistryEntryCreateCFProperty(
            resolvedService,
            "FedDetails" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? [[String: Any]] {
            if let connected = fedDetails.first(where: {
                (intValue($0["FedExternalConnected"]) ?? 0) > 0 && (intValue($0["FedPdSpecRevision"]) ?? 0) > 0
            }) {
                fedRevision = intValue(connected["FedPdSpecRevision"])
            } else if let anyPD = fedDetails.first(where: { (intValue($0["FedPdSpecRevision"]) ?? 0) > 0 }) {
                fedRevision = intValue(anyPD["FedPdSpecRevision"])
            }
        }

        var hasEprPDOs = false
        if let controllers = IORegistryEntryCreateCFProperty(
            resolvedService,
            "PortControllerInfo" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? [[String: Any]] {
            hasEprPDOs = controllers.contains { (intValue($0["PortControllerNEprPDOs"]) ?? 0) > 0 }
        }

        guard adapterDict != nil || fedRevision != nil || hasEprPDOs else { return nil }
        return SmartBatteryAdapterSnapshot(
            watts: watts,
            voltageMV: voltageMV,
            currentMA: currentMA,
            description: description,
            fedPdSpecRevision: fedRevision,
            hasEprPDOs: hasEprPDOs,
            hvcMenu: hvcMenu,
            activeHvcIndex: activeHvcIndex
        )
    }

    private static func readProperties(_ entry: io_registry_entry_t) -> [String: Any]? {
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = unmanaged?.takeRetainedValue() as? [String: Any]
        else {
            return nil
        }
        return dict
    }

    private static func intValue(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return number.intValue
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return number.doubleValue
    }
}
