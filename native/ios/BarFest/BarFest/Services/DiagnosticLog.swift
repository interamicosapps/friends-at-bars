import Foundation
import Combine
import UIKit

struct DiagnosticEntry: Identifiable, Equatable, Codable {
    let id: UUID
    let date: Date
    let category: String
    let level: String
    let message: String

    init(
        id: UUID = UUID(),
        date: Date = Date(),
        category: String,
        level: String = "info",
        message: String
    ) {
        self.id = id
        self.date = date
        self.category = category
        self.level = level
        self.message = message
    }
}

/// Ring buffer for the in-app Log screen (Cap `diagnosticLog` parity).
/// Test builds also keep the log on disk across restarts; production is memory-only.
@MainActor
final class DiagnosticLog: ObservableObject {
    static let shared = DiagnosticLog()

    private let maxEntries: Int
    @Published private(set) var entries: [DiagnosticEntry] = []
    private let store: DiagnosticLogStore?
    private var flushTaskId: UIBackgroundTaskIdentifier = .invalid

    private init() {
        if DevTestMode.isUIEnabled {
            maxEntries = DiagnosticLogStore.maxEntries
            let store = DiagnosticLogStore()
            self.store = store
            store.restore { [weak self] restored in
                Task { @MainActor in
                    self?.mergeRestored(restored)
                }
            }
        } else {
            maxEntries = 2000
            store = nil
        }
    }

    /// `date` is when the event happened; callers off the main actor pass it through.
    func append(category: String, message: String, level: String = "info", date: Date = Date()) {
        let entry = DiagnosticEntry(date: date, category: category, level: level, message: message)
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        store?.enqueue(entry)
    }

    /// Safe from CoreLocation / URLSession callbacks off the main actor.
    nonisolated static func log(category: String, message: String, level: String = "info") {
        let date = Date()
        Task { @MainActor in
            DiagnosticLog.shared.append(category: category, message: message, level: level, date: date)
        }
    }

    func clear() {
        entries.removeAll()
        store?.clear()
    }

    /// Writes buffered test-build entries now (used when the app enters the background).
    func flushToDisk() {
        guard let store else { return }
        if flushTaskId == .invalid {
            flushTaskId = UIApplication.shared.beginBackgroundTask(withName: "diagnostic-log-flush") { [weak self] in
                MainActor.assumeIsolated {
                    self?.endFlushTask()
                }
            }
        }
        store.flush { [weak self] in
            DispatchQueue.main.async {
                self?.endFlushTask()
            }
        }
    }

    private func endFlushTask() {
        guard flushTaskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(flushTaskId)
        flushTaskId = .invalid
    }

    private func mergeRestored(_ restored: [DiagnosticEntry]) {
        guard !restored.isEmpty else { return }
        let merged = restored + entries
        entries = Array(merged.suffix(maxEntries))
    }

    /// Plain-text dump for pasteboard (newest last).
    func exportText(limit: Int = 400) -> String {
        let slice = entries.suffix(limit)
        let df = ISO8601DateFormatter()
        return slice.map { entry in
            "[\(df.string(from: entry.date))] \(entry.level.uppercased()) \(entry.category): \(entry.message)"
        }.joined(separator: "\n")
    }
}

/// Test-build log file: one JSON entry per line in Application Support, excluded from
/// backup, readable after first unlock. All file work runs on `queue`.
final class DiagnosticLogStore: @unchecked Sendable {
    static let maxEntries = 5000
    private static let flushInterval: TimeInterval = 5
    private static let flushBatchSize = 50
    /// Rewrite the file down to `maxEntries` once it grows this far past the cap.
    private static let compactSlack = 1000

    private let queue = DispatchQueue(label: "com.barfest.diagnostic-log", qos: .utility)
    private let fileURL: URL?
    private var pending: [DiagnosticEntry] = []
    private var lineCount = 0
    private var timer: DispatchSourceTimer?

    init() {
        fileURL = Self.makeFileURL()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.flushInterval, repeating: Self.flushInterval)
        timer.setEventHandler { [weak self] in
            self?.flushLocked()
        }
        timer.resume()
        self.timer = timer
    }

    func restore(completion: @escaping ([DiagnosticEntry]) -> Void) {
        queue.async { [weak self] in
            guard let self, let url = self.fileURL,
                  let data = try? Data(contentsOf: url)
            else {
                completion([])
                return
            }
            let lines = data.split(separator: UInt8(ascii: "\n"))
            let decoder = JSONDecoder()
            let kept = lines.suffix(Self.maxEntries)
            let entries = kept.compactMap { try? decoder.decode(DiagnosticEntry.self, from: Data($0)) }
            self.lineCount = lines.count
            if lines.count > Self.maxEntries {
                self.rewriteLocked(lines: Array(kept))
            }
            completion(entries)
        }
    }

    func enqueue(_ entry: DiagnosticEntry) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.append(entry)
            if self.pending.count >= Self.flushBatchSize {
                self.flushLocked()
            }
        }
    }

    func flush(completion: @escaping () -> Void) {
        queue.async { [weak self] in
            self?.flushLocked()
            completion()
        }
    }

    func clear() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.removeAll()
            self.lineCount = 0
            if let url = self.fileURL {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func flushLocked() {
        guard !pending.isEmpty, let url = fileURL else { return }
        let encoder = JSONEncoder()
        var data = Data()
        for entry in pending {
            guard let line = try? encoder.encode(entry) else { continue }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }

        let fm = FileManager.default
        let succeeded: Bool
        if fm.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                if let previousOffset = try? handle.seekToEnd() {
                    do {
                        try handle.write(contentsOf: data)
                        succeeded = true
                    } catch {
                        try? handle.truncate(atOffset: previousOffset)
                        succeeded = false
                    }
                } else {
                    succeeded = false
                }
            } else {
                succeeded = false
            }
        } else {
            let created = fm.createFile(
                atPath: url.path,
                contents: data,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            if created {
                Self.excludeFromBackup(url)
            }
            succeeded = created
        }

        guard succeeded else {
            if pending.count > Self.maxEntries {
                pending.removeFirst(pending.count - Self.maxEntries)
            }
            return
        }

        let written = pending.count
        pending.removeAll()
        lineCount += written
        if lineCount > Self.maxEntries + Self.compactSlack,
           let all = try? Data(contentsOf: url) {
            let lines = all.split(separator: UInt8(ascii: "\n"))
            rewriteLocked(lines: Array(lines.suffix(Self.maxEntries)))
        }
    }

    private func rewriteLocked(lines: [Data.SubSequence]) {
        guard let url = fileURL else { return }
        var data = Data()
        for line in lines {
            data.append(contentsOf: line)
            data.append(UInt8(ascii: "\n"))
        }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            Self.excludeFromBackup(url)
            lineCount = lines.count
        } catch {}
    }

    private static func makeFileURL() -> URL? {
        let fm = FileManager.default
        guard let support = try? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let dir = support.appendingPathComponent("Diagnostics", isDirectory: true)
        try? fm.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        excludeFromBackup(dir)
        return dir.appendingPathComponent("diagnostic-log.jsonl")
    }

    private static func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }
}
