import CoreLocation
import Foundation

/// Presence engine: dual-radius geofences, dwell + exit hysteresis, sticky indoor
/// heartbeats, adaptive accuracy, offline write queue, significant-change / visit wakes.
///
/// Supabase is only written when the user is confirmed inside a bar (or sticky there).
final class VenueLiveLocationEngine: NSObject, CLLocationManagerDelegate {
    static let shared = VenueLiveLocationEngine()

    /// iOS allows ~20 monitored regions; leave one slot for the stationary circle.
    static let maxMonitoredRegions = 19
    private static let regionIdPrefix = "bf:"
    private static let stationaryRegionId = "bf-stationary"

    private enum ContinuousPauseReason {
        case far
        case stationary
    }

    enum Keys {
        static let supabaseUrl = "barfest_native_supabaseUrl"
        static let supabaseAnonKey = "barfest_native_supabaseAnonKey"
        static let userId = "barfest_native_userId"
        static let venuesJson = "barfest_native_venuesJson"
        static let heartbeatMs = "barfest_native_heartbeatMs"
        static let pollIntervalMs = "barfest_native_pollIntervalMs"
        static let venueRadiusM = "barfest_native_venueRadiusM"
        static let skipSupabase = "barfest_native_skipSupabase"
        static let trackingEnabled = "barfest_native_trackingEnabled"
        static let stickyVenue = "barfest_native_stickyVenue"
        static let stickySinceAt = "barfest_native_stickySinceAt"
        static let pendingWrites = "barfest_native_pendingWrites"
        /// [venue: suppressedAt] for visit "No" — device only.
        static let suppressedVenues = "barfest_native_suppressedVenues"
        /// Permanent don't-count list — device only.
        static let neverCountVenues = "barfest_native_neverCountVenues"
        static let askedStopCountingVenues = "barfest_native_askedStopCountingVenues"
        static let lastStopCountingAskAt = "barfest_native_lastStopCountingAskAt"
        static let pendingStopCountingVenue = "barfest_native_pendingStopCountingVenue"
        static let overnightAutoRemoveDay = "barfest_native_overnightAutoRemoveDay"
        static let insideVenueName = "barfest_native_insideVenueName"
        static let insideVenueSinceAt = "barfest_native_insideVenueSinceAt"
    }

    weak var eventDelegate: VenueLiveLocationEngineDelegate? {
        didSet {
            DispatchQueue.main.async { [weak self] in
                self?.flushPendingDelegateEvents()
            }
        }
    }

    private let manager = CLLocationManager()
    private let queue = DispatchQueue(label: "com.barfest.native-live-location", qos: .userInitiated)
    /// Marks `queue` so nested calls can avoid `queue.sync` deadlocks (timers run on this queue).
    private static let engineQueueKey = DispatchSpecificKey<UInt8>()
    private static let engineQueueToken: UInt8 = 1

    private var venues: [VenueRecord] = []
    private var supabase: SupabaseLiveLocationAPI?
    private var userId: String = ""
    private var heartbeatMs: Int = AppConfig.liveLocationHeartbeatMs
    private var pollIntervalMs: Int = 10_000
    private var venueRadiusM: Double = AppConfig.venueRadiusMeters
    private var approachRadiusM: Double = AppConfig.venueApproachRadiusMeters
    private var exitRadiusM: Double = AppConfig.venueExitRadiusMeters
    private var hardClearRadiusM: Double = AppConfig.venueHardClearRadiusMeters
    private var skipSupabase = false

    private var isRunning = false
    private var lastProcessTime: TimeInterval = 0
    private var lastWrittenVenue: String?
    private var lastWriteAtMs: TimeInterval = 0
    private var stickyVenue: String?
    private var dwellVenue: String?
    private var dwellFixCount = 0
    /// Timestamp of the fix that opened the current dwell window (for watchdog reprocess).
    private var dwellAnchorLocationTimestamp: Date?
    /// True after distanceFilter was opened for the current dwell; used to log once.
    private var dwellFastFollowEnabled = false
    private var exitCandidateVenue: String?
    private var exitCandidateSinceMs: TimeInterval = 0
    private var lastKnownLocation: CLLocation?
    private var lastGpsCallbackAtMs: TimeInterval = 0
    private var gpsCallbackCount = 0
    private var highAccuracyMode = false
    /// Always + background: continuous GPS off; significant/region/visits stay on.
    private var continuousUpdatesPaused = false
    private var continuousPauseReason: ContinuousPauseReason?
    /// Movement anchor for stationary pause (reset when the user moves > 30 m).
    private var movementAnchor: CLLocation?
    private var movementAnchorAt: Date?
    /// After resume, far-pause only from fixes newer than this (blocks stale reprocess).
    private var continuousResumedAt: Date?
    /// Near a venue edge without sticky: tighter 3 m filter for doorstep dwell.
    private var doorstepModeOn = false
    private var doorstepVenue: String?
    /// When the current doorstep approach started for a venue (reset when edge > 40 m).
    private var doorstepApproachStartedAt: [String: Date] = [:]
    private var lastStaleFixLogAt: Date = .distantPast
    /// Last successful live-location upsert time per venue (heartbeat dedupe).
    private var lastSuccessfulUpsertAtByVenue: [String: Date] = [:]
    /// Last heartbeat attempt time per venue (catches in-flight duplicate starts).
    private var lastHeartbeatAttemptAtByVenue: [String: Date] = [:]
    private var watchdogTimer: DispatchSourceTimer?
    private var stickyHeartbeatTimer: DispatchSourceTimer?
    private var monitoredVenueNames: Set<String> = []
    private var isFlushingQueue = false

    /// Venues whose footprint ∪ 15 m buffer currently contains the user (center-distance sorted).
    private var proximityCandidates: [String] = []
    private var proximityPrimary: String?
    private var proximityZoneEnteredAtMs: Double = 0
    /// First dwell-confirmed inside fix per venue, used for detect-to-write timing.
    private var detectInsideAtMsByVenue: [String: Double] = [:]
    private var confirmedInsideNames: [String] = []
    private var pendingDidWrite: (action: String, venue: String?)?
    private var pendingInsideNames: [String]?
    /// Foreground: hold the dwell write until the user answers or leaves the app.
    private var appIsActive = false
    private var presencePromptsEnabled = true
    /// No for this visit. Blocks live and recent writes until exit. [venue: suppressedAt]
    private var suppressedVenues: [String: Date] = [:]
    /// Permanent device-only don't-count list.
    private var neverCountVenues: Set<String> = []
    /// Yes for this visit.
    private var acceptedVenues: Set<String> = []
    /// Question dismissed; dwell write is allowed and the question stays down.
    private var dismissedVenues: Set<String> = []
    private var waitPromptEligible = false
    /// True after we have deactivated because the user left the polygon but is still in the buffer.
    private var leftPolygonPendingExit = false
    /// When the current sticky venue was first set (overnight check).
    private var stickySinceAt: Date?
    /// Physical inside footprint (even if not counted) for overnight check.
    private var insideVenueName: String?
    private var insideVenueSinceAt: Date?
    /// Venues already shown the overnight stop-counting question.
    private var askedStopCountingVenues: Set<String> = []
    private var lastStopCountingAskAt: Date?
    private var pendingStopCountingVenue: String?
    /// venue → yyyy-MM-dd (America/New_York) of last overnight auto-remove.
    private var overnightAutoRemoveDayByVenue: [String: String] = [:]
    private var lastOvernightCheckLogKey: String?
    private var lastOvernightCheckLogAt: Date?
    /// Last notified saved-No set, so the card is updated only when it changes.
    private var lastNotifiedNoVenues: Set<String>?
    /// Logged "counted without asking" once per venue per visit.
    private var singleCandidateCountedLogged: Set<String> = []
    /// Throttles for 1 Hz GPS: coordinate publish (10 s) and geofence refresh (60 s).
    private var lastCoordinatePublishAtMs: TimeInterval = 0
    private var lastGeofenceRefreshAtMs: TimeInterval = 0
    /// Set when continuous GPS pauses or tracking stops; a callback gap only counts if this stayed false.
    private var pausedSinceLastGpsCallback = false
    private var continuousPausedAt: Date?
    /// Previous fresh raw fix, for the two-consecutive-fixes driving check.
    private var lastFreshFix: CLLocation?
    /// Timestamp of the newer fix in the last driving pair. New check-ins wait 90 s after it.
    private var lastDrivingAt: Date?
    /// Dwell venue whose confirm is waiting on recent driving.
    private var drivingHoldVenue: String?
    private static let drivingSpeedMps: CLLocationSpeed = 7
    private static let drivingPairMaxSeconds: TimeInterval = 15
    private static let drivingMaxAccuracyMeters: CLLocationAccuracy = 50
    private static let drivingCheckInHoldSeconds: TimeInterval = 90
    /// A new "driving detected" line only after this long without a driving pair.
    private static let drivingNewDriveSeconds: TimeInterval = 300


