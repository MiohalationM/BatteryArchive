import Foundation
import IOKit

/// AppleSMC 原始字节与浮点/定点格式解码器（纯函数，与硬件解耦，便于单测验证 ABI 与边界值）。
enum SMCPowerDecoder {
    /// 80 字节 C ABI `SMCKeyData_t` 精确字节布局（arm64 / x86_64 实测 offsetof 验证）。
    static let packetSize = 80
    static let offsetKey = 0
    static let offsetKeyInfoDataSize = 28
    static let offsetKeyInfoDataType = 32
    static let offsetResult = 40
    static let offsetStatus = 41
    static let offsetData8 = 42
    static let offsetData32 = 44
    static let offsetBytes = 48

    static let selectorKernelIndex: UInt32 = 2
    static let commandReadKey: UInt8 = 5
    static let commandGetKeyInfo: UInt8 = 9

    static let typeFloat: UInt32 = fourCC("flt ")!
    static let typeSP78: UInt32 = fourCC("sp78")!
    static let typeFPE2: UInt32 = fourCC("fpe2")!
    static let typeSP87: UInt32 = fourCC("sp87")!
    static let typeSP96: UInt32 = fourCC("sp96")!
    static let typeSPB4: UInt32 = fourCC("spb4")!

    static func fourCC(_ name: String) -> UInt32? {
        let utf8 = Array(name.utf8)
        guard utf8.count == 4 else { return nil }
        return (UInt32(utf8[0]) << 24)
            | (UInt32(utf8[1]) << 16)
            | (UInt32(utf8[2]) << 8)
            | UInt32(utf8[3])
    }

    static func fourCCString(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 按主机字节序（小端）向 80 字节 SMC 包写入 UInt32。
    static func storeHostUInt32(_ value: UInt32, into buffer: inout [UInt8], at offset: Int) {
        guard offset >= 0, offset + 4 <= buffer.count else { return }
        let le = value.littleEndian
        buffer[offset] = UInt8(le & 0xff)
        buffer[offset + 1] = UInt8((le >> 8) & 0xff)
        buffer[offset + 2] = UInt8((le >> 16) & 0xff)
        buffer[offset + 3] = UInt8((le >> 24) & 0xff)
    }

    /// 按主机字节序（小端）从 80 字节 SMC 包读取 UInt32。
    static func loadHostUInt32(from buffer: [UInt8], at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= buffer.count else { return 0 }
        let raw = UInt32(buffer[offset])
            | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16)
            | (UInt32(buffer[offset + 3]) << 24)
        return UInt32(littleEndian: raw)
    }

    /// 解码常见 AppleSMC 功率数值类型（Apple Silicon 为小端 IEEE-754 `flt `，部分 Intel 机型为大端定点）。
    static func decodeValue(type: UInt32, bytes: ArraySlice<UInt8>) -> Double? {
        let count = bytes.count
        let start = bytes.startIndex
        switch type {
        case typeFloat:
            guard count == 4 else { return nil }
            let bits = UInt32(bytes[start])
                | (UInt32(bytes[start + 1]) << 8)
                | (UInt32(bytes[start + 2]) << 16)
                | (UInt32(bytes[start + 3]) << 24)
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case typeSP78:
            guard count == 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[start]) << 8) | UInt16(bytes[start + 1]))
            return Double(raw) / 256.0
        case typeSP87:
            guard count == 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[start]) << 8) | UInt16(bytes[start + 1]))
            return Double(raw) / 128.0
        case typeSP96:
            guard count == 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[start]) << 8) | UInt16(bytes[start + 1]))
            return Double(raw) / 64.0
        case typeSPB4:
            guard count == 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[start]) << 8) | UInt16(bytes[start + 1]))
            return Double(raw) / 16.0
        case typeFPE2:
            guard count == 2 else { return nil }
            let raw = (UInt16(bytes[start]) << 8) | UInt16(bytes[start + 1])
            return Double(raw) / 4.0
        default:
            return nil
        }
    }

    /// 整机总功耗 `PSTR` 合法化（单位：瓦特）；拒绝 0、负值、NaN 或不合理哨兵。
    static func normalizedSystemPower(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, raw > 0.05, raw < 500 else { return nil }
        return raw
    }

    /// 适配器输入功率 `PDTR` 合法化（单位：瓦特）；允许合法 0W。
    static func normalizedAdapterInputPower(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, raw >= 0, raw < 500 else { return nil }
        return raw
    }
}

