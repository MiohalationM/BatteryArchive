import Foundation
import Darwin

/// 持久化恢复记录存储（支持注入路径与 root 属主校验开关，方便无 root 单元测试与真机加固共用）。
public struct SleepOverrideRecordStore: Sendable {
    public static let defaultDirectoryURL = URL(fileURLWithPath: "/Library/Application Support/BatteryArchive", isDirectory: true)
    public static let defaultRecordFileName = "sleep-override.json"
    public static let defaultLegacyRecordURL = URL(fileURLWithPath: "/var/run/com.batteryarchive.sleep-override")

    public let directoryURL: URL
    public let recordURL: URL
    public let legacyRecordURL: URL
    public let enforceRootOwnership: Bool

    public init(
        directoryURL: URL = Self.defaultDirectoryURL,
        recordFileName: String = Self.defaultRecordFileName,
        legacyRecordURL: URL = Self.defaultLegacyRecordURL,
        enforceRootOwnership: Bool = true
    ) {
        self.directoryURL = directoryURL
        self.recordURL = directoryURL.appendingPathComponent(recordFileName)
        self.legacyRecordURL = legacyRecordURL
        self.enforceRootOwnership = enforceRootOwnership
    }

    public func hasRecoveryRecord() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: recordURL.path) || fm.fileExists(atPath: legacyRecordURL.path)
    }

    public func readRecord() -> SleepOverrideRecord? {
        guard !isSymlink(atPath: recordURL.path),
              let data = try? Data(contentsOf: recordURL)
        else { return nil }
        return try? JSONDecoder().decode(SleepOverrideRecord.self, from: data)
    }

    public func writeRecord(_ record: SleepOverrideRecord) -> Bool {
        guard ensureSecureDirectory() else { return false }
        if fileExistsOrIsSymlink(atPath: recordURL.path), isSymlink(atPath: recordURL.path) {
            return false
        }
        guard let data = try? JSONEncoder().encode(record) else { return false }
        let tempURL = directoryURL.appendingPathComponent(".\(recordURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tempURL, options: [])
            if chmod(tempURL.path, 0o600) != 0 {
                try? FileManager.default.removeItem(at: tempURL)
                return false
            }
            if enforceRootOwnership, chown(tempURL.path, 0, 0) != 0 {
                try? FileManager.default.removeItem(at: tempURL)
                return false
            }
            let fd = open(tempURL.path, O_RDONLY)
            if fd >= 0 {
                _ = fsync(fd)
                close(fd)
            }
            if rename(tempURL.path, recordURL.path) != 0 {
                try? FileManager.default.removeItem(at: tempURL)
                return false
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
    }

    public func clearRecord() -> Bool {
        let fm = FileManager.default
        var ok = true
        for path in [recordURL.path, legacyRecordURL.path] {
            if fileExistsOrIsSymlink(atPath: path) {
                do {
                    try fm.removeItem(atPath: path)
                } catch {
                    if fileExistsOrIsSymlink(atPath: path) {
                        ok = false
                    }
                }
            }
        }
        return ok && !hasRecoveryRecord()
    }

    private func ensureSecureDirectory() -> Bool {
        let parentPath = directoryURL.deletingLastPathComponent().path
        if isSymlink(atPath: parentPath) {
            return false
        }
        var st = stat()
        if lstat(directoryURL.path, &st) == 0 {
            let mode = st.st_mode & S_IFMT
            guard mode == S_IFDIR else { return false }
        } else {
            do {
                try FileManager.default.createDirectory(
                    at: directoryURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return false
            }
            guard lstat(directoryURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                return false
            }
        }

        if enforceRootOwnership {
            guard chown(directoryURL.path, 0, 0) == 0 else { return false }
        }
        guard chmod(directoryURL.path, 0o700) == 0 else { return false }
        return true
    }

    private func isSymlink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private func fileExistsOrIsSymlink(atPath path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }
}

/// 带超时与 SIGTERM -> SIGKILL 强杀保护的轻量同步子进程执行器（供 Helper `pmset`、主应用后台线程与单元测试共用）。
public enum TimedProcessRunner {
    public struct Result: Equatable, Sendable {
        public let terminationStatus: Int32
        public let timedOut: Bool
        public let stderr: Data

        public var succeeded: Bool { !timedOut && terminationStatus == 0 }
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    public static func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval = 3.0,
        killGrace: TimeInterval = 1.0,
        captureStderr: Bool = false
    ) -> Result? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice

        let errorPipe: Pipe? = captureStderr ? Pipe() : nil
        if let errorPipe {
            process.standardError = errorPipe
        } else {
            process.standardError = FileHandle.nullDevice
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        let stderrBox = DataBox()
        let group = DispatchGroup()
        if let errorPipe {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                stderrBox.set(errorPipe.fileHandleForReading.readDataToEndOfFile())
                group.leave()
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + max(0.05, timeout)
        while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }

        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let killDeadline = ProcessInfo.processInfo.systemUptime + max(0.05, killGrace)
            while process.isRunning, ProcessInfo.processInfo.systemUptime < killDeadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }

        process.waitUntilExit()
        if errorPipe != nil {
            _ = group.wait(timeout: .now() + 1.0)
        }

        return Result(
            terminationStatus: process.terminationStatus,
            timedOut: timedOut,
            stderr: stderrBox.get()
        )
    }
}
