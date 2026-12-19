import Foundation

/// Location log bookkeeping: GPS summaries, per-approach visit traces, and repeat-line limits.
/// Logging only. Nothing here feeds back into presence decisions.
final class PresenceDiagnostics: @unchecked Sendable {
    static let shared = PresenceDiagnostics()

    struct GpsSummary {
        let fixes: Int
        let processed: Int
        let throttled: Int
        let stale: Int
        let longestGapSeconds: Int
        let accuracyBest: Int?
        let accuracyMedian: Int?
        let accuracyWorst: Int?
        let maxSpeed: Double?
    }

    struct LogLine {
        let message: String
        let level: String
    }

    private struct VisitTrace {
        let venue: String
        let nearAt: Date
        var lastFixAt: Date
        var firstInsideAt: Date?
        var lastInsideAt: Date?
        var confirmedAt: Date?
        var uploadedAt: Date?
        var insideFixes = 0
        var dwellResets = 0
        var longestGap: TimeInterval = 0
        var drivingHeld = false
        var drivingWaitLogged = false
        var held = false
        var neverCount = false
        var savedNo = false
        var uploadFailed = false
        var counted = false
    }

    private static let summaryInterval: TimeInterval = 300
    private static let traceStartEdgeMeters = 15.0
    private static let traceEndEdgeMeters = 40.0
    private static let repeatInterval: TimeInterval = 60

    private let lock = NSLock()

    private var summaryStartedAt: Date?
    private var fixes = 0
    private var processed = 0
    private var throttled = 0
    private var stale = 0
    private var longestGap: TimeInterval = 0
    private var accuracies: [Double] = []
    private var maxSpeed: Double?

    private var traces: [String: VisitTrace] = [:]

    private var repeatLastAt: [String: Date] = [:]
    private var repeatLastType: [String: String] = [:]

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    // MARK: - GPS summary

    /// Counts one GPS callback. Returns a summary when 5 minutes have passed since the last one.
    func recordGpsCallback(
        accuracy: Double,
        speed: Double,
        fresh: Bool,
        processed didProcess: Bool,
        gapSeconds: TimeInterval,
        now: Date
    ) -> GpsSummary? {
        locked {
            if self.summaryStartedAt == nil { self.summaryStartedAt = now }
            self.fixes += 1
            if didProcess { self.processed += 1 } else { self.throttled += 1 }
            if !fresh { self.stale += 1 }
            self.longestGap = max(self.longestGap, gapSeconds)
            if accuracy > 0 { self.accuracies.append(accuracy) }
            if speed >= 0 { self.maxSpeed = max(self.maxSpeed ?? 0, speed) }

            guard let start = self.summaryStartedAt,
                  now.timeIntervalSince(start) >= Self.summaryInterval
            else { return nil }

            let sorted = self.accuracies.sorted()
            let summary = GpsSummary(
                fixes: self.fixes,
                processed: self.processed,
                throttled: self.throttled,
                stale: self.stale,
                longestGapSeconds: Int(self.longestGap.rounded()),
                accuracyBest: sorted.first.map { Int($0.rounded()) },
                accuracyMedian: sorted.isEmpty ? nil : Int(sorted[sorted.count / 2].rounded()),
                accuracyWorst: sorted.last.map { Int($0.rounded()) },
                maxSpeed: self.maxSpeed
            )
            self.summaryStartedAt = now
            self.fixes = 0
            self.processed = 0
            self.throttled = 0
            self.stale = 0
            self.longestGap = 0
            self.accuracies.removeAll(keepingCapacity: true)
            self.maxSpeed = nil
            return summary
        }
    }

    // MARK: - Visit traces

    /// Starts a trace when a bar edge is ≤15 m, ends it (and returns its line) when > 40 m.
    func updateVisitTraces(scores: [(name: String, edge: Double, inside: Bool)], now: Date) -> [LogLine] {
        locked {
            var lines: [LogLine] = []
            for score in scores {
                let edge = score.inside ? 0 : score.edge
                if var trace = self.traces[score.name] {
                    trace.longestGap = max(trace.longestGap, now.timeIntervalSince(trace.lastFixAt))
                    trace.lastFixAt = now
                    if score.inside {
                        trace.insideFixes += 1
                        if trace.firstInsideAt == nil { trace.firstInsideAt = now }
                        trace.lastInsideAt = now
                    }
                    if edge > Self.traceEndEdgeMeters {
                        self.traces.removeValue(forKey: score.name)
                        lines.append(self.finishLine(trace, leftAt: now))
                    } else {
                        self.traces[score.name] = trace
                    }
                } else if edge <= Self.traceStartEdgeMeters {
                    var trace = VisitTrace(venue: score.name, nearAt: now, lastFixAt: now)
                    if score.inside {
                        trace.insideFixes = 1
                        trace.firstInsideAt = now
                        trace.lastInsideAt = now
                    }
                    self.traces[score.name] = trace
                }
            }
            return lines
        }
    }