    private override init() {
        super.init()
        queue.setSpecific(key: Self.engineQueueKey, value: Self.engineQueueToken)
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .other
        if #available(iOS 11.0, *) {
            manager.showsBackgroundLocationIndicator = false
        }
        stickyVenue = UserDefaults.standard.string(forKey: Keys.stickyVenue)
        if let stickyVenue {
            lastWrittenVenue = stickyVenue
        }
        if let since = UserDefaults.standard.object(forKey: Keys.stickySinceAt) as? Date {
            stickySinceAt = since
        } else if stickyVenue != nil {
            stickySinceAt = Date()
        }
        loadDeviceOnlyPresencePrefs()
        PresenceEnvironmentMonitor.shared.start()
    }

    /// Runs `work` on the engine queue without deadlocking when already on that queue.
    private func onEngineQueue<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Self.engineQueueKey) != nil {
            return try work()
        }
        return try queue.sync(execute: work)
    }

    func applyConfiguration(
        supabaseUrl: String,
        supabaseAnonKey: String,
        userId: String,
        venues: [VenueRecord],
        heartbeatMs: Int,
        pollIntervalMs: Int,
        venueRadiusM: Double,
        skipSupabase: Bool
    ) throws {
        let defaults = UserDefaults.standard
        defaults.set(supabaseUrl, forKey: Keys.supabaseUrl)
        defaults.set(supabaseAnonKey, forKey: Keys.supabaseAnonKey)
        defaults.set(userId, forKey: Keys.userId)
        defaults.set(heartbeatMs, forKey: Keys.heartbeatMs)
        defaults.set(pollIntervalMs, forKey: Keys.pollIntervalMs)
        defaults.set(venueRadiusM, forKey: Keys.venueRadiusM)
        defaults.set(skipSupabase, forKey: Keys.skipSupabase)

        let venuesData = try JSONEncoder().encode(venues)
        defaults.set(String(data: venuesData, encoding: .utf8), forKey: Keys.venuesJson)

        try onEngineQueue {
            self.userId = userId
            self.venues = venues
            self.heartbeatMs = heartbeatMs
            self.pollIntervalMs = pollIntervalMs
            self.venueRadiusM = venueRadiusM
            self.approachRadiusM = AppConfig.venueApproachRadiusMeters
            self.exitRadiusM = AppConfig.venueExitRadiusMeters
            self.hardClearRadiusM = AppConfig.venueHardClearRadiusMeters
            self.skipSupabase = skipSupabase
            // Keep the API for Always live_locations and While Using presence_visits.
            self.supabase = try SupabaseLiveLocationAPI(
                supabaseUrl: supabaseUrl,
                anonKey: supabaseAnonKey
            )
        }
        ShadowPresenceLab.shared.updateVenues(venues)

        logPresence(
            "config venues=\(venues.count) footprintHalf=\(Int(AppConfig.venueFootprintDefaultHalfMeters))m buffer=\(Int(exitRadiusM))m exitWait=\(Int(AppConfig.presenceExitConfirmSeconds))s approach=\(Int(approachRadiusM))m dwell=\(AppConfig.presenceDwellFixCount) sticky=\(stickyVenue ?? "nil")"
        )

        refreshMonitoredRegions(reason: "config")

        if isRunning, !venues.isEmpty {
            if let last = onEngineQueue({ lastKnownLocation }) {
                onEngineQueue { lastProcessTime = 0 }
                processLocation(last, force: true, source: "config-rescan")
            } else {
                manager.requestLocation()
            }
        }

        flushPendingWrites(reason: "config")
    }

    func loadConfigurationFromDefaults() -> Bool {
        let defaults = UserDefaults.standard
        guard
            let supabaseUrl = defaults.string(forKey: Keys.supabaseUrl),
            let anonKey = defaults.string(forKey: Keys.supabaseAnonKey),
            let userId = defaults.string(forKey: Keys.userId),
            let venuesJson = defaults.string(forKey: Keys.venuesJson),
            let venuesData = venuesJson.data(using: .utf8)
        else {
            return false
        }

        let venues = (try? JSONDecoder().decode([VenueRecord].self, from: venuesData)) ?? []
        let heartbeatMs = defaults.integer(forKey: Keys.heartbeatMs)
        let pollIntervalMs = defaults.integer(forKey: Keys.pollIntervalMs)
        let venueRadiusM = defaults.double(forKey: Keys.venueRadiusM)
        let skipSupabase = defaults.bool(forKey: Keys.skipSupabase)

        do {
            try applyConfiguration(
                supabaseUrl: supabaseUrl,
                supabaseAnonKey: anonKey,
                userId: userId,
                venues: venues,
                heartbeatMs: heartbeatMs > 0 ? heartbeatMs : AppConfig.liveLocationHeartbeatMs,
                pollIntervalMs: pollIntervalMs > 0 ? pollIntervalMs : 10_000,
                venueRadiusM: venueRadiusM > 0 ? venueRadiusM : AppConfig.venueRadiusMeters,
                skipSupabase: skipSupabase
            )
            return true
        } catch {
            return false
        }
    }

    /// Matches GPS mode to the current permission. While Using detects the bar on screen and does not write attendance. Always also writes attendance and keeps updating after the app closes.
    func adoptAuthorization(_ status: CLAuthorizationStatus) {
        switch status {
        case .authorizedAlways:
            setCountsInAttendance(true)
            try? startTracking()
        case .authorizedWhenInUse:
            setCountsInAttendance(false)
            try? startTracking()
        default:
            guard isRunning else { return }
            stopTracking(deactivate: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.eventDelegate?.engineDidLoseAuthorization(self)
            }
        }
    }

    func startTracking() throws {
        let status = manager.authorizationStatus
        let always = status == .authorizedAlways
        let whileUsing = status == .authorizedWhenInUse
        guard always || whileUsing else {
            let message =
                "Location permission is required for presence (status=\(status.rawValue))."
            logPresence(message, level: "warn")
            throw NSError(
                domain: "BarFestNativeLiveLocation",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }

        var accuracyNote = "full"
        if #available(iOS 14.0, *) {
            switch manager.accuracyAuthorization {
            case .fullAccuracy: accuracyNote = "precise"
            case .reducedAccuracy: accuracyNote = "reduced"
            @unknown default: accuracyNote = "unknown"
            }
        }

        UserDefaults.standard.set(true, forKey: Keys.trackingEnabled)
        if always {
            manager.allowsBackgroundLocationUpdates = true
            startSignificantLocationChangesIfPossible()
            manager.startMonitoringVisits()
            refreshMonitoredRegions(reason: "startTracking")
        } else {
            if manager.allowsBackgroundLocationUpdates {
                manager.allowsBackgroundLocationUpdates = false
            }
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            clearMonitoredRegions(reason: "while-using")
            ShadowPresenceLab.shared.noteNoRegionsWhenInUse()
        }
        applyAccuracyMode(high: stickyVenue != nil)
        if !isRunning {
            continuousUpdatesPaused = false
            continuousPauseReason = nil
            continuousPausedAt = nil
            stopStationaryRegionMonitoring()
            manager.startUpdatingLocation()
            startWatchdog()
            startStickyHeartbeatTimer()
        }
        manager.requestLocation()
        isRunning = true

        let venueCount = onEngineQueue { venues.count }
        logPresence(
            "tracking ON mode=\(always ? "always" : "while-using") counted=\(always) accuracyAuth=\(accuracyNote) venues=\(venueCount) regions=\(manager.monitoredRegions.count) sticky=\(stickyVenue ?? "nil") pending=\(pendingWriteCount())"
        )
        PresenceEnvironmentMonitor.shared.logSessionStart(manager: manager)
        flushPendingWrites(reason: "start")
    }

    /// While Using: local bar detection + recent visits. Always: live attendance writes.
    private func setCountsInAttendance(_ counts: Bool) {
        if !counts {
            if !skipSupabase, lastWrittenVenue != nil || stickyVenue != nil {
                enqueueOrSendDeactivate(source: "while-using")
            }
            skipSupabase = true
            UserDefaults.standard.set(true, forKey: Keys.skipSupabase)
            ensureSupabaseAPI()
            return
        }

        skipSupabase = false
        UserDefaults.standard.set(false, forKey: Keys.skipSupabase)
        ensureSupabaseAPI()
    }

    private func ensureSupabaseAPI() {
        if supabase != nil { return }
        let defaults = UserDefaults.standard
        guard
            let supabaseUrl = defaults.string(forKey: Keys.supabaseUrl),
            let anonKey = defaults.string(forKey: Keys.supabaseAnonKey),
            let api = try? SupabaseLiveLocationAPI(supabaseUrl: supabaseUrl, anonKey: anonKey)
        else { return }
        onEngineQueue { self.supabase = api }
    }

    func stopTracking(deactivate: Bool = true) {
        stopWatchdog()
        stopStickyHeartbeatTimer()
        UserDefaults.standard.set(false, forKey: Keys.trackingEnabled)
        continuousUpdatesPaused = false
        continuousPauseReason = nil
        continuousPausedAt = nil
        onEngineQueue { self.pausedSinceLastGpsCallback = true }
        movementAnchor = nil
        movementAnchorAt = nil
        setDoorstepMode(on: false, venue: nil, reason: "stopTracking", edgeMeters: nil)
        stopStationaryRegionMonitoring()
        manager.stopUpdatingLocation()
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
        clearMonitoredRegions(reason: "stopTracking")
        isRunning = false
        onEngineQueue {
            detectInsideAtMsByVenue.removeAll()
            suppressedVenues.removeAll()
            acceptedVenues.removeAll()
            dismissedVenues.removeAll()
            doorstepApproachStartedAt.removeAll()
            singleCandidateCountedLogged.removeAll()
        }
        persistSuppressedVenues()
        notifyActiveNoChanged()
        publishConfirmedInside([])

        if deactivate, stickyVenue != nil || lastWrittenVenue != nil {
            clearSticky(reason: "stopTracking")
            enqueueOrSendDeactivate(source: "stopTracking")
        }

        onEngineQueue {
            lastWrittenVenue = nil
            lastWriteAtMs = 0
            dwellVenue = nil
            dwellFixCount = 0
            exitCandidateVenue = nil
            exitCandidateSinceMs = 0
        }
    }

    func restoreIfNeeded() {
        guard UserDefaults.standard.bool(forKey: Keys.trackingEnabled) else { return }
        guard loadConfigurationFromDefaults() else { return }
        guard manager.authorizationStatus == .authorizedAlways else { return }
        try? startTracking()
        logPresence("restored tracking sticky=\(stickyVenue ?? "nil")")
    }

    func currentState() -> (isRunning: Bool, lastVenue: String?, lastWriteAtMs: Int64) {
        onEngineQueue {
            (
                isRunning,
                stickyVenue ?? lastWrittenVenue,
                Int64(lastWriteAtMs)
            )
        }
    }

    /// Read-only last fix for Activity distances. Nil if missing, stale, or coarse.
    func lastDisplayLocation(maxAge: TimeInterval = 600) -> CLLocation? {
        onEngineQueue {
            guard let loc = self.lastKnownLocation else { return nil }
            guard Date().timeIntervalSince(loc.timestamp) <= maxAge else { return nil }
            guard loc.horizontalAccuracy > 0, loc.horizontalAccuracy <= 100 else { return nil }
            return loc
        }
    }

    // MARK: - Geofences / significant / visits

    private func startSignificantLocationChangesIfPossible() {
        guard CLLocationManager.significantLocationChangeMonitoringAvailable() else { return }
        manager.startMonitoringSignificantLocationChanges()
    }

    private func refreshMonitoredRegions(reason: String) {
        guard manager.authorizationStatus == .authorizedAlways else { return }
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else {
            logPresence("geofence unavailable (\(reason))", level: "warn")
            return
        }
        guard manager.authorizationStatus == .authorizedAlways else { return }

        let venuesSnapshot = onEngineQueue { venues }
        let wakeRadius = onEngineQueue { approachRadiusM }
        let origin = onEngineQueue { lastKnownLocation }

        guard !venuesSnapshot.isEmpty else {
            clearMonitoredRegions(reason: "\(reason)-empty")
            return
        }

        let ranked: [VenueRecord]
        if let origin {
            ranked = venuesSnapshot
                .compactMap { v -> (VenueRecord, Double)? in
                    guard v.coordinates.count >= 2 else { return nil }
                    let d = Self.haversineMeters(
                        lat1: origin.coordinate.latitude,
                        lon1: origin.coordinate.longitude,
                        lat2: v.coordinates[0],
                        lon2: v.coordinates[1]
                    )
                    return (v, d)
                }
                .sorted { $0.1 < $1.1 }
                .prefix(Self.maxMonitoredRegions)
                .map(\.0)
        } else {
            var pick: [VenueRecord] = venuesSnapshot.filter {
                $0.name.localizedCaseInsensitiveContains("Test Location")
            }
            for v in venuesSnapshot where pick.count < Self.maxMonitoredRegions {
                if !pick.contains(where: { $0.name == v.name }) {
                    pick.append(v)
                }
            }
            ranked = Array(pick.prefix(Self.maxMonitoredRegions))
        }

        let desiredNames = Set(ranked.map(\.name))
        let existing = manager.monitoredRegions.compactMap { region -> (String, CLRegion)? in
            guard let name = venueName(fromRegionId: region.identifier) else { return nil }
            return (name, region)
        }

        for (name, region) in existing where !desiredNames.contains(name) {
            manager.stopMonitoring(for: region)
        }

        var started = 0
        let cappedRadius = min(wakeRadius, manager.maximumRegionMonitoringDistance)
        for venue in ranked {
            guard venue.coordinates.count >= 2 else { continue }
            let id = regionId(for: venue.name)
            let center = CLLocationCoordinate2D(
                latitude: venue.coordinates[0],
                longitude: venue.coordinates[1]
            )
            let region = CLCircularRegion(center: center, radius: cappedRadius, identifier: id)
            region.notifyOnEntry = true
            region.notifyOnExit = true
            manager.startMonitoring(for: region)
            started += 1
        }

        onEngineQueue { monitoredVenueNames = desiredNames }
        // Log only when the set changes meaningfully or on start/config.
        if reason == "config" || reason == "startTracking" || reason.hasPrefix("auth") {
            let sample = ranked.prefix(4).map(\.name).joined(separator: ", ")
            logPresence(
                "geofence refresh[\(reason)] n=\(started) wake=\(Int(cappedRadius))m sample=[\(sample)]"
            )
        }
    }

    private func clearMonitoredRegions(reason: String) {
        let count = manager.monitoredRegions.count
        for region in manager.monitoredRegions {
            manager.stopMonitoring(for: region)
        }
        onEngineQueue { monitoredVenueNames = [] }
        if count > 0 {
            logPresence("geofence cleared[\(reason)] n=\(count)")
        }
    }

    private func regionId(for venueName: String) -> String {
        let safe = venueName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return String((Self.regionIdPrefix + safe).prefix(200))
    }

    private func venueName(fromRegionId id: String) -> String? {
        guard id.hasPrefix(Self.regionIdPrefix) else { return nil }
        let venuesSnapshot = onEngineQueue { venues }
        return venuesSnapshot.first(where: { regionId(for: $0.name) == id })?.name
    }

    // MARK: - Adaptive accuracy / distance filter

    /// Single source of truth for `manager.distanceFilter`. Always none while continuous GPS
    /// runs, so iOS keeps delivering fixes in the background even when the user stands still.
    private func desiredDistanceFilter() -> CLLocationDistance {
        kCLDistanceFilterNone
    }

    private func applyDesiredDistanceFilter() {
        let filter = desiredDistanceFilter()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.manager.distanceFilter = filter
        }
    }

    private func applyAccuracyMode(high: Bool) {
        if high != highAccuracyMode {
            highAccuracyMode = high
            if high {
                manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            } else {
                manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            }
            logPresence("accuracy mode=\(high ? "near/high" : "far/coarse")")
        }
        applyDesiredDistanceFilter()
    }

    /// Restores the distance filter via `desiredDistanceFilter()`.
    private func restoreDistanceFilterForAccuracyMode() {
        applyDesiredDistanceFilter()
    }

    /// Open the distance filter so dwell can finish without the user moving.
    private func enableDwellFastFollow(venue: String) {
        let shouldLog: Bool = onEngineQueue {
            if dwellFastFollowEnabled { return false }
            dwellFastFollowEnabled = true
            return true
        }
        applyDesiredDistanceFilter()
        if shouldLog {
            logPresence("dwell fast-follow on \(venue)")
        }
    }

    // MARK: - Doorstep mode

    private func evaluateDoorstepMode(scored: [VenueScore]) {
        // Reset 3-minute allowance once a venue's edge goes beyond 40 m.
        for score in scored where score.edgeDistance > 40 {
            onEngineQueue { doorstepApproachStartedAt.removeValue(forKey: score.name) }
        }

        if stickyVenue != nil {
            setDoorstepMode(on: false, venue: nil, reason: "sticky", edgeMeters: nil)
            return
        }
        if continuousUpdatesPaused {
            setDoorstepMode(on: false, venue: nil, reason: "gps-paused", edgeMeters: nil)
            return
        }
        guard let nearest = scored.first else {
            setDoorstepMode(on: false, venue: nil, reason: "no-venue", edgeMeters: nil)
            return
        }
        if nearest.edgeDistance > 40 {
            setDoorstepMode(
                on: false,
                venue: nearest.name,
                reason: "edge>\(Int(nearest.edgeDistance))m",
                edgeMeters: nearest.edgeDistance
            )
            return
        }
        if nearest.edgeDistance > 25 {
            // Hysteresis band 25–40: keep current state if already on for this venue.
            if doorstepModeOn, doorstepVenue == nearest.name {
                if doorstepCapReached(venue: nearest.name) {
                    setDoorstepMode(
                        on: false,
                        venue: nearest.name,
                        reason: "cap",
                        edgeMeters: nearest.edgeDistance
                    )
                }
                return
            }
            setDoorstepMode(
                on: false,
                venue: nearest.name,
                reason: "edge>\(Int(nearest.edgeDistance))m",
                edgeMeters: nearest.edgeDistance
            )
            return
        }

        // edge <= 25: eligible for doorstep if under 15-minute approach cap.
        ensureDoorstepApproachStart(venue: nearest.name)
        if doorstepCapReached(venue: nearest.name) {
            setDoorstepMode(
                on: false,
                venue: nearest.name,
                reason: "cap",
                edgeMeters: nearest.edgeDistance
            )
            return
        }
        setDoorstepMode(
            on: true,
            venue: nearest.name,
            reason: nil,
            edgeMeters: nearest.edgeDistance
        )
    }

    private func ensureDoorstepApproachStart(venue: String) {
        onEngineQueue {
            if doorstepApproachStartedAt[venue] == nil {
                doorstepApproachStartedAt[venue] = Date()
            }
        }
    }

    private func doorstepCapReached(venue: String) -> Bool {
        onEngineQueue {
            guard let start = doorstepApproachStartedAt[venue] else { return false }
            return Date().timeIntervalSince(start) >= 900
        }
    }

    private func setDoorstepMode(
        on: Bool,
        venue: String?,
        reason: String?,
        edgeMeters: Double?
    ) {
        let wasOn = doorstepModeOn
        let previousVenue = doorstepVenue
        if on {
            guard let venue else { return }
            if wasOn, previousVenue == venue { return }
            doorstepModeOn = true
            doorstepVenue = venue
            let edgeText = edgeMeters.map { " edge=\(Int($0))m" } ?? ""
            logPresence("doorstep mode on \(venue)\(edgeText)")
            ShadowPresenceLab.shared.noteFeed("doorstep on \(venue)")
            applyDesiredDistanceFilter()
            return
        }

        guard wasOn else {
            doorstepVenue = nil
            return
        }
        let offVenue = venue ?? previousVenue ?? "?"
        doorstepModeOn = false
        doorstepVenue = nil
        resetMovementAnchorToNow()
        let reasonText: String
        if reason == "cap" {
            logPresence("doorstep cap reached \(offVenue)")
            reasonText = "cap"
        } else {
            reasonText = reason ?? "off"
        }
        logPresence("doorstep mode off (\(reasonText))")
        ShadowPresenceLab.shared.noteFeed("doorstep off (\(reasonText))")
        applyDesiredDistanceFilter()
    }

    private func updateAccuracyForDistance(_ distance: Double?) {
        let near =
            stickyVenue != nil
            || (distance.map { $0 < approachRadiusM } ?? false)
        applyAccuracyMode(high: near)
    }

    private var isDwellPending: Bool {
        onEngineQueue {
            dwellFastFollowEnabled
                || (dwellVenue != nil
                    && dwellFixCount >= 1
                    && dwellFixCount < AppConfig.presenceDwellFixCount)
        }
    }

    /// Update the stationary-pause movement anchor (>30 m from current anchor → reset).
    private func updateMovementAnchor(with location: CLLocation) {
        if let anchor = movementAnchor {
            if location.distance(from: anchor) > 30 {
                movementAnchor = location
                movementAnchorAt = Date()
            }
        } else {
            movementAnchor = location
            movementAnchorAt = Date()
        }
    }

    private func resetMovementAnchorToNow() {
        if let last = lastKnownLocation {
            movementAnchor = last
        }
        movementAnchorAt = Date()
    }

    /// Always mode only: drop continuous GPS when backgrounded far away, or when stationary.
    private func evaluateContinuousUpdates(
        nearestCenterDistance: Double,
        source: String,
        location: CLLocation? = nil
    ) {
        guard isRunning else { return }
        guard manager.authorizationStatus == .authorizedAlways else { return }

        // Stationary pause: do not auto-resume just because a fix is within 200 m.
        if continuousUpdatesPaused, continuousPauseReason == .stationary {
            if let location, let anchor = movementAnchor, location.distance(from: anchor) > 100 {
                resumeContinuousUpdates(reason: "moved>\(Int(location.distance(from: anchor)))m")
            }
            return
        }

        let continuousRadius = AppConfig.continuousGpsRadiusMeters
        let fixAfterResume: Bool = {
            guard let resumed = continuousResumedAt else { return true }
            guard let location else { return false }
            return location.timestamp > resumed
        }()
        let farShouldPause =
            !appIsActive
            && stickyVenue == nil
            && !doorstepModeOn
            && nearestCenterDistance > continuousRadius
            && fixAfterResume

        if farShouldPause {
            pauseContinuousUpdates(reason: .far, nearestCenterDistance: nearestCenterDistance, source: source)
            return
        }

        let anchorAge = movementAnchorAt.map { Date().timeIntervalSince($0) } ?? 0
        let stationaryShouldPause =
            !appIsActive
            && stickyVenue == nil
            && !isDwellPending
            && !doorstepModeOn
            && movementAnchor != nil
            && anchorAge >= 300

        if stationaryShouldPause {
            pauseContinuousUpdates(reason: .stationary, nearestCenterDistance: nearestCenterDistance, source: source)
            return
        }

        if continuousUpdatesPaused, continuousPauseReason == .far {
            let reason: String
            if appIsActive {
                reason = "app-active"
            } else if stickyVenue != nil {
                reason = "sticky"
            } else {
                reason = "nearby[\(source)] \(Int(nearestCenterDistance))m"
            }
            resumeContinuousUpdates(reason: reason)
        }
    }

    private func pauseContinuousUpdates(
        reason: ContinuousPauseReason,
        nearestCenterDistance: Double,
        source: String
    ) {
        guard !continuousUpdatesPaused else { return }
        continuousUpdatesPaused = true
        continuousPauseReason = reason
        continuousPausedAt = Date()
        onEngineQueue { self.pausedSinceLastGpsCallback = true }
        DispatchQueue.main.async { [weak self] in
            self?.manager.stopUpdatingLocation()
        }
        switch reason {
        case .far:
            logPresence(
                "continuous GPS pause — far background nearest=\(Int(nearestCenterDistance))m approach=\(Int(AppConfig.continuousGpsRadiusMeters))m [\(source)]"
            )
        case .stationary:
            let age = movementAnchorAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
            let message = "continuous GPS pause (stationary) anchor age=\(age)s"
            logPresence(message)
            ShadowPresenceLab.shared.noteFeed(message)
            startStationaryRegionMonitoring()
        }
    }

    private func resumeContinuousUpdates(reason: String) {
        guard continuousUpdatesPaused else { return }
        let pausedSeconds = continuousPausedAt.map { Int(Date().timeIntervalSince($0)) }
        continuousUpdatesPaused = false
        continuousPauseReason = nil
        continuousPausedAt = nil
        continuousResumedAt = Date()
        stopStationaryRegionMonitoring()
        resetMovementAnchorToNow()
        DispatchQueue.main.async { [weak self] in
            self?.manager.startUpdatingLocation()
        }
        let pausedText = pausedSeconds.map { " paused=\($0)s" } ?? ""
        logPresence("continuous GPS resume — \(reason)\(pausedText)")
        ShadowPresenceLab.shared.noteFeed("continuous GPS resume (\(reason))")
    }

    private func startStationaryRegionMonitoring() {
        guard let anchor = movementAnchor else { return }
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        stopStationaryRegionMonitoring()
        let region = CLCircularRegion(
            center: anchor.coordinate,
            radius: 100,
            identifier: Self.stationaryRegionId
        )
        region.notifyOnEntry = false
        region.notifyOnExit = true
        manager.startMonitoring(for: region)
    }

    private func stopStationaryRegionMonitoring() {
        for region in manager.monitoredRegions where region.identifier == Self.stationaryRegionId {
            manager.stopMonitoring(for: region)
        }
    }

    // MARK: - Watchdog + sticky heartbeat

    private func startWatchdog() {
        stopWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 45)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            let now = Date().timeIntervalSince1970 * 1000
            let lastGps = self.lastGpsCallbackAtMs
            if !self.continuousUpdatesPaused,
               lastGps == 0 || now - lastGps >= 60_000 {
                DispatchQueue.main.async { self.manager.requestLocation() }
            }
            let dwellRetry: CLLocation? = self.onEngineQueue {
                // Also retries a dwell waiting on recent driving; processLocation applies the 90 s rule.
                guard self.dwellVenue != nil,
                      self.dwellFixCount >= 1,
                      self.dwellFixCount < AppConfig.presenceDwellFixCount
                        || self.drivingHoldVenue == self.dwellVenue,
                      let last = self.lastKnownLocation,
                      let anchor = self.dwellAnchorLocationTimestamp,
                      last.timestamp > anchor,
                      Date().timeIntervalSince(last.timestamp) <= 30,
                      now - self.lastProcessTime >= Double(self.pollIntervalMs)
                else { return nil }
                self.lastProcessTime = now
                return last
            }
            if let loc = dwellRetry {
                self.processLocation(loc, force: false, source: "dwell-watchdog")
            }
            if let last = self.lastKnownLocation {
                let scored = self.scoreVenues(
                    latitude: last.coordinate.latitude,
                    longitude: last.coordinate.longitude
                )
                let nearest = scored.first?.centerDistance ?? .greatestFiniteMagnitude
                self.evaluateContinuousUpdates(
                    nearestCenterDistance: nearest,
                    source: "watchdog",
                    location: last
                )
            }
            self.evaluateStickyTimers(source: "watchdog")
            self.evaluateOvernightStopCounting()
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func startStickyHeartbeatTimer() {
        stopStickyHeartbeatTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Check often; actual upsert gated by heartbeatMs.
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in
            self?.evaluateStickyTimers(source: "timer")
        }
        timer.resume()
        stickyHeartbeatTimer = timer
    }

    private func stopStickyHeartbeatTimer() {
        stickyHeartbeatTimer?.cancel()
        stickyHeartbeatTimer = nil
    }

    /// Exit countdown + optional indoor heartbeat. Timer handlers already run on `queue`.
    private func evaluateStickyTimers(source: String) {
        if shouldCompleteExit() {
            completeExit(source: "exit-\(source)")
            return
        }
        // Advance wait-prompt eligibility without needing a fresh GPS sample.
        if proximityZoneEnteredAtMs > 0, !waitPromptEligible, !proximityCandidates.isEmpty {
            let now = Date().timeIntervalSince1970 * 1000
            let elapsed = (now - proximityZoneEnteredAtMs) / 1000
            if elapsed >= AppConfig.waitPromptProximitySeconds {
                waitPromptEligible = true
                publishProximity()
            }
        }
        maybeStickyHeartbeat(source: source)
    }

    private func maybeStickyHeartbeat(source: String) {
        guard let venue = stickyVenue else { return }

        let exiting = onEngineQueue { exitCandidateVenue != nil && exitCandidateSinceMs > 0 }
        if exiting {
            logPresence("sticky heartbeat[\(source)] skipped — exit pending")
            return
        }

        let due = Date().timeIntervalSince1970 * 1000 - lastWriteAtMs >= Double(heartbeatMs)
        guard due else { return }

        if let loc = lastKnownLocation {
            let lat = loc.coordinate.latitude
            let lon = loc.coordinate.longitude
            guard let edge = distanceToFootprintEdge(named: venue, latitude: lat, longitude: lon) else {
                return
            }
            if edge > AppConfig.venueHardClearRadiusMeters {
                logPresence(
                    "hard clear[\(source)] \(venue) edge=\(Int(edge))m >\(Int(AppConfig.venueHardClearRadiusMeters))m"
                )
                completeExit(source: "hard-clear-\(source)")
                return
            }
            if !isInsideFootprint(named: venue, latitude: lat, longitude: lon) {
                logPresence(
                    "sticky heartbeat[\(source)] blocked — outside polygon edge=\(Int(edge))m"
                )
                beginExitCandidate(venue: venue, source: "sticky-\(source)")
                // Headcount only while inside polygon — deactivate write now.
                if lastWrittenVenue != nil {
                    enqueueOrSendDeactivate(source: "left-polygon-\(source)")
                    onEngineQueue {
                        lastWrittenVenue = nil
                        lastWriteAtMs = 0
                    }
                    leftPolygonPendingExit = true
                }
                if shouldCompleteExit() {
                    completeExit(source: "sticky-\(source)")
                }
                return
            }
            let recentSuccess = lastSuccessfulUpsertAtByVenue[venue]
            let recentAttempt = lastHeartbeatAttemptAtByVenue[venue]
            let recent = [recentSuccess, recentAttempt].compactMap { $0 }.max()
            if let recent {
                let ago = Int(Date().timeIntervalSince(recent))
                if ago < 60 {
                    logPresence("heartbeat skipped (recent write \(ago)s ago)")
                    return
                }
            }
            lastHeartbeatAttemptAtByVenue[venue] = Date()
            performUpsert(
                venueName: venue,
                latitude: lat,
                longitude: lon,
                source: "sticky-\(source)",
                venueChanged: false
            )
            return
        }

        logPresence("sticky heartbeat[\(source)] skipped — no lastKnownLocation")
    }

    // MARK: - CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        PresenceEnvironmentMonitor.shared.noteAuthorization(
            manager.authorizationStatus,
            precise: manager.accuracyAuthorization == .fullAccuracy
        )
        adoptAuthorization(manager.authorizationStatus)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let code = (error as NSError).code
        if code == CLError.locationUnknown.rawValue { return }
        logPresence("GPS fail code=\(code) \(error.localizedDescription)", level: "error")
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        ShadowPresenceLab.shared.ingest(location)

        if !isRunning,
           UserDefaults.standard.bool(forKey: Keys.trackingEnabled),
           manager.authorizationStatus == .authorizedAlways {
            logPresence("wake â†’ resume tracking")
            try? startTracking()
        }

        let callbackDate = Date()
        let callbackMs = callbackDate.timeIntervalSince1970 * 1000
        let callback: (gapMs: Double, pausedDuringGap: Bool, publish: Bool, refreshGeofences: Bool) = onEngineQueue {
            let previousMs = self.lastGpsCallbackAtMs
            let pausedDuringGap = self.pausedSinceLastGpsCallback || self.continuousUpdatesPaused
            self.pausedSinceLastGpsCallback = self.continuousUpdatesPaused
            self.lastKnownLocation = location
            self.lastGpsCallbackAtMs = callbackMs
            self.gpsCallbackCount += 1
            let publish = callbackMs - self.lastCoordinatePublishAtMs >= 10_000
            if publish { self.lastCoordinatePublishAtMs = callbackMs }
            let refresh = self.gpsCallbackCount == 1 || callbackMs - self.lastGeofenceRefreshAtMs >= 60_000
            if refresh { self.lastGeofenceRefreshAtMs = callbackMs }
            return (previousMs > 0 ? callbackMs - previousMs : 0, pausedDuringGap, publish, refresh)
        }

        if callback.gapMs >= 60_000, !callback.pausedDuringGap,
           manager.authorizationStatus == .authorizedAlways {
            logPresence("GPS gap \(Int(callback.gapMs / 1000))s (not paused)", level: "warn")
        }

        if callback.publish {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.eventDelegate?.engine(self, didUpdateCoordinate: location.coordinate)
            }
        }

        if manager.authorizationStatus == .authorizedAlways && callback.refreshGeofences {
            refreshMonitoredRegions(reason: "gps")
        }

        let fresh = callbackDate.timeIntervalSince(location.timestamp) <= 30
        if fresh {
            evaluateDriving(location)
        }

        let now = Date().timeIntervalSince1970 * 1000
        let shouldProcess: Bool = onEngineQueue {
            if now - lastProcessTime < Double(pollIntervalMs) { return false }
            lastProcessTime = now
            return true
        }

        if let summary = PresenceDiagnostics.shared.recordGpsCallback(
            accuracy: location.horizontalAccuracy,
            speed: location.speed,
            fresh: fresh,
            processed: shouldProcess,
            gapSeconds: callback.pausedDuringGap ? 0 : callback.gapMs / 1000,
            now: callbackDate
        ) {
            logGpsSummary(summary, location: location)
        }

        guard shouldProcess else { return }

        processLocation(location, force: false, source: "gps")
        flushPendingWrites(reason: "gps")
    }

    // MARK: - Driving

    /// Driving = two consecutive fresh fixes ≤15 s apart, both ≤50 m accuracy and ≥7 m/s.
    private func evaluateDriving(_ location: CLLocation) {
        let newDrive: Bool = onEngineQueue {
            let previous = self.lastFreshFix
            self.lastFreshFix = location
            guard Self.isDrivingFix(location), let previous, Self.isDrivingFix(previous) else { return false }
            let apart = location.timestamp.timeIntervalSince(previous.timestamp)
            guard apart > 0, apart <= Self.drivingPairMaxSeconds else { return false }
            let isNew = self.lastDrivingAt.map {
                location.timestamp.timeIntervalSince($0) > Self.drivingNewDriveSeconds
            } ?? true
            self.lastDrivingAt = location.timestamp
            return isNew
        }
        if newDrive {
            let mph = Int((location.speed * 2.23694).rounded())
            logPresence("driving detected speed=\(Int(location.speed.rounded()))m/s (\(mph)mph)")
        }
    }

    private static func isDrivingFix(_ location: CLLocation) -> Bool {
        location.horizontalAccuracy > 0
            && location.horizontalAccuracy <= drivingMaxAccuracyMeters
            && location.speed >= drivingSpeedMps
    }

    /// Seconds a NEW check-in at `venue` must still wait after driving; nil when it may confirm.
    private func drivingHoldSecondsLeft(for venue: String) -> Int? {
        guard stickyVenue != venue else { return nil }
        return onEngineQueue {
            guard let drove = self.lastDrivingAt else { return nil }
            let left = Self.drivingCheckInHoldSeconds - Date().timeIntervalSince(drove)
            return left > 0 ? Int(left.rounded(.up)) : nil
        }
    }

    private func logGpsSummary(_ summary: PresenceDiagnostics.GpsSummary, location: CLLocation) {
        let scored = scoreVenues(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude
        )
        let nearest = scored.first
        let accuracyText = [summary.accuracyBest, summary.accuracyMedian, summary.accuracyWorst]
            .map { value in value.map { "\($0)" } ?? "-" }
            .joined(separator: "/")
        let speedText = summary.maxSpeed.map { "\(Int($0.rounded()))m/s" } ?? "-"
        let edgeText = nearest.map { "\(Int($0.edgeDistance))m" } ?? "-"
        let mode = highAccuracyMode ? "near/high" : "far/coarse"
        logPresence(
            "gps summary: fixes=\(summary.fixes) processed=\(summary.processed) throttled=\(summary.throttled) stale=\(summary.stale) longestGap=\(summary.longestGapSeconds)s accuracy=\(accuracyText)m maxSpeed=\(speedText) nearest=\(nearest?.name ?? "-") edge=\(edgeText) accuracyMode=\(mode)"
        )
    }

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        let name = venueName(fromRegionId: region.identifier) ?? region.identifier
        ShadowPresenceLab.shared.recordIOS(kind: "region", event: "ENTER", venue: name)
        logPresence("approach ENTER \(name)")
        applyAccuracyMode(high: true)
        if !isRunning, manager.authorizationStatus == .authorizedAlways {
            try? startTracking()
        }
        resumeContinuousUpdates(reason: "region-enter:\(name)")
        onEngineQueue { lastProcessTime = 0 }
        if let last = onEngineQueue({ lastKnownLocation }) {
            processLocation(last, force: true, source: "approach-enter:\(name)")
        }
        manager.requestLocation()
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        if region.identifier == Self.stationaryRegionId {
            stopStationaryRegionMonitoring()
            resumeContinuousUpdates(reason: "stationary-exit")
            return
        }
        let name = venueName(fromRegionId: region.identifier) ?? region.identifier
        ShadowPresenceLab.shared.recordIOS(kind: "region", event: "EXIT", venue: name)
        logPresence("approach EXIT \(name)")
        // Left the 400m approach fence of the sticky venue — past hard-clear; drop immediately.
        if stickyVenue == name {
            logPresence("hard clear[approach-exit] \(name) left \(Int(approachRadiusM))m wake fence")
            completeExit(source: "approach-exit")
            return
        }
        manager.requestLocation()
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        logPresence(
            "geofence fail id=\(region?.identifier ?? "?") \(error.localizedDescription)",
            level: "error"
        )
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        ShadowPresenceLab.shared.recordIOSVisit(visit)
        logPresence(
            String(
                format: "visit wake +/-%.0fm @ %.5f,%.5f",
                visit.horizontalAccuracy,
                visit.coordinate.latitude,
                visit.coordinate.longitude
            )
        )
        applyAccuracyMode(high: true)
        if !isRunning,
           UserDefaults.standard.bool(forKey: Keys.trackingEnabled),
           manager.authorizationStatus == .authorizedAlways {
            try? startTracking()
        }
        manager.requestLocation()
        let synthetic = CLLocation(
            coordinate: visit.coordinate,
            altitude: 0,
            horizontalAccuracy: visit.horizontalAccuracy,
            verticalAccuracy: -1,
            timestamp: visit.departureDate == .distantFuture ? visit.arrivalDate : visit.departureDate
        )
        processLocation(synthetic, force: true, source: "visit")
    }

    // MARK: - Presence decision

    private func processLocation(_ location: CLLocation, force: Bool, source: String) {
        let fixAge = Date().timeIntervalSince(location.timestamp)
        if fixAge > 30 {
            let now = Date()
            if now.timeIntervalSince(lastStaleFixLogAt) >= 30 {
                lastStaleFixLogAt = now
                logPresence("stale fix ignored age=\(Int(fixAge))s")
            }
            return
        }

        updateMovementAnchor(with: location)

        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        let accuracy = location.horizontalAccuracy
        let venueCount = onEngineQueue { venues.count }

        if venueCount == 0 {
            logPresence("scan[\(source)] no venues configured", level: "warn")
            return
        }

        let scored = scoreVenues(latitude: lat, longitude: lon)
        guard let nearest = scored.first else {
            logPresence("scan[\(source)] no coords on venues", level: "warn")
            return
        }

        let traceLines = PresenceDiagnostics.shared.updateVisitTraces(
            scores: scored.map { (name: $0.name, edge: $0.edgeDistance, inside: $0.inside) },
            now: Date()
        )
        for line in traceLines {
            logPresence(line.message, level: line.level)
        }

        defer { evaluateOvernightStopCounting() }
        updateInsideVenueTracking(location: location, scored: scored)
        clearSavedNoIfLeft40m(location: location, scored: scored)

        updateAccuracyForDistance(nearest.centerDistance)
        evaluateContinuousUpdates(
            nearestCenterDistance: nearest.centerDistance,
            source: source,
            location: location
        )
        evaluateDoorstepMode(scored: scored)

        let accuracyUsableForExit =
            accuracy > 0 && accuracy <= AppConfig.presenceMaxAccuracyForExitMeters

        let inZone = scored.filter { $0.edgeDistance <= AppConfig.venueExitRadiusMeters }
        let insidePolygon = inZone.filter(\.inside)
        updateProximityState(inZone: inZone, nowMs: Date().timeIntervalSince1970 * 1000)

        // Prefer presence at closest-center venue among those that contain the user.
        if let present = insidePolygon.first {
            clearExitCandidate()
            leftPolygonPendingExit = false
            let fixTimestamp = location.timestamp
            let dwellState = onEngineQueue { () -> (ready: Bool, count: Int, resetVenue: String?, resetCount: Int) in
                var resetVenue: String?
                var resetCount = 0
                if self.dwellVenue != present.name {
                    if let previous = self.dwellVenue, self.isPendingDwellLocked(previous) {
                        resetVenue = previous
                        resetCount = self.dwellFixCount
                    }
                    self.dwellVenue = present.name
                    self.dwellFixCount = 1
                    self.dwellAnchorLocationTimestamp = fixTimestamp
                    self.dwellFastFollowEnabled = false
                    self.drivingHoldVenue = nil
                } else {
                    self.dwellFixCount += 1
                }
                return (
                    self.dwellFixCount >= AppConfig.presenceDwellFixCount,
                    self.dwellFixCount,
                    resetVenue,
                    resetCount
                )
            }
            if let resetVenue = dwellState.resetVenue {
                let edge = scored.first(where: { $0.name == resetVenue })?.edgeDistance
                logDwellReset(
                    venue: resetVenue,
                    fixes: dwellState.resetCount,
                    edge: edge,
                    accuracy: accuracy,
                    reason: "switched to \(present.name)"
                )
            }
            if !dwellState.ready {
                logPresence(
                    "dwell \(dwellState.count)/\(AppConfig.presenceDwellFixCount) \(present.name) edge=\(Int(present.edgeDistance))m +/-\(Int(accuracy))m [\(source)]"
                )
                if dwellState.count >= 1 {
                    enableDwellFastFollow(venue: present.name)
                }
                return
            }

            if let waitSeconds = drivingHoldSecondsLeft(for: present.name) {
                onEngineQueue { self.drivingHoldVenue = present.name }
                if PresenceDiagnostics.shared.noteDrivingHold(venue: present.name) {
                    logPresence(
                        "check-in waiting \(present.name) - recent driving, \(waitSeconds)s left (dwell \(dwellState.count)) [\(source)]"
                    )
                }
                return
            }

            onEngineQueue {
                self.dwellFastFollowEnabled = false
                self.dwellAnchorLocationTimestamp = nil
                self.drivingHoldVenue = nil
            }
            restoreDistanceFilterForAccuracyMode()

            PresenceDiagnostics.shared.noteConfirmed(venue: present.name, at: Date())
            noteDetectInside(name: present.name, candidates: insidePolygon.count)
            publishConfirmedInside(insidePolygon.map(\.name))
            setSticky(present.name, reason: "confirmed[\(source)]")
            let gate = presenceWriteGate(for: present.name)
            if gate == .suppressed {
                suppressActiveWrite(venue: present.name, source: source)
                return
            }
            if gate == .hold {
                PresenceDiagnostics.shared.noteHeldForConfirm(venue: present.name)
                logPresence("presence held for confirm \(present.name)")
                return
            }
            let writeDecision = shouldUpsert(venue: present.name, force: force)
            if writeDecision.write {
                performUpsert(
                    venueName: present.name,
                    latitude: lat,
                    longitude: lon,
                    source: source,
                    venueChanged: writeDecision.changed
                )
            } else {
                PresenceDiagnostics.shared.noteCounted(venue: present.name)
                logRepeat(
                    type: "presence-ok",
                    venue: present.name,
                    "presence ok \(present.name) - heartbeat not due yet"
                )
            }
            return
        }

        let pendingDwell: (venue: String, count: Int)? = onEngineQueue {
            guard let venue = self.dwellVenue, self.isPendingDwellLocked(venue) else { return nil }
            return (venue, self.dwellFixCount)
        }
        if let pendingDwell {
            let edge = scored.first(where: { $0.name == pendingDwell.venue })?.edgeDistance
            logDwellReset(
                venue: pendingDwell.venue,
                fixes: pendingDwell.count,
                edge: edge,
                accuracy: accuracy,
                reason: "outside polygon"
            )
        }
        resetDwell()

        // Outside all polygons — sticky / buffer handling.
        if let sticky = stickyVenue {
            let stickyScore = scored.first(where: { $0.name == sticky })
            let stickyEdge = stickyScore?.edgeDistance ?? .greatestFiniteMagnitude
            let stickyInBuffer = stickyEdge <= AppConfig.venueExitRadiusMeters

            if stickyInBuffer {
                if !accuracyUsableForExit {
                    logPresence(
                        "sticky HOLD \(sticky) - GPS +/-\(Int(accuracy))m too coarse to exit (need <=\(Int(AppConfig.presenceMaxAccuracyForExitMeters))m) edge=\(Int(stickyEdge))m"
                    )
                    return
                }
                // Left polygon but still in 15 m buffer — drop headcount, start 20 s exit timer.
                if lastWrittenVenue != nil || !leftPolygonPendingExit {
                    if lastWrittenVenue != nil {
                        enqueueOrSendDeactivate(source: "left-polygon-\(source)")
                        onEngineQueue {
                            lastWrittenVenue = nil
                            lastWriteAtMs = 0
                        }
                    }
                    leftPolygonPendingExit = true
                    beginExitCandidate(venue: sticky, source: source)
                } else {
                    beginExitCandidate(venue: sticky, source: source)
                }
                if shouldCompleteExit() {
                    completeExit(source: source)
                }
                return
            }

            // Beyond 15 m buffer → hard clear.
            if !accuracyUsableForExit {
                logPresence(
                    "sticky HOLD \(sticky) - GPS +/-\(Int(accuracy))m too coarse for hard clear edge=\(Int(stickyEdge))m"
                )
                return
            }
            logPresence(
                "hard clear[\(source)] \(sticky) edge=\(Int(stickyEdge))m >\(Int(AppConfig.venueHardClearRadiusMeters))m"
            )
            completeExit(source: "hard-clear-\(source)")
            return
        }

        // No sticky: approaching buffer only (wait-prompt proximity already updated).
        if let near = inZone.first {
            logRepeat(
                type: "buffer-zone",
                venue: near.name,
                "buffer zone \(near.name) edge=\(Int(near.edgeDistance))m (not inside polygon) [\(source)]"
            )
        } else if nearest.centerDistance < approachRadiusM {
            logRepeat(
                type: "approach-zone",
                venue: nearest.name,
                "approach zone \(nearest.name) center=\(Int(nearest.centerDistance))m edge=\(Int(nearest.edgeDistance))m [\(source)]"
            )
        }
    }

    /// Dwell started but not confirmed (or confirmed and waiting on driving). Engine queue only.
    private func isPendingDwellLocked(_ venue: String) -> Bool {
        dwellFixCount > 0
            && (dwellFixCount < AppConfig.presenceDwellFixCount || drivingHoldVenue == venue)
    }

    private func logDwellReset(venue: String, fixes: Int, edge: Double?, accuracy: Double, reason: String) {
        PresenceDiagnostics.shared.noteDwellReset(venue: venue)
        let edgeText = edge.map { "\(Int($0))m" } ?? "-"
        logPresence(
            "dwell reset \(venue) fixes=\(fixes)/\(AppConfig.presenceDwellFixCount) edge=\(edgeText) +/-\(Int(accuracy))m (\(reason))"
        )
    }

    /// Repeated status lines: at most once per 60 s per venue and type; a type change always logs.
    private func logRepeat(type: String, venue: String, _ message: String) {
        guard PresenceDiagnostics.shared.shouldLogRepeat(type: type, venue: venue) else { return }
        logPresence(message)
    }

    private struct VenueScore {
        let name: String
        let centerDistance: Double
        let edgeDistance: Double
        let inside: Bool
    }

    private func scoreVenues(latitude: Double, longitude: Double) -> [VenueScore] {
        let venuesSnapshot = onEngineQueue { venues }
        var scored: [VenueScore] = []
        for venue in venuesSnapshot {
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
                VenueScore(
                    name: venue.name,
                    centerDistance: center,
                    edgeDistance: edge,
                    inside: inside
                )
            )
        }
        // Inside first, then closest center (tie-break for multi-venue).
        return scored.sorted { a, b in
            if a.inside != b.inside { return a.inside && !b.inside }
            return a.centerDistance < b.centerDistance
        }
    }

    private func updateProximityState(inZone: [VenueScore], nowMs: Double) {
        let names = inZone.map(\.name)
        let primary = names.first
        let previousNames = proximityCandidates
        let previousPrimary = proximityPrimary
        let wasEligible = waitPromptEligible

        if names.isEmpty {
            proximityCandidates = []
            proximityPrimary = nil
            proximityZoneEnteredAtMs = 0
            waitPromptEligible = false
            if !previousNames.isEmpty || wasEligible {
                publishProximity()
            }
            return
        }

        if proximityZoneEnteredAtMs == 0 {
            proximityZoneEnteredAtMs = nowMs
        }
        proximityCandidates = names
        proximityPrimary = primary

        let elapsedSec = (nowMs - proximityZoneEnteredAtMs) / 1000
        let eligible = elapsedSec >= AppConfig.waitPromptProximitySeconds
        let changed =
            names != previousNames
            || primary != previousPrimary
            || eligible != wasEligible
        waitPromptEligible = eligible
        if changed {
            publishProximity()
        }
    }

    private func publishProximity() {
        let candidates = proximityCandidates
        let primary = proximityPrimary
        let eligible = waitPromptEligible
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.eventDelegate?.engine(
                self,
                didUpdateProximity: candidates,
                primary: primary,
                waitPromptEligible: eligible
            )
        }
    }

    private func isInsideFootprint(named name: String, latitude: Double, longitude: Double) -> Bool {
        guard let venue = onEngineQueue({ venues.first(where: { $0.name == name }) }) else {
            return false
        }
        return VenueFootprintGeometry.contains(
            latitude: latitude,
            longitude: longitude,
            corners: venue.resolvedCorners
        )
    }

    private func distanceToFootprintEdge(
        named name: String,
        latitude: Double,
        longitude: Double
    ) -> Double? {
        guard let venue = onEngineQueue({ venues.first(where: { $0.name == name }) }) else {
            return nil
        }
        return VenueFootprintGeometry.distanceMetersToEdge(
            latitude: latitude,
            longitude: longitude,
            corners: venue.resolvedCorners
        )
    }

    private func distanceToVenue(named name: String, latitude: Double, longitude: Double) -> Double? {
        // Center distance — used by geofence ranking helpers.
        let venuesSnapshot = onEngineQueue { venues }
        guard let venue = venuesSnapshot.first(where: { $0.name == name }),
              venue.coordinates.count >= 2
        else { return nil }
        return Self.haversineMeters(
            lat1: latitude,
            lon1: longitude,
            lat2: venue.coordinates[0],
            lon2: venue.coordinates[1]
        )
    }

    @discardableResult
    private func noteDwell(venue: String, resetOther: Bool) -> Bool {
        onEngineQueue {
            if dwellVenue != venue {
                dwellVenue = venue
                dwellFixCount = 1
            } else {
                dwellFixCount += 1
            }
            if resetOther { /* already switched above */ }
            return dwellFixCount >= AppConfig.presenceDwellFixCount
        }
    }

    private func resetDwell() {
        onEngineQueue {
            self.dwellVenue = nil
            self.dwellFixCount = 0
            self.dwellAnchorLocationTimestamp = nil
            self.dwellFastFollowEnabled = false
            self.drivingHoldVenue = nil
        }
        restoreDistanceFilterForAccuracyMode()
    }

    private func shouldUpsert(venue: String, force: Bool) -> (write: Bool, changed: Bool) {
        onEngineQueue {
            let changed = venue != lastWrittenVenue
            let msSince = Date().timeIntervalSince1970 * 1000 - lastWriteAtMs
            // While Using visits refresh more often so "N recent" stays accurate while the app is open.
            let intervalMs = skipSupabase ? 120_000.0 : Double(heartbeatMs)
            let heartbeatDue = msSince >= intervalMs || lastWriteAtMs == 0
            if changed { return (true, true) }
            if force, msSince < 30_000, lastWriteAtMs > 0 { return (false, false) }
            if heartbeatDue { return (true, false) }
            return (false, false)
        }
    }

    private func beginExitCandidate(venue: String, source: String) {
        let now = Date().timeIntervalSince1970 * 1000
        let started: Bool = onEngineQueue {
            if exitCandidateVenue == venue, exitCandidateSinceMs > 0 {
                return false
            }
            exitCandidateVenue = venue
            exitCandidateSinceMs = now
            return true
        }
        if started {
            logPresence(
                "exit candidate \(venue) - need \(Int(AppConfig.presenceExitConfirmSeconds))s outside polygon (buffer ≤\(Int(AppConfig.venueExitRadiusMeters))m) [\(source)]"
            )
        } else {
            let elapsed = onEngineQueue { (now - exitCandidateSinceMs) / 1000 }
            logPresence("exit pending \(venue) \(Int(elapsed))s/\(Int(AppConfig.presenceExitConfirmSeconds))s [\(source)]")
        }
    }

    private func clearExitCandidate() {
        onEngineQueue {
            exitCandidateVenue = nil
            exitCandidateSinceMs = 0
        }
    }

    private func shouldCompleteExit() -> Bool {
        onEngineQueue {
            guard exitCandidateVenue != nil, exitCandidateSinceMs > 0 else { return false }
            let elapsed = Date().timeIntervalSince1970 * 1000 - exitCandidateSinceMs
            return elapsed >= AppConfig.presenceExitConfirmSeconds * 1000
        }
    }

    private func completeExit(source: String) {
        let venue = stickyVenue ?? exitCandidateVenue ?? "?"
        ShadowPresenceLab.shared.recordLive(event: "EXIT", venue: venue)
        logPresence("exit confirmed \(venue) [\(source)] - deactivating")
        let clearedNo: [String] = onEngineQueue {
            let names = Array(suppressedVenues.keys).sorted()
            detectInsideAtMsByVenue.removeAll()
            suppressedVenues.removeAll()
            acceptedVenues.removeAll()
            dismissedVenues.removeAll()
            singleCandidateCountedLogged.removeAll()
            return names
        }
        for name in clearedNo {
            logPresence("No cleared \(name) (left)")
        }
        persistSuppressedVenues()
        notifyActiveNoChanged()
        publishConfirmedInside([])
        clearSticky(reason: source)
        resetDwell()
        clearExitCandidate()
        leftPolygonPendingExit = false
        enqueueOrSendDeactivate(source: source)
        applyAccuracyMode(high: false)
        // Proximity may still include buffer-only venues; re-publish after sticky clear.
        if proximityCandidates.isEmpty {
            waitPromptEligible = false
            proximityZoneEnteredAtMs = 0
            publishProximity()
        }
    }

    /// Milliseconds since dwell first confirmed `venue` inside its footprint. Nil before that.
    func millisecondsSinceDetectInside(venue: String) -> Int? {
        onEngineQueue {
            guard let start = detectInsideAtMsByVenue[venue] else { return nil }
            return Int(Date().timeIntervalSince1970 * 1000 - start)
        }
    }

    /// Foreground holds the dwell write so the in-app question can decide the count.
    func setAppIsActive(_ active: Bool) {
        let becameInactive = appIsActive && !active
        let becameActive = !appIsActive && active
        appIsActive = active
        if becameInactive {
            releaseHeldWrite(source: "background")
            if let last = onEngineQueue({ lastKnownLocation }) {
                let scored = scoreVenues(
                    latitude: last.coordinate.latitude,
                    longitude: last.coordinate.longitude
                )
                let nearest = scored.first?.centerDistance ?? .greatestFiniteMagnitude
                evaluateContinuousUpdates(
                    nearestCenterDistance: nearest,
                    source: "background",
                    location: last
                )
            }
        }
        if becameActive {
            resumeContinuousUpdates(reason: "app-active")
            logPresenceState()
        }
    }

    /// Venue waiting for the overnight stop-counting alert, if any.
    func peekPendingStopCountingVenue() -> String? {
        onEngineQueue { pendingStopCountingVenue }
    }

    /// Resolve the overnight alert. `stopCounting` true → neverCount; either way marks asked.
    func resolveStopCountingPrompt(stopCounting: Bool) {
        let venue: String? = onEngineQueue { pendingStopCountingVenue }
        guard let venue else { return }
        if stopCounting {
            neverCount(venue: venue)
        }
        onEngineQueue {
            askedStopCountingVenues.insert(venue)
            lastStopCountingAskAt = Date()
            pendingStopCountingVenue = nil
        }
        persistAskedStopCounting()
        persistPendingStopCountingVenue()
    }

    /// Mock check-ins skip the question and keep the normal dwell write.
    func setPresencePromptsEnabled(_ enabled: Bool) {
        let turnedOff = presencePromptsEnabled && !enabled
        presencePromptsEnabled = enabled
        if turnedOff {
            releaseHeldWrite(source: "prompts-off")
        }
    }

    /// Yes: count this bar now. Other bars in the question are not counted.
    func acceptPresence(venue: String) {
        onEngineQueue {
            suppressedVenues.removeValue(forKey: venue)
            dismissedVenues.remove(venue)
            acceptedVenues.insert(venue)
        }
        persistSuppressedVenues()
        notifyActiveNoChanged()
        ShadowPresenceLab.shared.markTruth(.inside, venue: venue, source: "prompt-yes")
        logPresence("presence accepted \(venue)")
        writeVenueNow(venue, source: "confirm-yes", force: true)
    }

    /// No: do not count these bars until this visit ends.
    func declinePresence(venues: [String]) {
        guard !venues.isEmpty else { return }
        let now = Date()
        onEngineQueue {
            for venue in venues {
                suppressedVenues[venue] = now
                acceptedVenues.remove(venue)
                dismissedVenues.remove(venue)
            }
        }
        persistSuppressedVenues()
        notifyActiveNoChanged()
        logPresence("presence declined \(venues.joined(separator: ", "))")
        for venue in venues {
            let expires = now.addingTimeInterval(12 * 3600)
            logPresence("No saved \(venue) expires=\(formatET(expires))")
        }
        let written = onEngineQueue { lastWrittenVenue }
        if let written, venues.contains(written) {
            removeCountedPresence(venue: written, source: "declined")
        }
    }

    /// Tap away: dwell write proceeds, and the question stays down for this visit.
    func dismissPresenceQuestion(venues: [String]) {
        onEngineQueue {
            for venue in venues where suppressedVenues[venue] == nil {
                dismissedVenues.insert(venue)
                acceptedVenues.remove(venue)
            }
        }
        logPresence("presence question dismissed \(venues.joined(separator: ", "))")
        releaseHeldWrite(source: "dismiss")
    }

    /// Permanent device-only: never count or ask about this venue.
    func neverCount(venue: String) {
        onEngineQueue { neverCountVenues.insert(venue) }
        persistNeverCountVenues()
        logPresence("never-count on \(venue)")
        ShadowPresenceLab.shared.noteFeed("never-count on \(venue)")
        let written = onEngineQueue { lastWrittenVenue }
        if written == venue {
            removeCountedPresence(venue: venue, source: "never-count")
        }
        let inside = onEngineQueue { confirmedInsideNames }
        if inside.contains(venue) {
            publishConfirmedInside(inside.filter { $0 != venue })
        }
    }

    /// Undo a permanent don't-count.
    func allowCounting(venue: String) {
        onEngineQueue { neverCountVenues.remove(venue) }
        persistNeverCountVenues()
        logPresence("never-count off \(venue)")
        ShadowPresenceLab.shared.noteFeed("never-count off \(venue)")
    }

    /// Sorted list of permanent don't-count venues (device only).
    func neverCountList() -> [String] {
        onEngineQueue { neverCountVenues.sorted() }
    }

    private enum PresenceWriteGate {
        case suppressed
        case hold
        case dwell
    }

    private func presenceWriteGate(for venue: String) -> PresenceWriteGate {
        onEngineQueue {
            pruneSuppressedVenuesLocked()
            if neverCountVenues.contains(venue) { return .suppressed }
            if suppressedVenues[venue] != nil { return .suppressed }
            let answered = acceptedVenues.contains(venue) || dismissedVenues.contains(venue)
            if appIsActive, presencePromptsEnabled, !answered {
                let candidates = confirmedInsideNames.filter { name in
                    !neverCountVenues.contains(name) && suppressedVenues[name] == nil
                }
                if candidates.count > 1 { return .hold }
                if candidates.count == 1, !singleCandidateCountedLogged.contains(venue) {
                    singleCandidateCountedLogged.insert(venue)
                    logPresence("presence counted without asking \(venue) (single candidate)")
                }
            }
            return .dwell
        }
    }

    private func isWriteBlocked(_ venue: String) -> Bool {
        onEngineQueue {
            pruneSuppressedVenuesLocked()
            return neverCountVenues.contains(venue) || suppressedVenues[venue] != nil
        }
    }

    private func suppressActiveWrite(venue: String, source: String) {
        let neverCount = onEngineQueue { self.neverCountVenues.contains(venue) }
        PresenceDiagnostics.shared.noteSuppressed(venue: venue, neverCount: neverCount)
        logRepeat(type: "presence-suppressed", venue: venue, "presence suppressed \(venue) [\(source)]")
        let written = onEngineQueue { lastWrittenVenue }
        guard written == venue else { return }
        removeCountedPresence(venue: venue, source: source)
    }

    private func removeCountedPresence(venue: String, source: String) {
        if skipSupabase {
            expirePresenceVisit(venueName: venue, source: source)
        } else {
            enqueueOrSendDeactivate(source: "suppressed-\(source)")
        }
        onEngineQueue {
            if lastWrittenVenue == venue {
                lastWrittenVenue = nil
                lastWriteAtMs = 0
            }
        }
    }

    private func releaseHeldWrite(source: String) {
        let venue = onEngineQueue { stickyVenue }
        guard let venue else { return }
        guard presenceWriteGate(for: venue) != .suppressed else { return }
        writeVenueNow(venue, source: source, force: false)
    }

    private func writeVenueNow(_ venue: String, source: String, force: Bool) {
        guard let loc = onEngineQueue({ lastKnownLocation }) else {
            logPresence("presence write[\(source)] skipped — no fix \(venue)")
            return
        }
        let decision = shouldUpsert(venue: venue, force: force)
        guard decision.write else {
            logRepeat(type: "presence-ok", venue: venue, "presence ok \(venue) - heartbeat not due yet [\(source)]")
            return
        }
        performUpsert(
            venueName: venue,
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            source: source,
            venueChanged: decision.changed
        )
    }

    private func expirePresenceVisit(venueName: String, source: String) {
        ensureSupabaseAPI()
        guard let api = supabase else {
            logPresence("visit expire skipped[\(source)] — no API", level: "warn")
            return
        }
        logPresence("visit expire[\(source)] \(venueName)")
        let startedAt = Date()
        api.expirePresenceVisit(userId: userId, venueName: venueName) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.logPresence(
                    "visit expired[\(source)] \(venueName) rt=\(Self.elapsedMs(since: startedAt))ms queued=\(self.pendingWriteCount())"
                )
                self.emitDidWrite(action: "visit-expire", venue: venueName)
            case .failure(let err):
                self.logUploadFailure(action: "visit-expire", venue: venueName, source: source, startedAt: startedAt)
                self.notifyWriteError(err)
            }
        }
    }

    private func noteDetectInside(name: String, candidates: Int) {
        let now = Date().timeIntervalSince1970 * 1000
        let shouldLog: Bool = onEngineQueue {
            if detectInsideAtMsByVenue[name] != nil { return false }
            detectInsideAtMsByVenue[name] = now
            return true
        }
        if shouldLog {
            logPresence("detect inside \(name) candidates=\(candidates)")
            ShadowPresenceLab.shared.recordLive(event: "ENTER", venue: name)
        }
    }

    private func publishConfirmedInside(_ names: [String]) {
        let filtered = onEngineQueue {
            names.filter { !neverCountVenues.contains($0) }
        }
        guard filtered != confirmedInsideNames else { return }
        confirmedInsideNames = filtered
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let delegate = self.eventDelegate {
                delegate.engine(self, didConfirmInside: filtered)
            } else {
                self.pendingInsideNames = filtered
            }
        }
    }

    private func emitDidWrite(action: String, venue: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let delegate = self.eventDelegate {
                delegate.engine(self, didWrite: action, venueName: venue)
            } else {
                self.pendingDidWrite = (action, venue)
            }
        }
    }

    private func flushPendingDelegateEvents() {
        guard let delegate = eventDelegate else { return }
        if let pending = pendingDidWrite {
            pendingDidWrite = nil
            delegate.engine(self, didWrite: pending.action, venueName: pending.venue)
        }
        if let names = pendingInsideNames {
            pendingInsideNames = nil
            delegate.engine(self, didConfirmInside: names)
        }
    }

    private func setSticky(_ venue: String, reason: String) {
        if stickyVenue != venue {
            logPresence("sticky set \(venue) (\(reason))")
            stickySinceAt = Date()
            UserDefaults.standard.set(stickySinceAt, forKey: Keys.stickySinceAt)
        } else if stickySinceAt == nil {
            stickySinceAt = Date()
            UserDefaults.standard.set(stickySinceAt, forKey: Keys.stickySinceAt)
        }
        stickyVenue = venue
        UserDefaults.standard.set(venue, forKey: Keys.stickyVenue)
        resetMovementAnchorToNow()
        setDoorstepMode(on: false, venue: venue, reason: "sticky", edgeMeters: nil)
        applyAccuracyMode(high: true)
    }

    private func clearSticky(reason: String) {
        if let venue = stickyVenue {
            let visitText = stickySinceAt.map { " visit=\(Self.durationText(Date().timeIntervalSince($0)))" } ?? ""
            logPresence("sticky cleared (\(reason)) was=\(venue)\(visitText)")
        }
        stickyVenue = nil
        stickySinceAt = nil
        UserDefaults.standard.removeObject(forKey: Keys.stickyVenue)
        UserDefaults.standard.removeObject(forKey: Keys.stickySinceAt)
        resetMovementAnchorToNow()
        onEngineQueue {
            lastWrittenVenue = nil
            lastWriteAtMs = 0
        }
    }

    // MARK: - Device-only prefs (never sent to Supabase)

    private func loadDeviceOnlyPresencePrefs() {
        let defaults = UserDefaults.standard
        if let raw = defaults.dictionary(forKey: Keys.suppressedVenues) as? [String: Double] {
            suppressedVenues = raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
        pruneSuppressedVenuesLocked()
        if let list = defaults.array(forKey: Keys.neverCountVenues) as? [String] {
            neverCountVenues = Set(list)
        }
        if let asked = defaults.array(forKey: Keys.askedStopCountingVenues) as? [String] {
            askedStopCountingVenues = Set(asked)
        }
        lastStopCountingAskAt = defaults.object(forKey: Keys.lastStopCountingAskAt) as? Date
        pendingStopCountingVenue = defaults.string(forKey: Keys.pendingStopCountingVenue)
        if let days = defaults.dictionary(forKey: Keys.overnightAutoRemoveDay) as? [String: String] {
            overnightAutoRemoveDayByVenue = days
        }
        insideVenueName = defaults.string(forKey: Keys.insideVenueName)
        insideVenueSinceAt = defaults.object(forKey: Keys.insideVenueSinceAt) as? Date
        if insideVenueName == nil {
            insideVenueSinceAt = nil
        } else if insideVenueSinceAt == nil {
            insideVenueSinceAt = Date()
        }
        if let name = insideVenueName, let since = insideVenueSinceAt {
            logPresence("inside-track restored \(name) since=\(formatET(since))")
        }
        notifyActiveNoChanged()
    }

    private func pruneSuppressedVenuesLocked() {
        let cutoff = Date().addingTimeInterval(-12 * 3600)
        let expired = suppressedVenues.filter { $0.value < cutoff }.map(\.key).sorted()
        guard !expired.isEmpty else { return }
        for name in expired {
            suppressedVenues.removeValue(forKey: name)
            logPresence("No expired \(name) (12h)")
        }
        persistSuppressedVenues()
        notifyActiveNoChanged()
    }

    private func persistSuppressedVenues() {
        let snapshot: [String: Double] = onEngineQueue {
            pruneSuppressedVenuesLocked()
            return suppressedVenues.mapValues { $0.timeIntervalSince1970 }
        }
        UserDefaults.standard.set(snapshot, forKey: Keys.suppressedVenues)
    }

    private func persistNeverCountVenues() {
        let list = onEngineQueue { Array(neverCountVenues).sorted() }
        UserDefaults.standard.set(list, forKey: Keys.neverCountVenues)
    }

    private func persistAskedStopCounting() {
        let snapshot: (asked: [String], lastAsk: Date?) = onEngineQueue {
            (Array(askedStopCountingVenues).sorted(), lastStopCountingAskAt)
        }
        UserDefaults.standard.set(snapshot.asked, forKey: Keys.askedStopCountingVenues)
        if let lastAsk = snapshot.lastAsk {
            UserDefaults.standard.set(lastAsk, forKey: Keys.lastStopCountingAskAt)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.lastStopCountingAskAt)
        }
    }

    private func persistPendingStopCountingVenue() {
        let pending = onEngineQueue { pendingStopCountingVenue }
        if let pending {
            UserDefaults.standard.set(pending, forKey: Keys.pendingStopCountingVenue)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.pendingStopCountingVenue)
        }
    }

    private func persistOvernightAutoRemoveDay() {
        let snapshot = onEngineQueue { overnightAutoRemoveDayByVenue }
        UserDefaults.standard.set(snapshot, forKey: Keys.overnightAutoRemoveDay)
    }

    private func newYorkCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        return cal
    }

    private func newYorkDayString(_ date: Date = Date()) -> String {
        let cal = newYorkCalendar()
        let parts = cal.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0
        )
    }

    private func formatET(_ date: Date?) -> String {
        guard let date else { return "nil" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/New_York")
        formatter.dateFormat = "MMM d h:mm a"
        return "\(formatter.string(from: date)) ET"
    }

    private func mostRecentNewYorkFiveAM(now: Date = Date()) -> Date {
        let cal = newYorkCalendar()
        var parts = cal.dateComponents([.year, .month, .day], from: now)
        parts.hour = 5
        parts.minute = 0
        parts.second = 0
        parts.nanosecond = 0
        let todayFive = cal.date(from: parts) ?? now
        if now > todayFive {
            return todayFive
        }
        return cal.date(byAdding: .day, value: -1, to: todayFive) ?? todayFive
    }

    /// `prune: false` keeps the line read-only (used when entering the background).
    func logPresenceState(prune: Bool = true) {
        let snapshot: String = onEngineQueue {
            if prune {
                pruneSuppressedVenuesLocked()
            }
            let sticky = stickyVenue ?? "nil"
            let stickySince = formatET(stickySinceAt)
            let inside = insideVenueName ?? "nil"
            let insideSince = formatET(insideVenueSinceAt)
            let noParts = suppressedVenues.keys.sorted().map { name -> String in
                let until = (suppressedVenues[name] ?? Date()).addingTimeInterval(12 * 3600)
                return "\(name) until \(formatET(until))"
            }
            let never = neverCountVenues.sorted().joined(separator: ", ")
            let asked = askedStopCountingVenues.sorted().joined(separator: ", ")
            let paused: String
            if continuousUpdatesPaused, continuousPauseReason == .far {
                paused = "far"
            } else if continuousUpdatesPaused, continuousPauseReason == .stationary {
                paused = "stationary"
            } else {
                paused = "no"
            }
            let doorstep = doorstepModeOn ? "on" : "off"
            let now = Date()
            let lastFix: String
            if let fix = self.lastKnownLocation {
                let speed = fix.speed >= 0 ? "\(Int(fix.speed.rounded()))m/s" : "-"
                lastFix = "age=\(Int(now.timeIntervalSince(fix.timestamp)))s acc=\(Int(fix.horizontalAccuracy))m speed=\(speed)"
            } else {
                lastFix = "none"
            }
            let sinceDriving = self.lastDrivingAt.map { "\(Int(now.timeIntervalSince($0)))s" } ?? "never"
            let dwell = self.dwellVenue.map { "\($0) \(self.dwellFixCount)/\(AppConfig.presenceDwellFixCount)" } ?? "nil"
            let pausedFor = self.continuousPausedAt.map { "\(Int(now.timeIntervalSince($0)))s" } ?? "0s"
            return "presence state: sticky=\(sticky) since=\(stickySince); inside=\(inside) since=\(insideSince); no=[\(noParts.joined(separator: ", "))]; neverCount=[\(never)]; asked=[\(asked)]; lastAsk=\(formatET(lastStopCountingAskAt)); pending=\(pendingStopCountingVenue ?? "nil"); gpsPaused=\(paused); doorstep=\(doorstep); lastFix=\(lastFix); sinceDriving=\(sinceDriving); dwell=\(dwell); queued=\(self.pendingWriteCount()); pausedFor=\(pausedFor)"
        }
        logPresence(snapshot)
    }

    private func logOvernightCheck(key: String, line: String) {
        let now = Date()
        if lastOvernightCheckLogKey != key {
            lastOvernightCheckLogKey = key
            lastOvernightCheckLogAt = now
            logPresence(line)
            return
        }
        if let last = lastOvernightCheckLogAt, now.timeIntervalSince(last) < 600 {
            return
        }
        lastOvernightCheckLogAt = now
        logPresence(line)
    }

    private func skipOvernight(_ reason: String, venue: String, rateKey: String? = nil) {
        logOvernightCheck(
            key: "skip \(rateKey ?? reason) \(venue)",
            line: "overnight check: skip \(reason) \(venue)"
        )
    }

    private func updateInsideVenueTracking(location: CLLocation, scored: [VenueScore]) {
        let accuracy = location.horizontalAccuracy
        guard accuracy > 0, accuracy <= 50 else { return }

        if let present = scored.first(where: \.inside) {
            if insideVenueName != present.name {
                insideVenueName = present.name
                insideVenueSinceAt = Date()
                persistInsideVenueTracking()
                logPresence("inside-track set \(present.name) since=\(formatET(insideVenueSinceAt))")
            } else if insideVenueSinceAt == nil {
                insideVenueSinceAt = Date()
                persistInsideVenueTracking()
                logPresence("inside-track set \(present.name) since=\(formatET(insideVenueSinceAt))")
            }
            return
        }

        guard let tracked = insideVenueName else { return }
        let edge: Double
        if let score = scored.first(where: { $0.name == tracked }) {
            edge = score.edgeDistance
        } else if let measured = distanceToFootprintEdge(
            named: tracked,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude
        ) {
            edge = measured
        } else {
            clearInsideVenueTracking(venue: tracked, edgeMeters: 0)
            return
        }
        if edge > 15 {
            clearInsideVenueTracking(venue: tracked, edgeMeters: edge)
        }
    }

    private func clearInsideVenueTracking(venue: String, edgeMeters: Double) {
        insideVenueName = nil
        insideVenueSinceAt = nil
        persistInsideVenueTracking()
        logPresence("inside-track clear \(venue) edge=\(Int(edgeMeters))m")
    }

    private func persistInsideVenueTracking() {
        let snapshot = onEngineQueue { (insideVenueName, insideVenueSinceAt) }
        if let name = snapshot.0 {
            UserDefaults.standard.set(name, forKey: Keys.insideVenueName)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.insideVenueName)
        }
        if let since = snapshot.1 {
            UserDefaults.standard.set(since, forKey: Keys.insideVenueSinceAt)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.insideVenueSinceAt)
        }
    }

    private func notifyStopCountingPending() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .barFestStopCountingPending, object: nil)
        }
    }

    /// Saved "No" venues still in force after the 12 h prune.
    func activeNoVenueNames() -> Set<String> {
        onEngineQueue {
            pruneSuppressedVenuesLocked()
            return Set(suppressedVenues.keys)
        }
    }

    private func notifyActiveNoChanged() {
        let names = activeNoVenueNames()
        if lastNotifiedNoVenues == names { return }
        lastNotifiedNoVenues = names
        if !names.isEmpty {
            logPresence("card: hiding saved No for [\(names.sorted().joined(separator: ", "))]")
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .barFestActiveNoChanged, object: nil)
        }
    }

    /// Clear a saved No when a precise fix is more than 40 m outside that venue.
    private func clearSavedNoIfLeft40m(location: CLLocation, scored: [VenueScore]) {
        let accuracy = location.horizontalAccuracy
        guard accuracy > 0, accuracy <= 30 else { return }
        let names = onEngineQueue { Array(suppressedVenues.keys) }
        guard !names.isEmpty else { return }
        var cleared: [String] = []
        for name in names {
            let edge: Double?
            if let score = scored.first(where: { $0.name == name }) {
                edge = score.edgeDistance
            } else {
                edge = distanceToFootprintEdge(
                    named: name,
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude
                )
            }
            if let edge, edge > 40 {
                cleared.append(name)
            }
        }
        guard !cleared.isEmpty else { return }
        onEngineQueue {
            for name in cleared {
                suppressedVenues.removeValue(forKey: name)
            }
        }
        persistSuppressedVenues()
        notifyActiveNoChanged()
        for name in cleared.sorted() {
            logPresence("No cleared \(name) (left 40m)")
        }
    }

    /// Overnight stay → drop count, suppress visit, queue stop-counting alert.
    private func evaluateOvernightStopCounting() {
        pruneSuppressedVenuesLocked()

        let stickyCandidate: (venue: String, since: Date)? = {
            guard let venue = stickyVenue, let since = stickySinceAt else { return nil }
            return (venue, since)
        }()
        let insideCandidate: (venue: String, since: Date)? = {
            guard stickyCandidate == nil else { return nil }
            guard let venue = insideVenueName, let since = insideVenueSinceAt else { return nil }
            return (venue, since)
        }()
        guard let candidate = stickyCandidate ?? insideCandidate else {
            skipOvernight("no-candidate", venue: "nil")
            return
        }
        let venue = candidate.venue
        let since = candidate.since
        let usingInsideOnly = stickyCandidate == nil

        let hours = Date().timeIntervalSince(since) / 3600
        guard hours >= 2 else {
            skipOvernight(String(format: "too-short %.1fh", hours), venue: venue, rateKey: "too-short")
            return
        }
        let fiveAM = mostRecentNewYorkFiveAM()
        guard since <= fiveAM else {
            skipOvernight("not-spanning-5am", venue: venue)
            return
        }
        guard !neverCountVenues.contains(venue) else {
            skipOvernight("never-count", venue: venue)
            return
        }
        guard !askedStopCountingVenues.contains(venue) else {
            skipOvernight("already-asked", venue: venue)
            return
        }
        if let lastAsk = lastStopCountingAskAt {
            let remaining = 7 * 24 * 3600 - Date().timeIntervalSince(lastAsk)
            if remaining > 0 {
                let daysLeft = max(1, Int(ceil(remaining / (24 * 3600))))
                skipOvernight("weekly-limit (\(daysLeft)d left)", venue: venue, rateKey: "weekly-limit")
                return
            }
        }
        let today = newYorkDayString()
        if overnightAutoRemoveDayByVenue[venue] == today {
            skipOvernight("already-today", venue: venue)
            return
        }
        if pendingStopCountingVenue == venue {
            skipOvernight("pending", venue: venue)
            return
        }

        if usingInsideOnly {
            guard let loc = lastKnownLocation else {
                skipOvernight("no-fix", venue: venue)
                return
            }
            let age = Int(Date().timeIntervalSince(loc.timestamp))
            guard age <= 120 else {
                skipOvernight("stale-fix \(age)s", venue: venue, rateKey: "stale-fix")
                return
            }
            guard isInsideFootprint(
                named: venue,
                latitude: loc.coordinate.latitude,
                longitude: loc.coordinate.longitude
            ) else {
                skipOvernight("not-inside-now", venue: venue)
                return
            }
        } else {
            let loc = lastKnownLocation
            let inside: Bool = {
                guard let loc else { return false }
                return isInsideFootprint(
                    named: venue,
                    latitude: loc.coordinate.latitude,
                    longitude: loc.coordinate.longitude
                )
            }()
            let stillThere = stickyVenue == venue || inside || suppressedVenues[venue] != nil
            guard stillThere else {
                skipOvernight("not-inside-now", venue: venue)
                return
            }
        }

        let written = lastWrittenVenue
        if written == venue {
            removeCountedPresence(venue: venue, source: "overnight")
        }
        let insideNames = confirmedInsideNames
        if insideNames.contains(venue) {
            publishConfirmedInside(insideNames.filter { $0 != venue })
        }
        suppressedVenues[venue] = Date()
        persistSuppressedVenues()
        notifyActiveNoChanged()
        pendingStopCountingVenue = venue
        persistPendingStopCountingVenue()
        overnightAutoRemoveDayByVenue[venue] = today
        persistOvernightAutoRemoveDay()
        logPresence("overnight auto-remove \(venue)")
        ShadowPresenceLab.shared.noteFeed("overnight auto-remove \(venue)")
        logOvernightCheck(key: "fired \(venue)", line: "overnight check: fired \(venue)")
        notifyStopCountingPending()
    }

    // MARK: - Writes + offline queue

    private struct PendingWrite: Codable, Equatable {
        enum Kind: String, Codable { case upsert, deactivate }
        var kind: Kind
        var venueName: String?
        var latitude: Double?
        var longitude: Double?
        var enqueuedAtMs: Double
    }

    private func pendingWriteCount() -> Int {
        loadPendingWrites().count
    }

    private func loadPendingWrites() -> [PendingWrite] {
        guard let data = UserDefaults.standard.data(forKey: Keys.pendingWrites),
              let items = try? JSONDecoder().decode([PendingWrite].self, from: data)
        else { return [] }
        return items
    }

    private func savePendingWrites(_ items: [PendingWrite]) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Keys.pendingWrites)
        }
    }

    private func enqueue(_ item: PendingWrite) {
        var items = loadPendingWrites()
        // Collapse: latest upsert replaces prior upserts; deactivate clears upserts.
        switch item.kind {
        case .deactivate:
            items.removeAll { $0.kind == .upsert }
            items.removeAll { $0.kind == .deactivate }
            items.append(item)
        case .upsert:
            items.removeAll { $0.kind == .upsert }
            items.removeAll { $0.kind == .deactivate }
            items.append(item)
        }
        savePendingWrites(items)
        logPresence("queue +\(item.kind.rawValue) pending=\(items.count) venue=\(item.venueName ?? "nil")")
    }

    private func flushPendingWrites(reason: String) {
        guard !skipSupabase, supabase != nil else { return }
        let items = loadPendingWrites()
        guard !items.isEmpty else { return }
        guard !isFlushingQueue else { return }
        isFlushingQueue = true
        logPresence("queue flush[\(reason)] n=\(items.count)")
        flushNext(items)
    }

    private func flushNext(_ items: [PendingWrite]) {
        guard let first = items.first else {
            isFlushingQueue = false
            return
        }
        let rest = Array(items.dropFirst())
        switch first.kind {
        case .upsert:
            // Drop upserts older than 10 minutes so a phone that comes back online
            // hours later is not counted at a bar it already left.
            let ageMs = Date().timeIntervalSince1970 * 1000 - first.enqueuedAtMs
            if ageMs > 10 * 60 * 1000 {
                logPresence(
                    "queue drop stale upsert ageMin=\(Int(ageMs / 60_000)) venue=\(first.venueName ?? "nil")"
                )
                savePendingWrites(rest)
                flushNext(rest)
                return
            }
            guard let venue = first.venueName else {
                savePendingWrites(rest)
                flushNext(rest)
                return
            }
            sendUpsert(
                venueName: venue,
                latitude: first.latitude ?? 0,
                longitude: first.longitude ?? 0,
                source: "queue",
                venueChanged: true
            ) { [weak self] ok in
                guard let self else { return }
                if ok {
                    self.savePendingWrites(rest)
                    self.flushNext(rest)
                } else {
                    self.isFlushingQueue = false
                }
            }
        case .deactivate:
            sendDeactivate(source: "queue") { [weak self] ok in
                guard let self else { return }
                if ok {
                    self.savePendingWrites(rest)
                    self.flushNext(rest)
                } else {
                    self.isFlushingQueue = false
                }
            }
        }
    }

    private func performUpsert(
        venueName: String,
        latitude: Double,
        longitude: Double,
        source: String,
        venueChanged: Bool
    ) {
        if isWriteBlocked(venueName) {
            logPresence("write skipped suppressed \(venueName) [\(source)]")
            return
        }
        if skipSupabase {
            sendPresenceVisit(venueName: venueName, source: source, venueChanged: venueChanged)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.eventDelegate?.engine(
                self,
                willWrite: "upsert",
                venueName: venueName,
                venueChanged: venueChanged,
                heartbeatDue: !venueChanged
            )
        }

        logPresence(
            "upsert[\(source)] \(venueName) changed=\(venueChanged) @ \(String(format: "%.5f", latitude)),\(String(format: "%.5f", longitude))"
        )

        sendUpsert(
            venueName: venueName,
            latitude: latitude,
            longitude: longitude,
            source: source,
            venueChanged: venueChanged
        ) { [weak self] ok in
            guard let self else { return }
            if !ok {
                self.enqueue(
                    PendingWrite(
                        kind: .upsert,
                        venueName: venueName,
                        latitude: latitude,
                        longitude: longitude,
                        enqueuedAtMs: Date().timeIntervalSince1970 * 1000
                    )
                )
            }
        }
    }

    private func sendPresenceVisit(venueName: String, source: String, venueChanged: Bool) {
        ensureSupabaseAPI()
        guard let api = supabase else {
            logPresence("visit skipped[\(source)] — no API", level: "warn")
            return
        }
        let fix = onEngineQueue { lastKnownLocation }
        guard let fix else {
            logPresence("visit skipped[\(source)] — no fix", level: "warn")
            return
        }
        logPresence("visit write start[\(source)] \(venueName)")
        let startedAt = Date()
        api.upsertPresenceVisit(
            userId: userId,
            venueName: venueName,
            latitude: fix.coordinate.latitude,
            longitude: fix.coordinate.longitude
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                if self.isWriteBlocked(venueName) {
                    self.expirePresenceVisit(venueName: venueName, source: "declined-after-write")
                    return
                }
                self.onEngineQueue {
                    self.lastWrittenVenue = venueName
                    self.lastWriteAtMs = Date().timeIntervalSince1970 * 1000
                }
                self.setSticky(venueName, reason: "visit-ok")
                var line = "visit ok[\(source)] \(venueName)"
                if venueChanged, let ms = self.millisecondsSinceDetectInside(venue: venueName) {
                    line += " detectToWriteMs=\(ms)"
                }
                line += self.uploadStatsText(venue: venueName, startedAt: startedAt)
                self.logPresence(line)
                self.emitDidWrite(action: "visit", venue: venueName)
            case .failure(let err):
                self.logUploadFailure(action: "visit", venue: venueName, source: source, startedAt: startedAt)
                self.notifyWriteError(err)
            }
        }
    }

    private func enqueueOrSendDeactivate(source: String) {
        guard !skipSupabase else { return }
        sendDeactivate(source: source) { [weak self] ok in
            guard let self else { return }
            if !ok {
                self.enqueue(
                    PendingWrite(
                        kind: .deactivate,
                        venueName: nil,
                        latitude: nil,
                        longitude: nil,
                        enqueuedAtMs: Date().timeIntervalSince1970 * 1000
                    )
                )
            }
        }
    }

    private func sendUpsert(
        venueName: String,
        latitude: Double,
        longitude: Double,
        source: String,
        venueChanged: Bool,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard let api = supabase else {
            completion?(false)
            return
        }
        let startedAt = Date()
        api.upsertLiveLocation(
            userId: userId,
            venueName: venueName,
            latitude: latitude,
            longitude: longitude
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                if self.isWriteBlocked(venueName) {
                    self.enqueueOrSendDeactivate(source: "declined-after-write")
                    return
                }
                self.onEngineQueue {
                    self.lastWrittenVenue = venueName
                    self.lastWriteAtMs = Date().timeIntervalSince1970 * 1000
                    self.lastSuccessfulUpsertAtByVenue[venueName] = Date()
                }
                self.setSticky(venueName, reason: "upsert-ok")
                var line = "upsert ok[\(source)] \(venueName) sticky=ON"
                if venueChanged, let ms = self.millisecondsSinceDetectInside(venue: venueName) {
                    line += " detectToWriteMs=\(ms)"
                }
                line += self.uploadStatsText(venue: venueName, startedAt: startedAt)
                self.logPresence(line)
                self.emitDidWrite(action: "upsert", venue: venueName)
                completion?(true)
            case .failure(let err):
                self.logUploadFailure(action: "upsert", venue: venueName, source: source, startedAt: startedAt)
                self.notifyWriteError(err)
                completion?(false)
            }
        }
    }

    private func sendDeactivate(source: String, completion: ((Bool) -> Void)? = nil) {
        guard let api = supabase else {
            completion?(false)
            return
        }
        logPresence("deactivate[\(source)]")
        let startedAt = Date()
        let venue = onEngineQueue { self.lastWrittenVenue } ?? stickyVenue ?? "-"
        api.deactivateLiveLocation(userId: userId) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.logPresence(
                    "deactivate ok[\(source)] venue=\(venue) rt=\(Self.elapsedMs(since: startedAt))ms queued=\(self.pendingWriteCount())"
                )
                self.emitDidWrite(action: "deactivate", venue: nil)
                completion?(true)
            case .failure(let err):
                self.logUploadFailure(action: "deactivate", venue: venue, source: source, startedAt: startedAt)
                self.notifyWriteError(err)
                completion?(false)
            }
        }
    }

    /// " rt=…ms firstInsideToUpload=…s queued=N" for a successful upload; also marks the visit trace.
    private func uploadStatsText(venue: String, startedAt: Date) -> String {
        let firstInside = PresenceDiagnostics.shared.noteUploaded(venue: venue, at: Date())
        let firstInsideText = firstInside.map { "\($0)s" } ?? "-"
        return " rt=\(Self.elapsedMs(since: startedAt))ms firstInsideToUpload=\(firstInsideText) queued=\(pendingWriteCount())"
    }

    private func logUploadFailure(action: String, venue: String, source: String, startedAt: Date) {
        PresenceDiagnostics.shared.noteUploadFailed(venue: venue)
        logPresence(
            "upload failed action=\(action) venue=\(venue) rt=\(Self.elapsedMs(since: startedAt))ms queued=\(pendingWriteCount()) [\(source)]",
            level: "warn"
        )
    }

    private static func elapsedMs(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1000).rounded())
    }

    private static func durationText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours)h\(minutes)m" }
        if minutes > 0 { return "\(minutes)m\(secs)s" }
        return "\(secs)s"
    }

    private func nearestVenues(
        latitude: Double,
        longitude: Double,
        limit: Int
    ) -> [(name: String, distance: Double)] {
        let venuesSnapshot = onEngineQueue { venues }
        var scored: [(name: String, distance: Double)] = []
        for venue in venuesSnapshot {
            guard venue.coordinates.count >= 2 else { continue }
            let d = Self.haversineMeters(
                lat1: latitude,
                lon1: longitude,
                lat2: venue.coordinates[0],
                lon2: venue.coordinates[1]
            )
            scored.append((venue.name, d))
        }
        return scored.sorted { $0.distance < $1.distance }.prefix(limit).map { $0 }
    }

    private func logPresence(_ message: String, level: String = "info") {
        let date = Date()
        DispatchQueue.main.async {
            DiagnosticLog.shared.append(category: "location", message: message, level: level, date: date)
        }
    }

    private func notifyWriteError(_ error: Error) {
        let message: String
        if let apiErr = error as? SupabaseAPIError,
           case .httpStatus(let code, let body) = apiErr {
            message = "HTTP \(code): \(body)"
        } else {
            message = error.localizedDescription
        }
        logPresence("write failed: \(message)", level: "error")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.eventDelegate?.engine(self, didFailWrite: message)
        }
    }

    private static func haversineMeters(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double
    ) -> Double {
        let R = 6_371_000.0
        let phi1 = lat1 * .pi / 180
        let phi2 = lat2 * .pi / 180
        let dPhi = (lat2 - lat1) * .pi / 180
        let dLambda = (lon2 - lon1) * .pi / 180
        let a =
            sin(dPhi / 2) * sin(dPhi / 2)
            + cos(phi1) * cos(phi2) * sin(dLambda / 2) * sin(dLambda / 2)
        let c = 2 * atan2(sqrt(a), sqrt(1 - a))
        return R * c
    }
}

