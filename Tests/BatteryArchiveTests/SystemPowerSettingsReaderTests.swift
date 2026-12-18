import Foundation
import Testing
@testable import BatteryArchive

@Suite("SystemPowerSettingsReader 系统插电不休眠读取")
struct SystemPowerSettingsReaderTests {
    @Test("解析 PowerManagement plist：AC System Sleep Timer == 0 为已开启，> 0 为未开启")
    func parsePowerManagementPlistValues() throws {
        let enabledDict: [String: Any] = [
            "AC Power": [
                "Display Sleep Timer": 10,
                "System Sleep Timer": 0,
            ],
            "Battery Power": [
                "System Sleep Timer": 1,
            ],
        ]
        let enabledData = try PropertyListSerialization.data(
            fromPropertyList: enabledDict,
            format: .binary,
            options: 0
        )
        #expect(SystemPowerSettingsReader.parsePowerManagementPlist(enabledData) == .enabled)

        let disabledDict: [String: Any] = [
            "AC Power": [
                "System Sleep Timer": 15,
            ],
        ]
        let disabledData = try PropertyListSerialization.data(
            fromPropertyList: disabledDict,
            format: .xml,
            options: 0
        )
        #expect(SystemPowerSettingsReader.parsePowerManagementPlist(disabledData) == .disabled(sleepMinutes: 15))
    }

    @Test("plist 缺失键或类型为布尔值时安全返回 nil")
    func parsePowerManagementPlistEdgeCases() throws {
        let batteryOnlyDict: [String: Any] = [
            "Battery Power": ["System Sleep Timer": 0],
        ]
        let batteryOnlyData = try PropertyListSerialization.data(
            fromPropertyList: batteryOnlyDict,
            format: .xml,
            options: 0
        )
        #expect(SystemPowerSettingsReader.parsePowerManagementPlist(batteryOnlyData) == nil)

        let booleanDict: [String: Any] = [
            "AC Power": ["System Sleep Timer": false],
        ]
        let booleanData = try PropertyListSerialization.data(
            fromPropertyList: booleanDict,
            format: .xml,
            options: 0
        )
        #expect(SystemPowerSettingsReader.parsePowerManagementPlist(booleanData) == nil)
        #expect(SystemPowerSettingsReader.parsePowerManagementPlist(Data("not a plist".utf8)) == nil)
    }

    @Test("主 plist 缺失该键时回退扫描带硬件 UUID 的 PowerManagement plist")
    func fallbackToHardwareUUIDPlist() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ba-pm-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let primaryData = try PropertyListSerialization.data(
            fromPropertyList: ["AC Power": ["Display Sleep Timer": 10]],
            format: .binary,
            options: 0
        )
        try primaryData.write(to: tempDir.appendingPathComponent("com.apple.PowerManagement.plist"))

        let uuidData = try PropertyListSerialization.data(
            fromPropertyList: ["AC Power": ["System Sleep Timer": 0]],
            format: .binary,
            options: 0
        )
        try uuidData.write(
            to: tempDir.appendingPathComponent("com.apple.PowerManagement.7125A8F0-8215-5E85-98B7-FC766DFCF0C8.plist")
        )

        #expect(SystemPowerSettingsReader.readFromPlist(preferencesDirectory: tempDir) == .enabled)
    }

    @Test("解析 pmset -g custom 文本准确区分 Battery Power 与 AC Power")
    func parsePmsetCustomOutput() {
        let acEnabled = """
        Battery Power:
         displaysleep         2
         sleep                1
        AC Power:
         displaysleep         10
         sleep                0
         disksleep            10
        """
        #expect(SystemPowerSettingsReader.parsePmsetCustomOutput(acEnabled) == .enabled)

        let acDisabled = """
        Battery Power:
         sleep                0
        AC Power:
         displaysleep         10
         sleep                20
        """
        #expect(SystemPowerSettingsReader.parsePmsetCustomOutput(acDisabled) == .disabled(sleepMinutes: 20))

        let batteryOnly = """
        Battery Power:
         sleep                0
        """
        #expect(SystemPowerSettingsReader.parsePmsetCustomOutput(batteryOnly) == nil)
    }
}
