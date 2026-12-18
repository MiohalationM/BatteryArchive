import Foundation
import IOKit
import IOKit.ps

/// 硬件休眠控制能力探测结果（纯值类型，支持在单元测试中任意注入模拟台式机、Intel/Apple Silicon MacBook）。
struct HardwareWakeCapability: Equatable, Sendable {
    let hasInternalBattery: Bool
    let hasClamshellSensor: Bool

    /// 合盖不休眠需要配备内置电池与机盖传感器的便携式 MacBook（覆盖 Apple Silicon 与 Intel，排除台式机）。
    var supportsClosedLid: Bool {
        hasInternalBattery && hasClamshellSensor
    }

    var unsupportedClosedLidReason: String? {
        if supportsClosedLid { return nil }
        if !hasInternalBattery && !hasClamshellSensor {
            return L("当前为台式机型，无需合盖继续运行。")
        }
        if !hasClamshellSensor {
            return L("未检测到笔记本机盖传感器，无法使用合盖继续运行。")
        }
        return L("未检测到内置电池，无法使用合盖继续运行。")
    }

    static func detect() -> Self {
        Self(
            hasInternalBattery: detectInternalBattery(),
            hasClamshellSensor: detectClamshellSensor()
        )
    }

    private static func detectInternalBattery() -> Bool {
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [Any] {
            for item in sources {
                if let desc = IOPSGetPowerSourceDescription(info, item as CFTypeRef)?.takeUnretainedValue() as? [String: Any],
                   (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType {
                    return true
                }
            }
        }
        // 回退查 IORegistry AppleSmartBattery，防止瞬时 IOPS 读取缺口把 MacBook 误判为台式机。
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            IOObjectRelease(service)
            return true
        }
        return false
    }

    private static func detectClamshellSensor() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(
            root,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() is Bool
    }
}