    func noteDwellReset(venue: String) {
        mutateTrace(venue) { $0.dwellResets += 1 }
    }

    func noteConfirmed(venue: String, at date: Date) {
        mutateTrace(venue) { trace in
            if trace.confirmedAt == nil { trace.confirmedAt = date }
        }
    }

    /// True the first time this approach waits on recent driving (log once per approach).
    func noteDrivingHold(venue: String) -> Bool {
        locked {
            guard var trace = self.traces[venue] else { return true }
            trace.drivingHeld = true
            let first = !trace.drivingWaitLogged
            trace.drivingWaitLogged = true
            self.traces[venue] = trace
            return first
        }
    }

    func noteHeldForConfirm(venue: String) {
        mutateTrace(venue) { $0.held = true }
    }

    func noteSuppressed(venue: String, neverCount: Bool) {
        mutateTrace(venue) { trace in
            if neverCount { trace.neverCount = true } else { trace.savedNo = true }
        }
    }

    func noteCounted(venue: String) {
        mutateTrace(venue) { $0.counted = true }
    }

    /// Marks the upload and returns seconds since the approach's first inside fix, if known.
    func noteUploaded(venue: String, at date: Date) -> Int? {
        locked {
            guard var trace = self.traces[venue] else { return nil }
            if trace.uploadedAt == nil { trace.uploadedAt = date }
            trace.counted = true
            self.traces[venue] = trace
            return trace.firstInsideAt.map { Int(date.timeIntervalSince($0).rounded()) }
        }
    }

    func noteUploadFailed(venue: String) {
        mutateTrace(venue) { $0.uploadFailed = true }
    }

    private func mutateTrace(_ venue: String, _ change: (inout VisitTrace) -> Void) {
        locked {
            guard var trace = self.traces[venue] else { return }
            change(&trace)
            self.traces[venue] = trace
        }
    }

    private func finishLine(_ trace: VisitTrace, leftAt: Date) -> LogLine {
        let result: String
        var level = "info"
        if trace.counted || trace.uploadedAt != nil {
            result = "counted"
        } else if trace.neverCount {
            result = "never-count"
        } else if trace.savedNo {
            result = "saved-no"
        } else if trace.uploadFailed {
            result = "upload-failed"
        } else if trace.held {
            result = "held"
        } else if trace.drivingHeld {
            result = "driving"
        } else if let first = trace.firstInsideAt {
            result = "unconfirmed"
            let span = (trace.lastInsideAt ?? first).timeIntervalSince(first)
            if span >= 60 || trace.longestGap >= 60 { level = "warn" }
        } else {
            result = "passed-by"
        }
        let message =
            "visit trace \(trace.venue): near=\(Self.clock(trace.nearAt)) firstInside=\(Self.clock(trace.firstInsideAt)) confirmed=\(Self.clock(trace.confirmedAt)) uploaded=\(Self.clock(trace.uploadedAt)) left=\(Self.clock(leftAt)) insideFixes=\(trace.insideFixes) dwellResets=\(trace.dwellResets) longestGap=\(Int(trace.longestGap.rounded()))s result=\(result)"
        return LogLine(message: message, level: level)
    }

    // MARK: - Repeat-line limit

    /// At most once per 60 s per venue and message type; a change of type for the venue always logs.
    func shouldLogRepeat(type: String, venue: String, now: Date = Date()) -> Bool {
        locked {
            let key = "\(type)|\(venue)"
            let typeChanged = self.repeatLastType[venue] != type
            self.repeatLastType[venue] = type
            if !typeChanged, let last = self.repeatLastAt[key],
               now.timeIntervalSince(last) < Self.repeatInterval {
                return false
            }
            self.repeatLastAt[key] = now
            return true
        }
    }

    // MARK: - Formatting

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/New_York")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func clock(_ date: Date?) -> String {
        guard let date else { return "-" }
        return clockFormatter.string(from: date)
    }
}
