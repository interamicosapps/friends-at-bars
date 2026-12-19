import Combine
import CoreLocation
import Foundation

/// TEST-ONLY shadow presence detectors. Logs only — never writes Supabase or drives UI/engine.
final class ShadowPresenceLab: ObservableObject {
    static let shared = ShadowPresenceLab()

    enum TruthKind: String {
        case outsideNearby = "outside nearby"
        case inside = "inside"
        case left = "left"
    }

    struct TruthVenueOption: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let distanceM: Double
    }

    struct DetectorSummaryRow: Identifiable, Equatable {
        var id: String { name }
        let name: String
        var enters: Int = 0
        var exits: Int = 0
        var enterDelaySum: Double = 0
        var enterDelayCount: Int = 0
        var exitDelaySum: Double = 0
        var exitDelayCount: Int = 0
        var falseEnters: Int = 0
        var misses: Int = 0

        var avgEnterDelayText: String {
            guard enterDelayCount > 0 else { return "—" }
            return String(format: "%+.0fs", enterDelaySum / Double(enterDelayCount))
        }

        var avgExitDelayText: String {
            guard exitDelayCount > 0 else { return "—" }
            return String(format: "%+.0fs", exitDelaySum / Double(exitDelayCount))
        }
    }

    @Published private(set) var truthCandidates: [TruthVenueOption] = []
    @Published var selectedTruthVenue: String?
    @Published private(set) var summaryRows: [DetectorSummaryRow] = []

    private let queue = DispatchQueue(label: "com.barfest.shadow-presence-lab")
    private let truthWindow: TimeInterval = 10 * 60

    private var venues: [VenueRecord] = []
    private var lastLocation: CLLocation?
    private var lastScored: [ScoredVenue] = []
    /// Repeated "raw" lines: once per 60 s per nearest venue; an inside/outside change always logs.
    private var lastRawLogAtByVenue: [String: Date] = [:]
    private var lastRawInsideByVenue: [String: Bool] = [:]
    private var lastRawVenue: String?
    private var timer: DispatchSourceTimer?

    private var truthMarkers: [TruthMarker] = []
    private var missedLogged: Set<String> = []
    private var loggedNoRegionsWhenInUse = false

    /// detectorId|venue → last ENTER / EXIT times (for snapshots + deltas).
    private var lastEnterAt: [String: Date] = [:]
    private var lastExitAt: [String: Date] = [:]
    /// detectorId|venue → last ENTER was flagged FALSE ENTER.
    private var lastEnterWasFalse: [String: Bool] = [:]

    private var liveInsideVenue: String?
    private var fInsideVenue: String?
    private var stateB = DetectorState(id: "B fast")
    private var stateC = DetectorState(id: "C time")
    private var stateD = DetectorState(id: "D circle")
    private var stateE = DetectorState(id: "E accuracy-aware")
    private var stateG = DetectorState(id: "G padded outline")

    private let detectorIds = [
        "A live",
        "B fast",
        "C time",
        "D circle",
        "E accuracy-aware",
        "F ios",
        "G padded outline",
    ]

    private var metrics: [String: DetectorSummaryRow] = [:]

    private init() {
        self.resetMetricsLocked()
        self.publishSummary()
    }

    // MARK: - Public API

    func updateVenues(_ venues: [VenueRecord]) {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.venues = venues
            self.ensureTimer()
        }
    }

    func ingest(_ location: CLLocation) {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(location.timestamp) > 30 { return }
            self.ensureTimer()
            self.lastLocation = location
            let scored = self.scoreVenues(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude
            )
            self.lastScored = scored
            self.publishTruthCandidates(scored)
            self.maybeLogRaw(location: location, scored: scored)
            self.runDetectors(location: location, scored: scored, allowTimeOnly: false)
            self.checkMissed(now: Date())
        }
    }

    /// Engine feed events (doorstep on/off, etc.) into the shadow log filter.
    func noteFeed(_ message: String) {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.log("FEED \(message)")
        }
    }

    func recordLive(event: String, venue: String) {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let upper = event.uppercased()
            if upper == "ENTER" {
                self.liveInsideVenue = venue
                self.logDecision(
                    detector: "A live",
                    displayTag: "A live",
                    event: "ENTER",
                    venue: venue,
                    accuracy: self.lastLocation?.horizontalAccuracy,
                    now: Date()
                )
            } else if upper == "EXIT" {
                self.liveInsideVenue = nil
                self.logDecision(
                    detector: "A live",
                    displayTag: "A live",
                    event: "EXIT",
                    venue: venue,
                    accuracy: self.lastLocation?.horizontalAccuracy,
                    now: Date()
                )
            }
        }
    }

    /// iOS region / visit signals for detector F. `venue` nil → visit with no nearby center.
    func recordIOS(kind: String, event: String, venue: String?) {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let upper = event.uppercased()
            let tag = kind == "visit" ? "F ios-visit" : "F ios-region"
            guard let venue else {
                if kind == "visit" {
                    self.log("[\(tag)] \(upper) (no venue)")
                }
                return
            }
            if upper == "ENTER" {
                self.fInsideVenue = venue
            } else if upper == "EXIT" {
                if self.fInsideVenue == venue {
                    self.fInsideVenue = nil
                }
            }
            self.logDecision(
                detector: "F ios",
                displayTag: tag,
                event: upper,
                venue: venue,
                accuracy: nil,
                now: Date()
            )
        }
    }

    func recordIOSVisit(_ visit: CLVisit) {
        guard DevTestMode.isUIEnabled else { return }
        let isArrival = visit.departureDate == .distantFuture
        let event = isArrival ? "ENTER" : "EXIT"
        let coord = visit.coordinate
        queue.async { [weak self] in
            guard let self else { return }
            let nearest = self.nearestVenueCenter(latitude: coord.latitude, longitude: coord.longitude, maxMeters: 75)
            self.recordIOSOnQueue(kind: "visit", event: event, venue: nearest)
        }
    }

    /// Once per session when Always regions are unavailable (When In Use).
    func noteNoRegionsWhenInUse() {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.loggedNoRegionsWhenInUse else { return }
            self.loggedNoRegionsWhenInUse = true
            self.log("F: no regions (When In Use)")
        }
    }

    func markTruth(_ kind: TruthKind, venue: String, source: String) {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let now = Date()
            let marker = TruthMarker(kind: kind, venue: venue, at: now, source: source)
            self.truthMarkers.append(marker)
            self.log("TRUTH \(kind.rawValue) \(venue) [\(source)]")
            self.logTruthSnapshot(marker: marker)
        }
    }

    func resetSession() {
        guard DevTestMode.isUIEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.truthMarkers.removeAll()
            self.missedLogged.removeAll()
            self.lastEnterAt.removeAll()
            self.lastExitAt.removeAll()
            self.lastEnterWasFalse.removeAll()
            self.liveInsideVenue = nil
            self.fInsideVenue = nil
            self.loggedNoRegionsWhenInUse = false
            self.stateB = DetectorState(id: "B fast")
            self.stateC = DetectorState(id: "C time")
            self.stateD = DetectorState(id: "D circle")
            self.stateE = DetectorState(id: "E accuracy-aware")
            self.stateG = DetectorState(id: "G padded outline")
            self.lastRawLogAtByVenue.removeAll()
            self.lastRawInsideByVenue.removeAll()
            self.lastRawVenue = nil
            self.resetMetricsLocked()
            self.publishSummary()
            self.log("session reset")
        }
    }

    func summaryPlainText() -> String {
        let rows = self.summaryRows
        var lines: [String] = ["Shadow summary (this session)"]
        lines.append("detector\tenters\texits\tavgEnter\tavgExit\tfalseEnters\tmisses")
        for row in rows {
            lines.append(
                "\(row.name)\t\(row.enters)\t\(row.exits)\t\(row.avgEnterDelayText)\t\(row.avgExitDelayText)\t\(row.falseEnters)\t\(row.misses)"
            )
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Types

    private struct ScoredVenue {
        let name: String
        let centerDistance: Double
        let edgeDistance: Double
        let inside: Bool
    }

    private struct TruthMarker {
        let id: UUID
        let kind: TruthKind
        let venue: String
        let at: Date
        let source: String

        init(kind: TruthKind, venue: String, at: Date, source: String) {
            self.id = UUID()
            self.kind = kind
            self.venue = venue
            self.at = at
            self.source = source
        }
    }

    private struct DetectorState {
        let id: String
        var currentVenue: String?
        var outsideStreakStart: Date?
        var lastFixInsidePolygon: Bool?
        var insideStreakStart: Date?
        var lastFixInsideForC: Bool?
        var consecutiveCountInside: Int = 0
        var consecutiveExit: Int = 0
    }

    // MARK: - Timer

    private func ensureTimer() {
        if self.timer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: self.queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.timerTick()
        }
        t.resume()
        self.timer = t
    }

    private func timerTick() {
        let now = Date()
        if let location = self.lastLocation {
            self.runDetectors(location: location, scored: self.lastScored, allowTimeOnly: true)
        } else {
            self.evaluateBOutsideStreak(now: now, accuracy: nil)
            self.evaluateCTimeOnly(now: now, accuracy: nil)
        }
        self.checkMissed(now: now)
    }

    // MARK: - Scoring

    private func scoreVenues(latitude: Double, longitude: Double) -> [ScoredVenue] {
        var scored: [ScoredVenue] = []
        for venue in self.venues {
            guard venue.coordinates.count >= 2 else { continue }
            let corners = venue.resolvedCorners
            let inside = VenueFootprintGeometry.contains(
                latitude: latitude,
                longitude: longitude,
                corners: corners
            )
            let edge = VenueFootprintGeometry.distanceMetersToEdge(
                latitude: latitude,
                longitude: longitude,
                corners: corners
            )
            let center = VenueFootprintGeometry.haversineMeters(
                lat1: latitude,
                lon1: longitude,
                lat2: venue.centerLatitude,
                lon2: venue.centerLongitude
            )
            scored.append(
                ScoredVenue(
                    name: venue.name,
                    centerDistance: center,
                    edgeDistance: edge,
                    inside: inside
                )
            )
        }
        return scored.sorted { a, b in
            if a.inside != b.inside { return a.inside && !b.inside }
            return a.centerDistance < b.centerDistance
        }
    }

    private func nearestVenueCenter(latitude: Double, longitude: Double, maxMeters: Double) -> String? {
        var bestName: String?
        var bestDist = Double.greatestFiniteMagnitude
        for venue in self.venues {
            guard venue.coordinates.count >= 2 else { continue }
            let d = VenueFootprintGeometry.haversineMeters(
                lat1: latitude,
                lon1: longitude,
                lat2: venue.centerLatitude,
                lon2: venue.centerLongitude
            )
            if d <= maxMeters, d < bestDist {
                bestDist = d
                bestName = venue.name
            }
        }
        return bestName
    }

    private func publishTruthCandidates(_ scored: [ScoredVenue]) {
        let top = scored.prefix(5).map {
            TruthVenueOption(name: $0.name, distanceM: $0.centerDistance)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.truthCandidates = top
            if let selected = self.selectedTruthVenue,
               !top.contains(where: { $0.name == selected }),
               let first = top.first {
                self.selectedTruthVenue = first.name
            } else if self.selectedTruthVenue == nil {
                self.selectedTruthVenue = top.first?.name
            }
        }
    }

    // MARK: - Detectors

    private func runDetectors(location: CLLocation, scored: [ScoredVenue], allowTimeOnly: Bool) {
        let now = Date()
        let accuracy = location.horizontalAccuracy
        if !allowTimeOnly {
            self.evaluateB(scored: scored, accuracy: accuracy, now: now)
            self.evaluateD(scored: scored, accuracy: accuracy, now: now)
            self.evaluateE(scored: scored, accuracy: accuracy, now: now)
            self.evaluateG(scored: scored, accuracy: accuracy, now: now)
        } else {
            self.evaluateBOutsideStreak(now: now, accuracy: accuracy)
        }
        self.evaluateC(scored: scored, accuracy: accuracy, now: now, timeOnly: allowTimeOnly)
    }

    private func evaluateB(scored: [ScoredVenue], accuracy: Double, now: Date) {
        if let held = self.stateB.currentVenue,
           let score = scored.first(where: { $0.name == held }) {
            if score.inside {
                self.stateB.lastFixInsidePolygon = true
                self.stateB.outsideStreakStart = nil
            } else {
                if self.stateB.lastFixInsidePolygon != false {
                    self.stateB.outsideStreakStart = now
                }
                self.stateB.lastFixInsidePolygon = false
            }

            let immediateExit = score.edgeDistance > 15 && accuracy > 0 && accuracy <= 200
            if immediateExit {
                self.emitExit(&self.stateB, venue: held, accuracy: accuracy, now: now)
                return
            }
            if self.bOutsideStreakReady(now: now) {
                self.emitExit(&self.stateB, venue: held, accuracy: accuracy, now: now)
                return
            }
        }

        guard self.stateB.currentVenue == nil, let nearest = scored.first else { return }
        if nearest.inside, accuracy > 0, accuracy <= 20 {
            self.stateB.lastFixInsidePolygon = true
            self.stateB.outsideStreakStart = nil
            self.emitEnter(&self.stateB, venue: nearest.name, accuracy: accuracy, now: now)
        }
    }

    private func evaluateBOutsideStreak(now: Date, accuracy: Double?) {
        guard self.stateB.currentVenue != nil else { return }
        guard self.bOutsideStreakReady(now: now) else { return }
        guard let held = self.stateB.currentVenue else { return }
        self.emitExit(&self.stateB, venue: held, accuracy: accuracy, now: now)
    }

    private func bOutsideStreakReady(now: Date) -> Bool {
        guard self.stateB.currentVenue != nil else { return false }
        guard self.stateB.lastFixInsidePolygon == false else { return false }
        guard let start = self.stateB.outsideStreakStart else { return false }
        return now.timeIntervalSince(start) >= 20
    }

    private func evaluateC(scored: [ScoredVenue], accuracy: Double, now: Date, timeOnly: Bool) {
        let focus: ScoredVenue?
        if let held = self.stateC.currentVenue {
            focus = scored.first(where: { $0.name == held }) ?? scored.first
        } else {
            focus = scored.first
        }
        guard let score = focus else {
            self.evaluateCTimeOnly(now: now, accuracy: accuracy)
            return
        }

        if !timeOnly {
            if score.inside {
                if self.stateC.lastFixInsideForC != true {
                    self.stateC.insideStreakStart = now
                    self.stateC.outsideStreakStart = nil
                }
                self.stateC.lastFixInsideForC = true
            } else {
                if self.stateC.lastFixInsideForC != false {
                    self.stateC.outsideStreakStart = now
                    self.stateC.insideStreakStart = nil
                }
                self.stateC.lastFixInsideForC = false
            }
        }

        if self.stateC.currentVenue == nil {
            if score.inside,
               let start = self.stateC.insideStreakStart,
               now.timeIntervalSince(start) >= 30 {
                self.emitEnter(&self.stateC, venue: score.name, accuracy: accuracy, now: now)
            }
        } else if let held = self.stateC.currentVenue {
            let outside = !(scored.first(where: { $0.name == held })?.inside ?? score.inside)
            if outside,
               let start = self.stateC.outsideStreakStart,
               now.timeIntervalSince(start) >= 60 {
                self.emitExit(&self.stateC, venue: held, accuracy: accuracy, now: now)
            }
        }
    }

    private func evaluateCTimeOnly(now: Date, accuracy: Double?) {
        if self.stateC.currentVenue == nil {
            if self.stateC.lastFixInsideForC == true,
               let start = self.stateC.insideStreakStart,
               now.timeIntervalSince(start) >= 30,
               let venue = self.lastScored.first(where: { $0.inside })?.name
                ?? self.lastScored.first?.name {
                self.emitEnter(&self.stateC, venue: venue, accuracy: accuracy, now: now)
            }
        } else if let held = self.stateC.currentVenue {
            if self.stateC.lastFixInsideForC == false,
               let start = self.stateC.outsideStreakStart,
               now.timeIntervalSince(start) >= 60 {
                self.emitExit(&self.stateC, venue: held, accuracy: accuracy, now: now)
            }
        }
    }

    private func evaluateD(scored: [ScoredVenue], accuracy: Double, now: Date) {
        if let held = self.stateD.currentVenue,
           let score = scored.first(where: { $0.name == held }) {
            if score.centerDistance > 40 {
                self.emitExit(&self.stateD, venue: held, accuracy: accuracy, now: now)
            }
        }
        guard self.stateD.currentVenue == nil, let nearest = scored.first else { return }
        if nearest.centerDistance <= 25 {
            self.emitEnter(&self.stateD, venue: nearest.name, accuracy: accuracy, now: now)
        }
    }

    private func evaluateE(scored: [ScoredVenue], accuracy: Double, now: Date) {
        let acc = max(accuracy, 0)
        let pad = 0.5 * min(acc, 50)

        if let held = self.stateE.currentVenue,
           let score = scored.first(where: { $0.name == held }) {
            let exitThreshold = 15 + pad
            if score.edgeDistance > exitThreshold {
                self.stateE.consecutiveExit += 1
                self.stateE.consecutiveCountInside = 0
                if self.stateE.consecutiveExit >= 2 {
                    self.emitExit(&self.stateE, venue: held, accuracy: accuracy, now: now)
                }
            } else {
                self.stateE.consecutiveExit = 0
            }
            return
        }

        guard let nearest = scored.first else { return }
        let countsInside = nearest.inside || nearest.edgeDistance <= pad
        if countsInside {
            self.stateE.consecutiveCountInside += 1
            self.stateE.consecutiveExit = 0
            if self.stateE.consecutiveCountInside >= 2 {
                self.emitEnter(&self.stateE, venue: nearest.name, accuracy: accuracy, now: now)
                self.stateE.consecutiveCountInside = 0
            }
        } else {
            self.stateE.consecutiveCountInside = 0
        }
    }

    private func evaluateG(scored: [ScoredVenue], accuracy: Double, now: Date) {
        if let held = self.stateG.currentVenue,
           let score = scored.first(where: { $0.name == held }) {
            if score.edgeDistance > 20 {
                self.stateG.consecutiveExit += 1
                self.stateG.consecutiveCountInside = 0
                if self.stateG.consecutiveExit >= 2 {
                    self.emitExit(&self.stateG, venue: held, accuracy: accuracy, now: now)
                }
            } else {
                self.stateG.consecutiveExit = 0
            }
            return
        }

        guard let nearest = scored.first else { return }
        let countsInside = nearest.inside || nearest.edgeDistance <= 8
        if countsInside {
            self.stateG.consecutiveCountInside += 1
            self.stateG.consecutiveExit = 0
            if self.stateG.consecutiveCountInside >= 2 {
                self.emitEnter(&self.stateG, venue: nearest.name, accuracy: accuracy, now: now)
                self.stateG.consecutiveCountInside = 0
            }
        } else {
            self.stateG.consecutiveCountInside = 0
        }
    }

    // MARK: - Emit / log

    private func eventKey(detector: String, venue: String) -> String {
        "\(detector)|\(venue)"
    }

    private func recordIOSOnQueue(kind: String, event: String, venue: String?) {
        let upper = event.uppercased()
        let tag = kind == "visit" ? "F ios-visit" : "F ios-region"
        guard let venue else {
            if kind == "visit" {
                self.log("[\(tag)] \(upper) (no venue)")
            }
            return
        }
        if upper == "ENTER" {
            self.fInsideVenue = venue
        } else if upper == "EXIT" {
            if self.fInsideVenue == venue {
                self.fInsideVenue = nil
            }
        }
        self.logDecision(
            detector: "F ios",
            displayTag: tag,
            event: upper,
            venue: venue,
            accuracy: nil,
            now: Date()
        )
    }

    private func emitEnter(
        _ state: inout DetectorState,
        venue: String,
        accuracy: Double?,
        now: Date
    ) {
        state.currentVenue = venue
        state.consecutiveExit = 0
        self.logDecision(
            detector: state.id,
            displayTag: state.id,
            event: "ENTER",
            venue: venue,
            accuracy: accuracy,
            now: now
        )
    }

    private func emitExit(
        _ state: inout DetectorState,
        venue: String,
        accuracy: Double?,
        now: Date
    ) {
        state.currentVenue = nil
        state.consecutiveCountInside = 0
        state.consecutiveExit = 0
        state.outsideStreakStart = nil
        state.lastFixInsidePolygon = nil
        if state.id == "C time" {
            state.insideStreakStart = nil
        }
        self.logDecision(
            detector: state.id,
            displayTag: state.id,
            event: "EXIT",
            venue: venue,
            accuracy: accuracy,
            now: now
        )
    }

    private func logDecision(
        detector: String,
        displayTag: String,
        event: String,
        venue: String,
        accuracy: Double?,
        now: Date
    ) {
        let key = self.eventKey(detector: detector, venue: venue)
        if event == "ENTER" {
            self.lastEnterAt[key] = now
            self.lastEnterWasFalse[key] = false
            self.bumpMetric(detector, enters: 1)
        } else if event == "EXIT" {
            self.lastExitAt[key] = now
            self.bumpMetric(detector, exits: 1)
        }

        var parts: [String] = ["[\(displayTag)] \(event) \(venue)"]
        if let accuracy, accuracy >= 0 {
            parts.append("±\(Int(accuracy))m")
        }

        let wanted: TruthKind = event == "ENTER" ? .inside : .left
        if let marker = self.effectiveTruth(venue: venue, at: now), marker.kind == wanted {
            let delta = now.timeIntervalSince(marker.at)
            let deltaInt = Int(delta)
            let sign = deltaInt >= 0 ? "+" : ""
            parts.append("(\(sign)\(deltaInt)s vs truth \(wanted.rawValue))")
            if event == "ENTER" {
                self.bumpMetric(detector, enterDelay: delta)
            } else {
                self.bumpMetric(detector, exitDelay: delta)
            }
        }

        var message = parts.joined(separator: " ")
        if event == "ENTER" {
            if let effective = self.effectiveTruth(venue: venue, at: now),
               effective.kind == .outsideNearby || effective.kind == .left {
                message += " FALSE ENTER"
                self.lastEnterWasFalse[key] = true
                self.bumpMetric(detector, falseEnter: 1)
            }
        }
        self.log(message)
        self.publishSummary()
    }

    private func effectiveTruth(venue: String, at: Date) -> TruthMarker? {
        let windowStart = at.addingTimeInterval(-self.truthWindow)
        let recent = self.truthMarkers.filter {
            $0.venue == venue && $0.at >= windowStart && $0.at <= at
        }
        for marker in recent.reversed() {
            if marker.source == "prompt-yes" {
                let buttonBefore = recent.contains {
                    $0.source == "button"
                        && $0.at < marker.at
                        && marker.at.timeIntervalSince($0.at) <= self.truthWindow
                }
                if buttonBefore { continue }
            }
            return marker
        }
        return nil
    }

    private func mostRecentTruth(kinds: [TruthKind], venue: String, before: Date) -> TruthMarker? {
        self.truthMarkers.last {
            $0.venue == venue && kinds.contains($0.kind) && $0.at < before
        }
    }

    private func logTruthSnapshot(marker: TruthMarker) {
        let venue = marker.venue
        let at = marker.at
        let recordDelays = !self.shouldSkipSnapshotMetricBump(marker: marker)
        let parts: [String] = self.detectorIds.map { detector in
            self.snapshotLabel(
                detector: detector,
                marker: marker,
                venue: venue,
                at: at,
                recordDelays: recordDelays
            )
        }
        let kindWord: String
        switch marker.kind {
        case .inside: kindWord = "inside"
        case .left: kindWord = "left"
        case .outsideNearby: kindWord = "outside nearby"
        }
        self.log("SNAPSHOT \(kindWord) @ \(venue) — \(parts.joined(separator: " · "))")
        self.publishSummary()
    }

    /// Same button-wins rule as effectiveTruth: prompt-yes after a button marker is ignored for metrics.
    private func shouldSkipSnapshotMetricBump(marker: TruthMarker) -> Bool {
        guard marker.source == "prompt-yes" else { return false }
        let windowStart = marker.at.addingTimeInterval(-self.truthWindow)
        return self.truthMarkers.contains {
            $0.venue == marker.venue
                && $0.source == "button"
                && $0.at >= windowStart
                && $0.at < marker.at
        }
    }

    private func snapshotLabel(
        detector: String,
        marker: TruthMarker,
        venue: String,
        at: Date,
        recordDelays: Bool
    ) -> String {
        let currentlyInside = self.detectorCurrentlyInside(detector, venue: venue)
        let label: String
        switch marker.kind {
        case .inside:
            let enterKey = self.eventKey(detector: detector, venue: venue)
            if let enter = self.lastEnterAt[enterKey],
               at.timeIntervalSince(enter) <= self.truthWindow,
               enter <= at {
                let delay = enter.timeIntervalSince(at) // negative when detector was earlier
                let delta = Int(delay)
                if self.lastEnterWasFalse[enterKey] == true {
                    label = "not yet (false enter \(delta)s)"
                } else {
                    let afterBoundary: Bool = {
                        if let boundary = self.mostRecentTruth(
                            kinds: [.outsideNearby, .left],
                            venue: venue,
                            before: at
                        ) {
                            return enter > boundary.at
                        }
                        return true
                    }()
                    if afterBoundary, currentlyInside {
                        if recordDelays {
                            self.bumpMetric(detector, enterDelay: delay)
                        }
                        label = "entered \(delta)s"
                    } else if !currentlyInside {
                        label = "not yet (false enter \(delta)s)"
                    } else {
                        label = "not yet"
                    }
                }
            } else {
                label = "not yet"
            }
        case .left:
            if let exit = self.lastExitAt[self.eventKey(detector: detector, venue: venue)],
               at.timeIntervalSince(exit) <= self.truthWindow,
               exit <= at {
                let afterInside: Bool = {
                    if let inside = self.mostRecentTruth(kinds: [.inside], venue: venue, before: at) {
                        return exit > inside.at
                    }
                    return true
                }()
                if afterInside, !currentlyInside {
                    let delay = exit.timeIntervalSince(at)
                    let delta = Int(delay)
                    if recordDelays {
                        self.bumpMetric(detector, exitDelay: delay)
                    }
                    label = "exited \(delta)s"
                } else {
                    label = "not yet"
                }
            } else {
                label = "not yet"
            }
        case .outsideNearby:
            label = currentlyInside ? "inside (FALSE)" : "outside"
        }
        return "\(detector): \(label)"
    }

    private func detectorCurrentlyInside(_ detectorId: String, venue: String) -> Bool {
        switch detectorId {
        case "A live": return self.liveInsideVenue == venue
        case "B fast": return self.stateB.currentVenue == venue
        case "C time": return self.stateC.currentVenue == venue
        case "D circle": return self.stateD.currentVenue == venue
        case "E accuracy-aware": return self.stateE.currentVenue == venue
        case "F ios": return self.fInsideVenue == venue
        case "G padded outline": return self.stateG.currentVenue == venue
        default: return false
        }
    }

    private func checkMissed(now: Date) {
        var latestInsideByVenue: [String: TruthMarker] = [:]
        for marker in self.truthMarkers where marker.kind == .inside {
            if let existing = latestInsideByVenue[marker.venue] {
                if marker.at >= existing.at {
                    latestInsideByVenue[marker.venue] = marker
                }
            } else {
                latestInsideByVenue[marker.venue] = marker
            }
        }

        let detectors: [(String, String?)] = [
            ("A live", self.liveInsideVenue),
            ("B fast", self.stateB.currentVenue),
            ("C time", self.stateC.currentVenue),
            ("D circle", self.stateD.currentVenue),
            ("E accuracy-aware", self.stateE.currentVenue),
            ("F ios", self.fInsideVenue),
            ("G padded outline", self.stateG.currentVenue),
        ]

        var didMiss = false
        for (venue, marker) in latestInsideByVenue {
            let hasLaterExitTruth = self.truthMarkers.contains {
                $0.venue == venue
                    && $0.at > marker.at
                    && ($0.kind == .left || $0.kind == .outsideNearby)
            }
            guard !hasLaterExitTruth else { continue }

            let age = now.timeIntervalSince(marker.at)
            guard age >= 180 else { continue }

            for (detectorId, current) in detectors {
                if current == venue { continue }
                let key = "\(detectorId)|\(marker.id.uuidString)"
                guard !self.missedLogged.contains(key) else { continue }
                self.missedLogged.insert(key)
                self.bumpMetric(detectorId, miss: 1)
                didMiss = true
                let minutes = Int(age / 60)
                self.log("[\(detectorId)] MISSED so far — \(minutes)m since truth inside")
            }
        }
        if didMiss {
            self.publishSummary()
        }
    }

    private func maybeLogRaw(location: CLLocation, scored: [ScoredVenue]) {
        guard let nearest = scored.first, nearest.centerDistance <= 400 else { return }
        let now = Date()
        let venue = nearest.name
        let stateChanged =
            self.lastRawVenue != venue || self.lastRawInsideByVenue[venue] != nearest.inside
        if !stateChanged, let last = self.lastRawLogAtByVenue[venue],
           now.timeIntervalSince(last) < 60 {
            return
        }
        self.lastRawVenue = venue
        self.lastRawInsideByVenue[venue] = nearest.inside
        self.lastRawLogAtByVenue[venue] = now
        let acc = location.horizontalAccuracy
        let accText = acc >= 0 ? "±\(Int(acc))m" : "±?"
        self.log(
            "raw \(accText) nearest=\(nearest.name) edge=\(Int(nearest.edgeDistance))m inside=\(nearest.inside ? "yes" : "no") center=\(Int(nearest.centerDistance))m"
        )
    }

    // MARK: - Metrics

    private func resetMetricsLocked() {
        var map: [String: DetectorSummaryRow] = [:]
        for id in self.detectorIds {
            map[id] = DetectorSummaryRow(name: id)
        }
        self.metrics = map
    }

    private func bumpMetric(
        _ detector: String,
        enters: Int = 0,
        exits: Int = 0,
        enterDelay: Double? = nil,
        exitDelay: Double? = nil,
        falseEnter: Int = 0,
        miss: Int = 0
    ) {
        var row = self.metrics[detector] ?? DetectorSummaryRow(name: detector)
        row.enters += enters
        row.exits += exits
        row.falseEnters += falseEnter
        row.misses += miss
        if let enterDelay {
            row.enterDelaySum += enterDelay
            row.enterDelayCount += 1
        }
        if let exitDelay {
            row.exitDelaySum += exitDelay
            row.exitDelayCount += 1
        }
        self.metrics[detector] = row
    }

    private func publishSummary() {
        let ordered = self.detectorIds.map { self.metrics[$0] ?? DetectorSummaryRow(name: $0) }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.summaryRows = ordered
        }
    }

    private func log(_ message: String) {
        DiagnosticLog.log(category: "shadow", message: message)
    }
}
