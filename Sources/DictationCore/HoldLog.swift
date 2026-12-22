import Darwin
import Foundation
import os

public struct AppInstance: Encodable, Sendable {
    let pid: Int32
    let bundlePath: String

    public init(pid: Int32, bundlePath: String) {
        self.pid = pid
        self.bundlePath = bundlePath
    }
}

private struct Lifecycle: Encodable, Sendable {
    let event: String
    let timestamp = Date()
    let pid = ProcessInfo.processInfo.processIdentifier
    let bundlePath = Bundle.main.bundlePath
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    let otherInstances: [AppInstance]
}

/// The main actor only snapshots values and orders jobs. Neither the device
/// query nor the previous write needs to finish before the next key event.
@MainActor
public final class HoldLog {
    public nonisolated static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/VoiceDictation", isDirectory: true)

    /// Creates the log folder (owner-only, like the log) so Finder can show it
    /// before logging is on. Writes no log file.
    public nonisolated static func revealableFolder(_ folder: URL = HoldLog.folder) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    public var enabled: Bool {
        didSet { if !enabled { generation += 1 } }
    }
    private var generation = 0
    private var tail: Task<Void, Never>?
    private let files: LogFiles
    private var reported = false
    private let report: (Error) -> Void

    public init(enabled: Bool, folder: URL = HoldLog.folder, sizeLimit: Int = 5_000_000,
                report: @escaping (Error) -> Void = { error in
                    Logger(subsystem: "com.firstmate.VoiceDictation", category: "HoldLog")
                        .error("Local dictation log failed: \(error.localizedDescription, privacy: .public)")
                }) {
        self.enabled = enabled
        self.files = LogFiles(folder: folder, sizeLimit: sizeLimit)
        self.report = report
    }

    public func launch(otherInstances: [AppInstance]) {
        let start = Lifecycle(event: "app_start", otherInstances: otherInstances)
        enqueue { files in
            try await files.append(start)
            if !otherInstances.isEmpty {
                try await files.append(Lifecycle(event: "app_exit_duplicate", otherInstances: otherInstances))
            }
        }
    }

    public func submit(_ trace: HoldTrace?) {
        guard enabled, let trace else { return }
        let snapshot = trace.record, samples = trace.samples, device = trace.device
        let captureDevice = trace.captureDevice, outputDevice = trace.outputDevice
        enqueue { [generation] files in
            var record = snapshot
            let source = await device.value
            record.input.deviceName = source.name
            record.input.deviceUid = source.uid
            let capture = await captureDevice?.value
            record.input.captureDeviceName = capture?.name
            record.input.captureDeviceUid = capture?.uid
            record.input.outputDeviceName = await outputDevice?.value.name
            let levels = await files.levels(samples)
            record.input.peakDbfs = levels.peak
            record.input.rmsDbfs = levels.rms
            guard self.generation == generation else { return }
            try await files.write(record, samples: samples)
        }
    }

    public func flush() async { await tail?.value }

    private func enqueue(_ write: @escaping @MainActor (LogFiles) async throws -> Void) {
        guard enabled else { return }
        tail = Task(priority: .utility) { [tail, files, generation] in
            await tail?.value
            guard self.generation == generation else { return }
            do { try await write(files) }
            catch { self.reportOnce(error) }
        }
    }

    private func reportOnce(_ error: Error) {
        guard !reported else { return }
        reported = true
        report(error)
    }
}

private actor LogFiles {
    private let folder: URL
    private let sizeLimit: Int
    private let fm = FileManager.default

    init(folder: URL, sizeLimit: Int) {
        self.folder = folder
        self.sizeLimit = sizeLimit
    }

    func levels(_ samples: [Int16]) -> AudioLevel {
        AudioLevel(samples)
    }

    func write(_ snapshot: HoldRecord, samples: [Int16]) throws {
        var record = snapshot
        var audioError: Error?
        if record.shouldSaveAudio {
            do {
                record.audioFile = try save(samples, id: record.holdId)
                try pruneAudio()
            } catch { audioError = error }
        }
        // A failed WAV must not cost us the diagnostic line as well.
        try append(record)
        if let audioError { throw audioError }
    }

    private var audio: URL { folder.appendingPathComponent("audio", isDirectory: true) }

    private func createFolder(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
    }

    private func save(_ samples: [Int16], id: UUID) throws -> String {
        try createFolder(audio)
        let file = audio.appendingPathComponent(id.uuidString + ".wav")
        try WavEncoder.encode(samples: samples).write(to: file, options: .atomic)
        return "audio/" + file.lastPathComponent
    }

    private func pruneAudio() throws {
        let files = try fm.contentsOfDirectory(at: audio, includingPropertiesForKeys: [.contentModificationDateKey])
        let dated = try files.filter {
            $0.pathExtension == "wav" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil
        }.compactMap { url -> (URL, Date)? in
            let info = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard info.isRegularFile == true, let date = info.contentModificationDate else { return nil }
            return (url, date)
        }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(20) {
            try fm.removeItem(at: url)
        }
    }

    func append(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(formatter.string(from: date))
        }
        var line = try encoder.encode(value)
        line.append(0x0A)
        try createFolder(folder)
        // A second process can be logging its duplicate exit during rotation.
        // Lock a stable inode, not the file that is about to be renamed.
        let lock = open(folder.appendingPathComponent(".lock").path, O_CREAT | O_WRONLY | O_EXLOCK | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        let file = folder.appendingPathComponent("holds.jsonl")
        if fm.fileExists(atPath: file.path) {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if size > 0 && size + line.count > sizeLimit {
                let backup = file.appendingPathExtension("1")
                if rename(file.path, backup.path) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        let fd = open(file.path, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: line)
        try handle.close()
    }
}