protocol VenueLiveLocationEngineDelegate: AnyObject {
    func engine(_ engine: VenueLiveLocationEngine, didUpdateCoordinate coordinate: CLLocationCoordinate2D)
    func engine(
        _ engine: VenueLiveLocationEngine,
        willWrite action: String,
        venueName: String,
        venueChanged: Bool,
        heartbeatDue: Bool
    )
    func engine(_ engine: VenueLiveLocationEngine, didWrite action: String, venueName: String?)
    /// Dwell-confirmed venues that contain the user (closest center first). Empty after exit.
    func engine(_ engine: VenueLiveLocationEngine, didConfirmInside venues: [String])
    func engine(_ engine: VenueLiveLocationEngine, didFailWrite message: String)
    func engineDidLoseAuthorization(_ engine: VenueLiveLocationEngine)
    func engine(
        _ engine: VenueLiveLocationEngine,
        didUpdateProximity candidates: [String],
        primary: String?,
        waitPromptEligible: Bool
    )
}

extension Notification.Name {
    /// Posted on the main queue when overnight auto-remove sets `pendingStopCountingVenue`.
    static let barFestStopCountingPending = Notification.Name("barFestStopCountingPending")
    /// Posted on the main queue when the saved "No" venue set changes.
    static let barFestActiveNoChanged = Notification.Name("barFestActiveNoChanged")
}
