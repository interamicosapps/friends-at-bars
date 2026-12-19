import Combine
import Foundation
import UIKit
import UserNotifications

/// Opt-in local "Tonight's deals" reminder, Thursday to Saturday at 7 PM New York time.
/// Only ever adds or removes notifications whose identifier starts with `identifierPrefix`.
/// Uses the catalog and the geography passed in; never reads location.
@MainActor
final class TonightDealsNotifier: ObservableObject {
    static let shared = TonightDealsNotifier()

    struct OpenDealsRequest: Equatable {
        let id: Int
        let coldLaunch: Bool
    }

    nonisolated static let identifierPrefix = "barfest-tonight-deals-"
    private static let testIdentifier = "barfest-tonight-deals-test"
    private static let enabledKey = "barfest_tonight_deals_enabled"
    private static let cardDoneKey = "barfest_tonight_deals_card_done"
    /// Set by RootTabView after the first app open.
    private static let firstOpenKey = "barfest_has_completed_first_open"
    /// 0 = Sunday … 6 = Saturday.
    private static let scheduledWeekdays: Set<Int> = [4, 5, 6]
    private static let horizonDays = 14
    private static let detailedDays = 7
    private static let fireHour = 19
    /// From this hour the user has already opened the app this evening, so today is skipped.
    private static let skipTodayHour = 16
    private static let minimumDeals = 3
    private static let maxNamedTitleLength = 40
    private static let dealKinds: Set<String> = ["deal", "food"]

    @Published private(set) var enabled: Bool
    @Published private(set) var permissionGranted = false
    @Published private(set) var cardDone: Bool
    @Published private(set) var openDealsRequest: OpenDealsRequest?
    /// Bumped on every notification tap so the Deals tab resets its filters.
    @Published private(set) var dealsResetToken = 0

    /// True when this process launch is the user's first app open.
    let isFirstAppOpen: Bool

    /// The bell shows on only while iOS permission is still granted.
    var isOn: Bool { enabled && permissionGranted }

    private let center = UNUserNotificationCenter.current()
    private var rescheduleGeneration = 0
    private var rescheduleTask: Task<Void, Never>?
    private var hasEnteredBackground = false
    private var openRequestCounter = 0
    private var lastLogByKey: [String: String] = [:]
    private var backgroundObserver: NSObjectProtocol?