/// 当 SMC `PSTR` 不可用时，基于 `AppleSmartBattery.PowerTelemetryData` 的 1Hz 硬件累加器差分
/// (`ΔAccumulatedSystemLoad / ΔSystemLoadAccumulatorCount`) 计算真实窗口均瓦，
/// 彻底规避 `SystemLoad` 每 35~60 秒锁存单点瞬时尖峰导致的均值与积分失真。
struct SystemLoadAccumulatorTracker: Sendable {
    private var lastAccumulatedMilliwattSeconds: Int64?
    private var lastCount: Int64?
    private var lastCountChangeMonotonic: TimeInterval?
    private var cachedAverageWatts: Double?
    private var cachedAtMonotonic: TimeInterval?

    static let maxFreshAge: TimeInterval = 120

    mutating func observe(
        accumulatedMilliwattSeconds: Int64?,
        count: Int64?,
        monotonic: TimeInterval
    ) -> Double? {
        guard monotonic.isFinite, monotonic >= 0 else { return nil }
        guard let acc = accumulatedMilliwattSeconds,
              let cnt = count,
              acc >= 0,
              cnt > 0
        else {
            return freshCachedValue(at: monotonic)
        }

        if let prevAcc = lastAccumulatedMilliwattSeconds,
           let prevCnt = lastCount,
           let prevMono = lastCountChangeMonotonic
        {
            if cnt < prevCnt || acc < prevAcc {
                // 硬件计数器重置（重启/异常）：重新建立基线，清空旧缓存
                lastAccumulatedMilliwattSeconds = acc
                lastCount = cnt
                lastCountChangeMonotonic = monotonic
                cachedAverageWatts = nil
                cachedAtMonotonic = nil
                return nil
            }
            if cnt == prevCnt {
                // 硬件批次尚未刷新，在新鲜期内沿用上一次真实 1Hz 硬件均值
                return freshCachedValue(at: monotonic)
            }

            let dCnt = cnt - prevCnt
            let dAcc = acc - prevAcc
            let dt = monotonic - prevMono
            lastAccumulatedMilliwattSeconds = acc
            lastCount = cnt
            lastCountChangeMonotonic = monotonic

            // 仅在计数步长与单调时间吻合且处于合理批次内时产出硬件均值（过滤休眠跳变或时钟异常）
            let tolerance = max(15.0, Double(dCnt) * 0.45)
            if dCnt >= 1, dCnt <= 180, dAcc > 0, dt > 0, abs(dt - Double(dCnt)) <= tolerance {
                let watts = Double(dAcc) / Double(dCnt) / 1_000.0
                if let valid = SMCPowerDecoder.normalizedSystemPower(watts) {
                    cachedAverageWatts = valid
                    cachedAtMonotonic = monotonic
                    return valid
                }
            }
            cachedAverageWatts = nil
            cachedAtMonotonic = nil
            return nil
        }

        lastAccumulatedMilliwattSeconds = acc
        lastCount = cnt
        lastCountChangeMonotonic = monotonic
        return nil
    }

    mutating func reset() {
        lastAccumulatedMilliwattSeconds = nil
        lastCount = nil
        lastCountChangeMonotonic = nil
        cachedAverageWatts = nil
        cachedAtMonotonic = nil
    }

    private func freshCachedValue(at monotonic: TimeInterval) -> Double? {
        guard let cached = cachedAverageWatts,
              let cachedAt = cachedAtMonotonic,
              monotonic >= cachedAt,
              monotonic - cachedAt <= Self.maxFreshAge
        else {
            return nil
        }
        return cached
    }
}

/// 零特权只读 AppleSMC 功率读取器：
/// - 在 Apple Silicon（M1–M5）与支持的 Intel Mac 上直接读取 1Hz 实时传感器 `PSTR`（整机功耗）与 `PDTR`（适配器输入）；
/// - 惰性建连、元数据缓存、断连自动重试一次；不支持或失败时静默返回 `nil`，由调用方平滑回退 IORegistry。
final class SMCReader: @unchecked Sendable {
    private struct KeyInfo {
        let dataSize: UInt32
        let dataType: UInt32
    }

    private let lock = NSLock()
    private var connection: io_connect_t = 0
    private var keyInfoCache: [UInt32: KeyInfo] = [:]
    private var missingKeys: Set<UInt32> = []
    private var serviceUnavailable = false

    private static let keyPSTR = SMCPowerDecoder.fourCC("PSTR")!
    private static let keyPDTR = SMCPowerDecoder.fourCC("PDTR")!

    deinit {
        lock.lock()
        let conn = connection
        connection = 0
        lock.unlock()
        if conn != 0 {
            IOServiceClose(conn)
        }
    }

    /// 实时整机总功耗（瓦特，来自 AppleSMC `PSTR`）。
    func readSystemTotalPower() -> Double? {
        SMCPowerDecoder.normalizedSystemPower(readNumericKey(Self.keyPSTR))
    }

    /// 实时适配器直流输入功率（瓦特，来自 AppleSMC `PDTR`）。
    func readAdapterInputPower() -> Double? {
        SMCPowerDecoder.normalizedAdapterInputPower(readNumericKey(Self.keyPDTR))
    }

    private func readNumericKey(_ key: UInt32) -> Double? {
        lock.lock()
        defer { lock.unlock() }

        guard !serviceUnavailable, !missingKeys.contains(key) else { return nil }
        if let value = readNumericKeyLocked(key) {
            return value
        }
        // 休眠唤醒或服务重置后连接可能失效：关闭重连并重试一次
        resetConnectionLocked()
        return readNumericKeyLocked(key)
    }

    private func readNumericKeyLocked(_ key: UInt32) -> Double? {
        guard ensureConnectionLocked() else { return nil }

        let info: KeyInfo
        if let cached = keyInfoCache[key] {
            info = cached
        } else {
            var input = [UInt8](repeating: 0, count: SMCPowerDecoder.packetSize)
            var output = [UInt8](repeating: 0, count: SMCPowerDecoder.packetSize)
            SMCPowerDecoder.storeHostUInt32(key, into: &input, at: SMCPowerDecoder.offsetKey)
            input[SMCPowerDecoder.offsetData8] = SMCPowerDecoder.commandGetKeyInfo
            guard callSMCLocked(input: input, output: &output) else { return nil }
            let resultCode = output[SMCPowerDecoder.offsetResult]
            guard resultCode == 0 else {
                // kSMCKeyNotFound (0x84)：当前机型无此键，缓存以免每次轮询反复探测
                if resultCode == 0x84 {
                    missingKeys.insert(key)
                }
                return nil
            }
            let size = SMCPowerDecoder.loadHostUInt32(from: output, at: SMCPowerDecoder.offsetKeyInfoDataSize)
            let type = SMCPowerDecoder.loadHostUInt32(from: output, at: SMCPowerDecoder.offsetKeyInfoDataType)
            guard size > 0, size <= 32 else { return nil }
            info = KeyInfo(dataSize: size, dataType: type)
            keyInfoCache[key] = info
        }

        var input = [UInt8](repeating: 0, count: SMCPowerDecoder.packetSize)
        var output = [UInt8](repeating: 0, count: SMCPowerDecoder.packetSize)
        SMCPowerDecoder.storeHostUInt32(key, into: &input, at: SMCPowerDecoder.offsetKey)
        SMCPowerDecoder.storeHostUInt32(info.dataSize, into: &input, at: SMCPowerDecoder.offsetKeyInfoDataSize)
        input[SMCPowerDecoder.offsetData8] = SMCPowerDecoder.commandReadKey
        guard callSMCLocked(input: input, output: &output),
              output[SMCPowerDecoder.offsetResult] == 0
        else {
            return nil
        }

        let start = SMCPowerDecoder.offsetBytes
        let end = start + Int(info.dataSize)
        guard end <= output.count else { return nil }
        return SMCPowerDecoder.decodeValue(type: info.dataType, bytes: output[start..<end])
    }

    private func ensureConnectionLocked() -> Bool {
        if connection != 0 { return true }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else {
            serviceUnavailable = true
            return false
        }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == kIOReturnSuccess, conn != 0 else { return false }
        connection = conn
        return true
    }

    private func resetConnectionLocked() {
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
        keyInfoCache.removeAll(keepingCapacity: true)
    }

    private func callSMCLocked(input: [UInt8], output: inout [UInt8]) -> Bool {
        var outSize = output.count
        let kr = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(
                    connection,
                    SMCPowerDecoder.selectorKernelIndex,
                    inPtr.baseAddress,
                    inPtr.count,
                    outPtr.baseAddress,
                    &outSize
                )
            }
        }
        return kr == kIOReturnSuccess && outSize == SMCPowerDecoder.packetSize
    }
}