    private init() {
        let defaults = UserDefaults.standard
        enabled = defaults.bool(forKey: Self.enabledKey)
        cardDone = defaults.bool(forKey: Self.cardDoneKey)
        isFirstAppOpen = !defaults.bool(forKey: Self.firstOpenKey)
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hasEnteredBackground = true
            }
        }
        Task { @MainActor in
            await self.refreshPermission()
        }
    }

    // MARK: - Opt-in

    /// Bell or "Turn on" tap. The only place iOS permission is requested.
    /// Returns false (and stays off) when permission is denied.
    func turnOn() async -> Bool {
        let settings = await center.notificationSettings()
        var granted = Self.isGranted(settings.authorizationStatus)
        if !granted {
            granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }
        setPermission(granted)
        guard granted else { return false }
        setEnabled(true)
        return true
    }

    /// Turns the reminder off and removes every pending notification with our prefix now.
    func turnOff() {
        setEnabled(false)
        rescheduleGeneration += 1
        removeAllPending()
    }

    func markCardDone() {
        guard !cardDone else { return }
        cardDone = true
        UserDefaults.standard.set(true, forKey: Self.cardDoneKey)
    }

    /// Clears delivered reminders and re-checks permission (it may have been revoked in Settings).
    func appDidBecomeActive() {
        removeDelivered()
        Task { @MainActor in
            await self.refreshPermission()
        }
    }

    // MARK: - Schedule

    /// Rebuilds the schedule. Does nothing unless on, permitted, and not in the background, so a
    /// background location wake never changes it (allows `.inactive` right after activation or an alert).
    /// Missing catalog data keeps the current schedule.
    func reschedule(listings: [CatalogListing], venues: [CatalogVenue], geography: CatalogGeography?) {
        guard enabled, UIApplication.shared.applicationState != .background else { return }
        guard !listings.isEmpty, !venues.isEmpty, let geography, !geography.is_test else { return }

        rescheduleGeneration += 1
        let generation = rescheduleGeneration
        let plan = Self.makePlan(listings: listings, venues: venues, geography: geography, now: Date())
        let previous = rescheduleTask
        rescheduleTask = Task { @MainActor in
            await previous?.value
            await self.apply(plan, generation: generation)
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        enabled && generation == rescheduleGeneration
    }

    private func apply(_ plan: Plan, generation: Int) async {
        let settings = await center.notificationSettings()
        let granted = Self.isGranted(settings.authorizationStatus)
        setPermission(granted)
        guard granted, isCurrent(generation) else { return }

        for skip in plan.skipped {
            log("tonight deals: skipped \(skip.date) \(skip.reason)", key: "skip-\(skip.date)")
        }

        let wanted = Set(plan.requests.map(\.identifier))
        let pending = await center.pendingNotificationRequests()
        guard isCurrent(generation) else {
            if !enabled { removeAllPending() }
            return
        }
        let stale = pending.map(\.identifier).filter { id in
            id.hasPrefix(Self.identifierPrefix) && id != Self.testIdentifier && !wanted.contains(id)
        }
        if !stale.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: stale)
        }

        for request in plan.requests {
            guard isCurrent(generation) else { break }
            try? await center.add(request)
        }
        guard isCurrent(generation) else {
            // Turned off (or superseded) while adding; an off switch must leave nothing behind.
            if !enabled { removeAllPending() }
            return
        }
        log(
            "tonight deals: scheduled n=\(plan.requests.count) next=\(plan.nextDate ?? "none")",
            key: "scheduled"
        )
    }

    private func removeAllPending() {
        // Known identifiers go synchronously; the sweep catches anything else with our prefix.
        center.removePendingNotificationRequests(withIdentifiers: Self.knownIdentifiers(now: Date()))
        Task { @MainActor in
            let pending = await self.center.pendingNotificationRequests()
            guard !self.enabled else { return }
            let ours = pending.map(\.identifier).filter { $0.hasPrefix(Self.identifierPrefix) }
            if !ours.isEmpty {
                self.center.removePendingNotificationRequests(withIdentifiers: ours)
            }
        }
    }

    private func removeDelivered() {
        Task { @MainActor in
            let delivered = await self.center.deliveredNotifications()
            let ours = delivered.map(\.request.identifier).filter { $0.hasPrefix(Self.identifierPrefix) }
            if !ours.isEmpty {
                self.center.removeDeliveredNotifications(withIdentifiers: ours)
            }
        }
    }

    // MARK: - Tap

    /// Called by the notification delegate when the user taps one of our notifications.
    func handleNotificationTap() {
        openRequestCounter += 1
        openDealsRequest = OpenDealsRequest(id: openRequestCounter, coldLaunch: !hasEnteredBackground)
        dealsResetToken += 1
        DiagnosticLog.shared.append(category: "system", message: "tonight deals: opened from notification")
    }

    func consumeOpenDealsRequest() -> OpenDealsRequest? {
        let request = openDealsRequest
        openDealsRequest = nil
        return request
    }

    // MARK: - Test build

    /// Test build only: tonight's real text in 10 s through the normal tap path.
    /// Leaves the saved setting and the real schedule alone.
    func sendTestNotification(
        listings: [CatalogListing],
        venues: [CatalogVenue],
        geography: CatalogGeography?
    ) async -> String {
        guard DevTestMode.isUIEnabled else { return "Test build only" }
        guard !listings.isEmpty, !venues.isEmpty, let geography, !geography.is_test else {
            return "No catalog or geography yet"
        }
        let settings = await center.notificationSettings()
        var granted = Self.isGranted(settings.authorizationStatus)
        if !granted {
            granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }
        setPermission(granted)
        guard granted else { return "Notification permission denied" }

        guard let pick = Self.testContent(listings: listings, venues: venues, geography: geography, now: Date()) else {
            return "No date in the next 14 days has \(Self.minimumDeals)+ deals"
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 10, repeats: false)
        let request = UNNotificationRequest(identifier: Self.testIdentifier, content: pick.content, trigger: trigger)
        do {
            try await center.add(request)
        } catch {
            return "Test notification failed: \(error.localizedDescription)"
        }
        DiagnosticLog.shared.append(
            category: "system",
            message: "tonight deals: test notification in 10s for \(pick.date)"
        )
        return "Test notification in 10 s (\(pick.date))"
    }

    // MARK: - State + logs

    private func setEnabled(_ value: Bool) {
        if enabled != value {
            enabled = value
            UserDefaults.standard.set(value, forKey: Self.enabledKey)
        }
        log("tonight deals: \(value ? "enabled" : "disabled")", key: "enabled")
    }

    private func setPermission(_ granted: Bool) {
        if permissionGranted != granted {
            permissionGranted = granted
        }
        log("tonight deals: permission granted=\(granted)", key: "permission")
    }

    private func refreshPermission() async {
        let settings = await center.notificationSettings()
        setPermission(Self.isGranted(settings.authorizationStatus))
    }

    /// Skips a line when the last one logged under the same key was identical.
    private func log(_ message: String, key: String) {
        guard lastLogByKey[key] != message else { return }
        lastLogByKey[key] = message
        DiagnosticLog.shared.append(category: "system", message: message)
    }

    private static func isGranted(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    // MARK: - Plan (pure)

    private struct Plan {
        var requests: [UNNotificationRequest] = []
        var skipped: [(date: String, reason: String)] = []
        var nextDate: String?
    }

    private static let newYork = TimeZone(identifier: "America/New_York") ?? .current

    private static var newYorkCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        return calendar
    }

    private static let dateKeyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = newYork
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func identifier(for day: Date) -> String {
        identifierPrefix + dateKeyFormatter.string(from: day)
    }

    /// Every identifier a schedule could use, from yesterday to past the horizon, plus the test one.
    private static func knownIdentifiers(now: Date) -> [String] {
        let calendar = newYorkCalendar
        let today = calendar.startOfDay(for: now)
        var ids = (-1 ... horizonDays + 1).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: today).map { identifier(for: $0) }
        }
        ids.append(testIdentifier)
        return ids
    }

    private static func makePlan(
        listings: [CatalogListing],
        venues: [CatalogVenue],
        geography: CatalogGeography,
        now: Date
    ) -> Plan {
        let calendar = newYorkCalendar
        let today = calendar.startOfDay(for: now)
        let hourNow = calendar.component(.hour, from: now)
        let venueNames = eligibleVenueNames(venues: venues, geography: geography)
        var plan = Plan()

        for offset in 0 ... horizonDays {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            let weekday = calendar.component(.weekday, from: day) - 1
            guard scheduledWeekdays.contains(weekday) else { continue }
            let key = dateKeyFormatter.string(from: day)
            if offset == 0, hourNow >= skipTodayHour {
                plan.skipped.append((key, "after-4pm"))
                continue
            }
            let deals = dealsFor(weekday: weekday, listings: listings, venueNames: venueNames)
            guard deals.count >= minimumDeals else {
                plan.skipped.append((key, "few-deals n=\(deals.count)"))
                continue
            }
            let content = makeContent(deals: deals, day: day, offset: offset, geography: geography, calendar: calendar)
            var fire = calendar.dateComponents([.year, .month, .day], from: day)
            fire.hour = fireHour
            fire.minute = 0
            fire.second = 0
            fire.calendar = calendar
            fire.timeZone = newYork
            let trigger = UNCalendarNotificationTrigger(dateMatching: fire, repeats: false)
            plan.requests.append(UNNotificationRequest(identifier: identifier(for: day), content: content, trigger: trigger))
            if plan.nextDate == nil { plan.nextDate = key }
        }
        return plan
    }

    /// Tonight if it has enough deals, else the next scheduled weekday that does. Ignores the 4 PM rule.
    private static func testContent(
        listings: [CatalogListing],
        venues: [CatalogVenue],
        geography: CatalogGeography,
        now: Date
    ) -> (content: UNMutableNotificationContent, date: String)? {
        let calendar = newYorkCalendar
        let today = calendar.startOfDay(for: now)
        let venueNames = eligibleVenueNames(venues: venues, geography: geography)
        for offset in 0 ... horizonDays {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            let weekday = calendar.component(.weekday, from: day) - 1
            guard offset == 0 || scheduledWeekdays.contains(weekday) else { continue }
            let deals = dealsFor(weekday: weekday, listings: listings, venueNames: venueNames)
            guard deals.count >= minimumDeals else { continue }
            let content = makeContent(deals: deals, day: day, offset: offset, geography: geography, calendar: calendar)
            return (content, dateKeyFormatter.string(from: day))
        }
        return nil
    }

    /// Active, non-test venues in this geography.
    private static func eligibleVenueNames(venues: [CatalogVenue], geography: CatalogGeography) -> Set<String> {
        Set(
            venues
                .filter { $0.geography_id == geography.id && !$0.is_test && $0.is_active }
                .map(\.name)
        )
    }

    private static func dealsFor(
        weekday: Int,
        listings: [CatalogListing],
        venueNames: Set<String>
    ) -> [CatalogListing] {
        listings.filter { listing in
            listing.is_active
                && dealKinds.contains(listing.listing_kind)
                && (listing.days_of_week.isEmpty || listing.days_of_week.contains(weekday))
                && venueNames.contains(listing.venue_name)
        }
    }

    private static func makeContent(
        deals: [CatalogListing],
        day: Date,
        offset: Int,
        geography: CatalogGeography,
        calendar: Calendar
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Tonight in \(geography.name)"
        content.sound = .default
        if offset > detailedDays {
            content.body = "See what's on tonight."
            return content
        }
        let named = deals
            .filter { listing in
                let title = listing.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return !title.isEmpty && title.count <= maxNamedTitleLength
            }
            .sorted { lhs, rhs in
                if lhs.venue_name != rhs.venue_name { return lhs.venue_name < rhs.venue_name }
                if lhs.title != rhs.title { return lhs.title < rhs.title }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        if named.isEmpty {
            content.body = "\(deals.count) deals tonight. See what's on."
        } else {
            let dayNumber = calendar.ordinality(of: .day, in: .era, for: day) ?? offset
            let week = dayNumber / 7
            let pick = named[(week + dayNumber % 7) % named.count]
            let title = pick.title.trimmingCharacters(in: .whitespacesAndNewlines)
            content.body = "\(deals.count) deals tonight, including \(title) at \(pick.venue_name)."
        }
        return content
    }
}

/// Held strongly for the app's lifetime; set in `BarFestApp.init` so cold-launch taps arrive.
final class TonightDealsNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TonightDealsNotificationDelegate()

    /// No banner while the app is open.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let id = response.notification.request.identifier
        if id.hasPrefix(TonightDealsNotifier.identifierPrefix),
           response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    TonightDealsNotifier.shared.handleNotificationTap()
                }
            }