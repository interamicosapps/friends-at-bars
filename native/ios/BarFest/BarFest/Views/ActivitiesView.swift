import CoreLocation
import SwiftUI

struct ActivitiesView: View {
    var onOpenChat: (() -> Void)? = nil
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject private var testMode = TestModeStore.shared
    @ObservedObject private var locationAuth = LocationAuthorizationStore.shared
    @State private var populationSort: PopulationSort = .mostPopulated
    @State private var areaFilter: String?
    @State private var selectedCard: VenueLocationCard?
    @State private var venueSearch = ""
    @FocusState private var searchFocused: Bool
    @State private var showWaitCheckIn = false
    /// Tile-opened editor for a bar this device already reported. Separate from the arrival prompt.
    @State private var manualWaitVenue: String?
    @State private var dismissedCheckInVenue: String?
    @State private var waitSubmitting = false
    @State private var waitSubmitError: String?
    @State private var checkInSelectedVenue: String = ""
    /// After splash, first unreported check-in waits 0.5s so Activities is visible first.
    @State private var allowCheckInOverlay = false
    @State private var checkInRevealTask: Task<Void, Never>?
    @State private var feedbackContext: CatalogFeedbackContext?
    @State private var showNotCountedPlaces = false
    @State private var loggedPresenceCardVisit = false
    @State private var chatPreviewPosts: [ChatPost] = []
    @State private var chatPreviewFetchedAt: Date?
    @State private var chatPreviewLoading = false

    private var searchQuery: String {
        venueSearch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !searchQuery.isEmpty }

    private var displayLocation: CLLocation? {
        VenueLiveLocationEngine.shared.lastDisplayLocation(maxAge: 600)
    }

    private var tonightDeals: [CatalogListing] {
        let loc = self.displayLocation
        let venues = self.venuesByName
        let day = DayFilter.barNightToday.rawValue
        var pool = self.appModel.scopedListings.filter { listing in
            listing.days_of_week.isEmpty || listing.days_of_week.contains(day)
        }
        if let areaFilter {
            pool = pool.filter { $0.area == areaFilter }
        }
        let featured = pool.filter { $0.priority > 0 }.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.venue_name < rhs.venue_name
        }
        let rest = pool.filter { $0.priority <= 0 }.sorted { lhs, rhs in
            let ca = self.appModel.venueCounts[lhs.venue_name] ?? 0
            let cb = self.appModel.venueCounts[rhs.venue_name] ?? 0
            if ca != cb { return ca > cb }
            if let loc,
               let va = venues[lhs.venue_name],
               let vb = venues[rhs.venue_name] {
                let da = GeographyResolver.haversineMeters(
                    lat1: loc.coordinate.latitude,
                    lon1: loc.coordinate.longitude,
                    lat2: va.latitude,
                    lon2: va.longitude
                )
                let db = GeographyResolver.haversineMeters(
                    lat1: loc.coordinate.latitude,
                    lon1: loc.coordinate.longitude,
                    lat2: vb.latitude,
                    lon2: vb.longitude
                )
                if da != db { return da < db }
            }
            return lhs.venue_name < rhs.venue_name
        }
        return featured + rest
    }

    private var venuesByName: [String: CatalogVenue] {
        Dictionary(self.appModel.scopedVenues.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var areaAccents: [String: Color] {
        Dictionary(self.appModel.scopedAreas.map { ($0.long_name, $0.accentColor) }, uniquingKeysWith: { first, _ in first })
    }

    private var areaChipTitle: String? {
        guard let areaFilter else { return nil }
        return appModel.scopedAreas.first(where: { $0.long_name == areaFilter })?.short_name ?? areaFilter
    }

    private var isQuietState: Bool {
        showBarAttendance && !isSearching && locationCards.isEmpty
    }

    private var nearbyBars: [(venue: CatalogVenue, meters: Double)] {
        let loc = self.displayLocation
        guard let loc else { return [] }
        var pool = self.appModel.scopedVenues
        if let areaFilter {
            pool = pool.filter { $0.area == areaFilter }
        }
        return pool
            .map { venue in
                (
                    venue,
                    GeographyResolver.haversineMeters(
                        lat1: loc.coordinate.latitude,
                        lon1: loc.coordinate.longitude,
                        lat2: venue.latitude,
                        lon2: venue.longitude
                    )
                )
            }
            .sorted { $0.1 < $1.1 }
            .prefix(5)
            .map { $0 }
    }

    /// Top 3 scoped bars for tonight's bar weekday by peak typical avg_count.
    private var usuallyBusyTonight: [(venueName: String, peakAvg: Double, slotMinutes: Int)] {
        let weekday = DayFilter.barNightToday.rawValue
        var names = Set(self.appModel.scopedVenues.map(\.name))
        if let areaFilter {
            names = Set(self.appModel.scopedVenues.filter { $0.area == areaFilter }.map(\.name))
        }
        let qualifying = self.appModel.typicalCrowdRows.filter { row in
            row.sample_nights >= 3
                && row.bar_weekday == weekday
                && names.contains(row.venue_name)
        }
        var bestByVenue: [String: VenueTypicalCrowdRow] = [:]
        for row in qualifying {
            if let current = bestByVenue[row.venue_name] {
                if row.avg_count > current.avg_count
                    || (row.avg_count == current.avg_count && row.slot_minutes < current.slot_minutes) {
                    bestByVenue[row.venue_name] = row
                }
            } else {
                bestByVenue[row.venue_name] = row
            }
        }
        return bestByVenue.values
            .sorted { lhs, rhs in
                if lhs.avg_count != rhs.avg_count { return lhs.avg_count > rhs.avg_count }
                return lhs.venue_name < rhs.venue_name
            }
            .prefix(3)
            .map { (venueName: $0.venue_name, peakAvg: $0.avg_count, slotMinutes: $0.slot_minutes) }
    }

    private var canOpenChatPreview: Bool {
        if testMode.uiEnabled && testMode.useMockCheckIns {
            return testMode.simulateLocationAllowed
        }
        return locationAuth.canUseChatLocation
    }

    /// Default: locations with live attendance only. While searching: include zero-attendance matches.
    /// Bars that share an explicit CMS location group appear as one row.
    private var locationCards: [VenueLocationCard] {
        var pool = appModel.scopedVenues
        if let areaFilter {
            pool = pool.filter { $0.area == areaFilter }
        }
        if isSearching {
            let matchedKeys = Set(
                pool
                    .filter { $0.name.localizedCaseInsensitiveContains(searchQuery) }
                    .map { VenueLocationGrouping.key(for: $0) }
            )
            pool = pool.filter { matchedKeys.contains(VenueLocationGrouping.key(for: $0)) }
        }
        var cards = VenueLocationGrouping.cards(from: pool)
        if !isSearching {
            cards = cards.filter {
                $0.attendance(in: appModel.venueCounts) > 0
                    || $0.recentAttendance(in: appModel.recentWhileUsingCounts) > 0
            }
        }
        cards.sort { a, b in
            let ca = a.attendance(in: appModel.venueCounts)
            let cb = b.attendance(in: appModel.venueCounts)
            if ca != cb {
                return populationSort == .mostPopulated ? ca > cb : ca < cb
            }
            let ra = a.recentAttendance(in: appModel.recentWhileUsingCounts)
            let rb = b.recentAttendance(in: appModel.recentWhileUsingCounts)
            if ra != rb {
                return populationSort == .mostPopulated ? ra > rb : ra < rb
            }
            return a.primary.sort_order < b.primary.sort_order
        }
        return cards
    }

    /// Live: OS location. Test Mode + mock: simulate-location toggle (Chat parity).
    private var showBarAttendance: Bool {
        if testMode.uiEnabled && testMode.useMockCheckIns {
            return testMode.simulateLocationAllowed
        }
        return locationAuth.canUseLocation
    }

    /// Real location users answer before the wait card. Mock check-ins keep the timed card.
    private var asksPresenceConfirm: Bool {
        locationAuth.canUseLocation && !(testMode.uiEnabled && testMode.useMockCheckIns)
    }

    /// Inline card venues: inside, not saved-No, not never-count, not dismissed this visit.
    private var presenceCardVenues: [String] {
        let never = Set(VenueLiveLocationEngine.shared.neverCountList())
        return appModel.insideVenueNames.filter { name in
            if appModel.declinedPresenceVenues.contains(name) { return false }
            if appModel.dismissedPresenceVenues.contains(name) { return false }
            if never.contains(name) { return false }
            return true
        }
    }

    private var showPresenceInlineCard: Bool {
        asksPresenceConfirm
            && appModel.splashDidDismiss
            && !presenceCardVenues.isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if showPresenceInlineCard {
                        PresenceInlineCard(
                            venues: presenceCardVenues,
                            confirmedVenue: appModel.confirmedPresenceVenue.flatMap { name in
                                presenceCardVenues.contains(name) ? name : nil
                            },
                            waitAdded: {
                                let venue = appModel.confirmedPresenceVenue ?? presenceCardVenues.first ?? ""
                                return appModel.myWaitMinutes(for: venue) != nil
                                    && appModel.waitSummary(for: venue).mode != .none
                            }(),
                            onAddWait: { openPresenceWait(update: false) },
                            onUpdateWait: { openPresenceWait(update: true) },
                            onNotHere: { declinePresence(presenceCardVenues) },
                            onPick: { acceptPresence($0) },
                            onNone: { declinePresence(presenceCardVenues) },
                            onDismiss: { dismissPresenceQuestion() }
                        )
                        .onAppear { logPresenceCardShownIfNeeded() }
                    }

                    if testMode.useMockCheckIns {
                        HStack(spacing: 10) {
                            Text("Test Mode: showing mock headcounts")
                                .font(.caption)
                                .foregroundStyle(.cyan)
                            Spacer(minLength: 8)
                            Button {
                                testMode.simulateLocationAllowed.toggle()
                                DiagnosticLog.shared.append(
                                    category: "system",
                                    message: "Activities simulate location allowed=\(testMode.simulateLocationAllowed)"
                                )
                            } label: {
                                Image(systemName: testMode.simulateLocationAllowed
                                      ? "location.fill"
                                      : "location.slash")
                                    .font(.body.weight(.semibold))
                            }
                            .accessibilityLabel(
                                testMode.simulateLocationAllowed
                                    ? "Simulate location on"
                                    : "Simulate location off"
                            )
                        }
                    }

                    AlwaysLocationHint()

                    if !tonightDeals.isEmpty {
                        TonightDealsCarousel(
                            items: tonightDeals,
                            venueCounts: appModel.venueCounts,
                            displayLocation: displayLocation,
                            venuesByName: venuesByName,
                            areaAccents: areaAccents,
                            areaTitle: areaChipTitle
                        )
                        .transition(.opacity)
                    }

                    if showBarAttendance {
                        HorizontalChipScroll {
                            ForEach(appModel.scopedAreas) { area in
                                AreaFilterChip(
                                    title: area.short_name,
                                    accent: area.accentColor,
                                    selected: areaFilter == area.long_name
                                ) {
                                    if areaFilter == area.long_name {
                                        areaFilter = nil
                                        populationSort = .mostPopulated
                                    } else {
                                        areaFilter = area.long_name
                                        populationSort = .mostPopulated
                                    }
                                }
                            }
                        }
                    }

                    HStack(alignment: .center, spacing: 8) {
                        Text((areaFilter == nil ? "Bars" : areaFilter!).uppercased())
                            .font(.caption.weight(.semibold))
                            .tracking(1.1)
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer(minLength: 8)
                        Button {
                            openFeedback(prompt: .missingBar, category: .missingBar, source: "activities-header")
                        } label: {
                            Text("Missing Bar?")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.1))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        if showBarAttendance, !locationCards.isEmpty {
                            Button {
                                searchFocused = false
                                populationSort.toggle()
                            } label: {
                                Label(populationSort.rawValue, systemImage: "arrow.up.arrow.down")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(Color.white.opacity(0.1))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Toggle population sort")
                        }
                    }

                    if showBarAttendance {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("Search bars", text: $venueSearch)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                                .focused($searchFocused)
                                .onSubmit { searchFocused = false }
                            if !venueSearch.isEmpty {
                                Button {
                                    venueSearch = ""
                                    searchFocused = false
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear search")
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                        )

                        if locationCards.isEmpty {
                            if isSearching {
                                ContentUnavailableView(
                                    "No Bars Found From That Search",
                                    systemImage: "magnifyingglass",
                                    description: Text("Try another bar name or area.")
                                )
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                                .dismissKeyboardOnTap()
                            } else {
                                ActivitiesNoActivityEmptyState(areaName: areaChipTitle)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 8)
                                    .padding(.bottom, 4)

                                if displayLocation != nil, !nearbyBars.isEmpty {
                                    NearbyBarsSection(
                                        bars: nearbyBars,
                                        onOpen: { venue in
                                            if let card = VenueLocationGrouping.card(
                                                containing: venue,
                                                in: self.appModel.scopedVenues
                                            ) {
                                                self.openVenue(card)
                                            }
                                        }
                                    )
                                }

                                if !usuallyBusyTonight.isEmpty {
                                    UsuallyBusyTonightSection(rows: usuallyBusyTonight)
                                }

                                if canOpenChatPreview, chatPreviewPosts.count >= 2 {
                                    ChatPreviewSection(
                                        posts: chatPreviewPosts,
                                        onOpenChat: { self.onOpenChat?() }
                                    )
                                }
                            }
                        } else {
                            let maxCount = locationCards
                                .map { $0.attendance(in: appModel.venueCounts) }
                                .max() ?? 0
                            LazyVStack(spacing: 0) {
                                ForEach(Array(locationCards.enumerated()), id: \.element.id) { idx, card in
                                    let count = card.attendance(in: appModel.venueCounts)
                                    let recent = card.recentAttendance(in: appModel.recentWhileUsingCounts)
                                    let intensity = Self.busynessIntensity(
                                        count: count,
                                        maxCount: maxCount
                                    )
                                    locationRow(
                                        card: card,
                                        count: count,
                                        recent: recent,
                                        intensity: intensity
                                    )
                                    if idx < locationCards.count - 1 {
                                        Rectangle()
                                            .fill(Color.white.opacity(0.06))
                                            .frame(height: 1)
                                            .padding(.leading, 14)
                                    }
                                }
                            }
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.white.opacity(0.07))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
                            )
                            .dismissKeyboardOnTap()
                        }
                    } else {
                        ActivitiesLocationInlineGate()
                    }

                    if showBarAttendance {
                        Button {
                            showNotCountedPlaces = true
                        } label: {
                            Text("Places you're not counted")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)

                        LegalLinks()
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12)
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color.black.ignoresSafeArea())
            .toolbar(showNotCountedPlaces ? .visible : .hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showNotCountedPlaces) {
                NotCountedPlacesView()
            }
            .refreshable {
                await self.reload(fromPullToRefresh: true)
                await self.refreshChatPreview(force: true)
            }
            .onChange(of: isQuietState) { _, quiet in
                if quiet {
                    Task { await self.refreshChatPreview(force: false) }
                }
            }
            .onAppear {
                if self.isQuietState {
                    Task { await self.refreshChatPreview(force: false) }
                }
            }

                if waitPopupIsPresented {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                        .onTapGesture { dismissWaitPopup() }
                    WaitTimeCheckInPopup(
                        venueNames: waitPopupVenueNames,
                        selectedVenueName: $checkInSelectedVenue,
                        selectedMinutes: appModel.myWaitMinutes(for: checkInSelectedVenue),
                        isSubmitting: waitSubmitting,
                        errorMessage: waitSubmitError,
                        isUpdating: manualWaitVenue != nil,
                        onSelect: { minutes in
                            let venue = checkInSelectedVenue
                            Task { await submitWait(venueName: venue, minutes: minutes) }
                        },
                        onDismiss: { dismissWaitPopup() }
                    )
                    .transition(
                        .opacity.combined(with: .scale(scale: 0.96, anchor: .center))
                    )
                }

            }
            .onChange(of: testMode.useMockCheckIns) { _, _ in
                Task { await appModel.refreshCatalog(); await reload() }
            }
            .onChange(of: appModel.resolvedGeography?.id) { _, _ in
                areaFilter = nil
                venueSearch = ""
                searchFocused = false
                updateCheckInVisibility()
            }
            .onChange(of: appModel.lastVenueName) { old, new in
                if new != old {
                    dismissedCheckInVenue = nil
                }
                if new == nil {
                    cancelCheckInRevealDelay(unlockOverlay: appModel.splashDidDismiss)
                }
                syncCheckInSelectedVenue()
                updateCheckInVisibility()
            }
            .onChange(of: appModel.proximityVenueNames) { _, names in
                if names.isEmpty {
                    dismissedCheckInVenue = nil
                }
                syncCheckInSelectedVenue()
                updateCheckInVisibility()
            }
            .onChange(of: appModel.waitPromptEligible) { _, _ in
                updateCheckInVisibility()
            }
            .onChange(of: appModel.insideVenueNames) { _, names in
                if names.isEmpty {
                    loggedPresenceCardVisit = false
                }
                updateCheckInVisibility()
            }
            .onChange(of: appModel.confirmedPresenceVenue) { _, _ in
                updateCheckInVisibility()
            }
            .onChange(of: appModel.splashDidDismiss) { _, dismissed in
                if dismissed { beginPostSplashCheckInReveal() }
            }
            .onChange(of: appModel.initialBootstrapFinished) { _, finished in
                if finished { updateCheckInVisibility() }
            }
            .onAppear {
                locationAuth.refresh()
                if appModel.splashDidDismiss, !allowCheckInOverlay {
                    beginPostSplashCheckInReveal()
                } else {
                    updateCheckInVisibility()
                }
            }
            .sheet(item: $selectedCard) { card in
                VenueBarSheet(
                    venues: card.venues,
                    listingsByVenueId: Dictionary(
                        uniqueKeysWithValues: card.venues.map { venue in
                            (venue.id, todaysListings(for: venue))
                        }
                    ),
                    geographyId: appModel.resolvedGeography?.id,
                    onReport: { ctx in
                        selectedCard = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            feedbackContext = ctx
                        }
                    }
                )
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $feedbackContext) { ctx in
                CatalogFeedbackSheet(context: ctx)
            }
        }
    }

    private func openFeedback(
        prompt: CatalogFeedbackPrompt,
        category: CatalogFeedbackCategory?,
        source: String,
        venueName: String? = nil
    ) {
        feedbackContext = CatalogFeedbackContext(
            prompt: prompt,
            category: category,
            venueName: venueName,
            listingId: nil,
            listingTitle: nil,
            sourceScreen: source,
            geographyId: appModel.resolvedGeography?.id
        )
    }

    /// Arrival prompt, or the tile editor when this device already has a report.
    private var waitPopupIsPresented: Bool {
        if manualWaitVenue != nil { return true }
        return showWaitCheckIn && !checkInSelectedVenue.isEmpty
    }

    private var waitPopupVenueNames: [String] {
        if let manualWaitVenue { return [manualWaitVenue] }
        return checkInVenueOptions
    }

    private var checkInVenueOptions: [String] {
        let prox = appModel.proximityVenueNames
        if !prox.isEmpty { return prox }
        if let last = appModel.lastVenueName { return [last] }
        return []
    }

    private func syncCheckInSelectedVenue() {
        if let manualWaitVenue {
            checkInSelectedVenue = manualWaitVenue
            return
        }
        let options = checkInVenueOptions
        if options.isEmpty {
            checkInSelectedVenue = ""
            return
        }
        if let primary = appModel.lastVenueName, options.contains(primary) {
            checkInSelectedVenue = primary
        } else if !options.contains(checkInSelectedVenue) {
            checkInSelectedVenue = options[0]
        }
    }

    private func updateCheckInVisibility() {
        if asksPresenceConfirm {
            updateWhileUsingCheckIn()
            return
        }
        syncCheckInSelectedVenue()
        guard showBarAttendance else {
            showWaitCheckIn = false
            return
        }
        guard appModel.waitPromptEligible || appModel.lastVenueName != nil else {
            showWaitCheckIn = false
            return
        }
        // Prefer wait-prompt eligibility (20s in footprint ∪ buffer); also allow
        // confirmed presence (lastVenueName) once eligible or already written.
        let venue = checkInSelectedVenue
        guard !venue.isEmpty else {
            showWaitCheckIn = false
            return
        }
        guard appModel.waitPromptEligible else {
            showWaitCheckIn = false
            return
        }
        // While their report is still on the tile, updates happen from that line.
        if appModel.myWaitMinutes(for: venue) != nil,
           appModel.waitSummary(for: venue).mode != .none {
            showWaitCheckIn = false
            return
        }
        guard dismissedCheckInVenue != venue else {
            // If multi-venue and user dismissed one, still allow if others remain
            // and primary changed — treat dismissed as that specific name only.
            showWaitCheckIn = false
            return
        }
        guard appModel.splashDidDismiss, allowCheckInOverlay else {
            showWaitCheckIn = false
            return
        }
        withAnimation(.easeOut(duration: 0.28)) {
            showWaitCheckIn = true
        }
    }

    /// While Using wait popup is opened only from the inline presence card.
    private func updateWhileUsingCheckIn() {
        showWaitCheckIn = false
    }

    private func logPresenceCardShownIfNeeded() {
        guard !loggedPresenceCardVisit else { return }
        guard let primary = presenceCardVenues.first else { return }
        loggedPresenceCardVisit = true
        let delta = VenueLiveLocationEngine.shared.millisecondsSinceDetectInside(venue: primary)
        let deltaText = delta.map(String.init) ?? "nil"
        DiagnosticLog.shared.append(
            category: "location",
            message: "confirm shown \(primary) detectToPromptMs=\(deltaText) candidates=\(presenceCardVenues.count)"
        )
    }

    private func openPresenceWait(update: Bool) {
        let venue = appModel.confirmedPresenceVenue.flatMap { name in
            presenceCardVenues.contains(name) ? name : nil
        } ?? presenceCardVenues.first
        guard let venue else { return }
        openManualWaitEditor(venueName: venue)
        DiagnosticLog.shared.append(
            category: "system",
            message: update ? "Presence wait update venue=\(venue)" : "Presence wait add venue=\(venue)"
        )
    }

    private func acceptPresence(_ name: String) {
        appModel.acceptPresence(venue: name, otherInside: presenceCardVenues)
        DiagnosticLog.shared.append(
            category: "system",
            message: "Presence Yes (stay on tab) venue=\(name)"
        )
    }

    private func declinePresence(_ venues: [String]) {
        appModel.declinePresence(venues: venues)
        DiagnosticLog.shared.append(
            category: "system",
            message: "Presence No (stay on tab) venues=\(venues.joined(separator: ","))"
        )
    }

    private func dismissPresenceQuestion() {
        appModel.dismissPresenceQuestion(venues: presenceCardVenues)
    }

    /// After splash, pause so Activities is readable before the first unreported check-in card.
    private func beginPostSplashCheckInReveal() {
        syncCheckInSelectedVenue()
        let venue = checkInSelectedVenue.isEmpty ? appModel.lastVenueName : checkInSelectedVenue
        let shouldDelay = showBarAttendance
            && !asksPresenceConfirm
            && appModel.waitPromptEligible
            && venue != nil
            && dismissedCheckInVenue != venue
            && venue.map { appModel.myWaitMinutes(for: $0) == nil } == true

        if shouldDelay {
            showWaitCheckIn = false
            checkInRevealTask?.cancel()
            checkInRevealTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                allowCheckInOverlay = true
                DiagnosticLog.shared.append(
                    category: "system",
                    message: "Wait check-in overlay after splash delay venue=\(venue ?? "nil")"
                )
                updateCheckInVisibility()
            }
        } else {
            allowCheckInOverlay = true
            updateCheckInVisibility()
        }
    }

    private func cancelCheckInRevealDelay(unlockOverlay: Bool) {
        checkInRevealTask?.cancel()
        checkInRevealTask = nil
        if unlockOverlay {
            allowCheckInOverlay = true
        }
    }

    private func openManualWaitEditor(venueName: String) {
        searchFocused = false
        waitSubmitError = nil
        checkInSelectedVenue = venueName
        withAnimation(.easeOut(duration: 0.28)) {
            manualWaitVenue = venueName
        }
    }

    private func dismissWaitPopup() {
        waitSubmitError = nil
        if manualWaitVenue != nil {
            withAnimation(.easeOut(duration: 0.2)) {
                manualWaitVenue = nil
            }
            return
        }
        dismissedCheckInVenue = checkInSelectedVenue
        withAnimation(.easeOut(duration: 0.2)) {
            showWaitCheckIn = false
        }
    }

    private func submitWait(venueName: String, minutes: Int) async {
        waitSubmitting = true
        waitSubmitError = nil
        defer { waitSubmitting = false }
        let wasManual = manualWaitVenue != nil
        do {
            try await appModel.submitWaitReport(venueName: venueName, waitMinutes: minutes)
            withAnimation(.easeOut(duration: 0.2)) {
                manualWaitVenue = nil
                showWaitCheckIn = false
            }
            // Don't clear a dismissal for the bar you're standing at when saving a different bar.
            if !wasManual || venueName == appModel.lastVenueName || appModel.proximityVenueNames.contains(venueName) {
                dismissedCheckInVenue = venueName
            }
        } catch {
            waitSubmitError = UserFacingError.message(for: error)
        }
    }

    private func locationRow(
        card: VenueLocationCard,
        count: Int,
        recent: Int,
        intensity: Double
    ) -> some View {
        let canEditWait = !card.isShared
            && appModel.myWaitMinutes(for: card.primary.name) != nil
            && appModel.waitSummary(for: card.primary.name).mode != .none

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Button {
                    openVenue(card)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(card.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                        Text(card.area)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.45))
                        if !card.isShared && !canEditWait {
                            WaitTimeLabel(
                                summary: appModel.waitSummary(for: card.primary.name),
                                hidesWhenEmpty: true
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(card.title), \(card.area)")

                if canEditWait {
                    waitTimeControl(for: card)
                }
            }

            Button {
                openVenue(card)
            } label: {
                HStack(spacing: 10) {
                    if count == 0 && recent == 0 {
                        Text("No Live Users")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.4))
                            .multilineTextAlignment(.trailing)
                    } else {
                        VStack(alignment: .trailing, spacing: 2) {
                            HStack(spacing: 8) {
                                if count > 0 {
                                    VenueBusynessMeter(intensity: intensity)
                                }
                                Text("\(count)")
                                    .font(.title3.monospacedDigit().weight(.bold))
                                    .foregroundStyle(
                                        count > 0
                                            ? Self.busynessColor(intensity: intensity)
                                            : .white.opacity(0.4)
                                    )
                                    .accessibilityLabel("\(count) live users")
                            }
                            if recent > 0 {
                                Text("\(recent) recent")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.45))
                                    .accessibilityLabel("\(recent) recent while-using visitors")
                            }
                        }
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.22))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 14)
    }

    private func openVenue(_ card: VenueLocationCard) {
        searchFocused = false
        selectedCard = card
    }

    /// This device already reported, so the line opens the update card instead of the bar sheet.
    private func waitTimeControl(for card: VenueLocationCard) -> some View {
        let summary = appModel.waitSummary(for: card.primary.name)
        return Button {
            openManualWaitEditor(venueName: card.primary.name)
        } label: {
            HStack(spacing: 4) {
                WaitTimeLabel(summary: summary, hidesWhenEmpty: true)
                Image(systemName: "pencil")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.1))
            )
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Update wait time for \(card.primary.name)")
    }

    /// Deals/events for this venue that apply today (empty `days_of_week` = any day).
    private func todaysListings(for venue: CatalogVenue) -> [CatalogListing] {
        let day = DayFilter.barNightToday.rawValue
        return appModel.listings
            .filter { listing in
                listing.venue_name.caseInsensitiveCompare(venue.name) == .orderedSame
                    && (listing.days_of_week.isEmpty || listing.days_of_week.contains(day))
            }
            .sorted { lhs, rhs in
                let lhsPrioritized = lhs.priority > 0
                let rhsPrioritized = rhs.priority > 0
                if lhsPrioritized != rhsPrioritized { return lhsPrioritized }
                if lhsPrioritized, rhsPrioritized {
                    if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                    return lhs.title < rhs.title
                }
                return lhs.title < rhs.title
            }
    }

    private func reload(fromPullToRefresh: Bool = false) async {
        if fromPullToRefresh {
            DiagnosticLog.shared.append(
                category: "location",
                message: "Activities pull-to-refresh — refreshing live headcounts"
            )
            await appModel.refreshHeadcounts(source: "activities-pull")
        } else {
            await appModel.refreshCatalog()
        }
        await appModel.refreshWaitTimes()
        if isQuietState {
            await refreshChatPreview(force: fromPullToRefresh)
        }
    }

    private func refreshChatPreview(force: Bool) async {
        guard canOpenChatPreview else {
            chatPreviewPosts = []
            return
        }
        if !force,
           let chatPreviewFetchedAt,
           Date().timeIntervalSince(chatPreviewFetchedAt) < 120 {
            return
        }
        guard !chatPreviewLoading else { return }
        chatPreviewLoading = true
        defer { chatPreviewLoading = false }
        do {
            let useLocal = testMode.uiEnabled && testMode.useMockCheckIns
            let raw: [ChatPost]
            if useLocal {
                raw = ChatClientModeration.filterVisible(
                    TestChatStore.shared.feed(sort: "recent")
                )
            } else {
                raw = ChatClientModeration.filterVisible(
                    try await ChatService.fetchFeed(sort: "recent")
                )
            }
            guard let geoId = appModel.resolvedGeography?.id else {
                chatPreviewPosts = []
                chatPreviewFetchedAt = Date()
                return
            }
            let venueNames = Set(appModel.scopedVenues.map(\.name))
            let filtered = raw.filter { post in
                guard post.parent_id == nil else { return false }
                if let postGeo = post.geography_id {
                    return postGeo == geoId
                }
                if post.venue_name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return false
                }
                return venueNames.contains(post.venue_name)
            }
            let areaScoped: [ChatPost]
            if let areaFilter {
                let names = Set(appModel.scopedVenues.filter { $0.area == areaFilter }.map(\.name))
                areaScoped = filtered.filter { post in
                    let venue = post.venue_name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if venue.isEmpty { return true }
                    return names.contains(post.venue_name)
                }
            } else {
                areaScoped = filtered
            }
            let cutoff = Date().addingTimeInterval(-2 * 3600)
            let recent = areaScoped.filter { post in
                guard let date = Self.parseChatDate(post.created_at) else { return false }
                return date >= cutoff
            }
            .sorted { lhs, rhs in
                (Self.parseChatDate(lhs.created_at) ?? .distantPast)
                    > (Self.parseChatDate(rhs.created_at) ?? .distantPast)
            }
            if recent.count >= 3 {
                chatPreviewPosts = Array(recent.prefix(2))
            } else {
                chatPreviewPosts = []
            }
            chatPreviewFetchedAt = Date()
        } catch {
            chatPreviewPosts = []
        }
    }

    private static func parseChatDate(_ iso: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: iso) { return date }
        if let date = ISO8601DateFormatter().date(from: iso) { return date }
        return ISO8601DateFormatter().date(
            from: iso.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression)
        )
    }

    /// 0…1 relative to the busiest venue in the currently filtered list.
    static func busynessIntensity(count: Int, maxCount: Int) -> Double {
        guard count > 0, maxCount > 0 else { return 0 }
        return min(1, Double(count) / Double(maxCount))
    }

    /// Nightlife-friendly quiet → medium → hot scale (desaturated, readable on black).
    static func busynessColor(intensity: Double) -> Color {
        if intensity < 0.34 {
            return Color(red: 0.42, green: 0.78, blue: 0.58)
        }
        if intensity < 0.67 {
            return Color(red: 0.95, green: 0.72, blue: 0.32)
        }
        return Color(red: 0.96, green: 0.42, blue: 0.34)
    }
}

/// Short relative-busyness bar next to the headcount (color + fill length).
private struct VenueBusynessMeter: View {
    let intensity: Double

    var body: some View {
        let color = ActivitiesView.busynessColor(intensity: intensity)
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.12))
            Capsule()
                .fill(color)
                .frame(width: max(4, 28 * intensity))
        }
        .frame(width: 28, height: 5)
        .accessibilityHidden(true)
    }
}

/// Compact quiet-state line when no bars currently have live attendance.
private struct ActivitiesNoActivityEmptyState: View {
    var areaName: String?

    private var message: String {
        if let areaName, !areaName.isEmpty {
            return "Quiet in \(areaName) so far tonight"
        }
        return "Quiet so far tonight"
    }

    var body: some View {
        Text(message)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.7))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
}

private struct NearbyBarsSection: View {
    let bars: [(venue: CatalogVenue, meters: Double)]
    let onOpen: (CatalogVenue) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Nearby bars")
                .font(.caption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.55))
            VStack(spacing: 0) {
                ForEach(Array(bars.enumerated()), id: \.element.venue.id) { idx, row in
                    Button {
                        onOpen(row.venue)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.venue.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                if !row.venue.area.isEmpty {
                                    Text(row.venue.area)
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.45))
                                }
                            }
                            Spacer(minLength: 8)
                            Text(USDistanceFormat.string(meters: row.meters))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.plain)
                    if idx < bars.count - 1 {
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .frame(height: 1)
                            .padding(.leading, 14)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
            )
        }
        .padding(.top, 8)
    }
}

private struct UsuallyBusyTonightSection: View {
    let rows: [(venueName: String, peakAvg: Double, slotMinutes: Int)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Usually busy tonight")
                .font(.caption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.55))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.venueName) { idx, row in
                    HStack {
                        Text(row.venueName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer(minLength: 8)
                        Text("usually peaks ~\(LiveLocationService.typicalCrowdClock(slotMinutes: row.slotMinutes))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    if idx < rows.count - 1 {
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .frame(height: 1)
                            .padding(.leading, 14)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
            )
        }
        .padding(.top, 8)
    }
}

private struct ChatPreviewSection: View {
    let posts: [ChatPost]
    let onOpenChat: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("From the chat")
                .font(.caption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.55))
            VStack(alignment: .leading, spacing: 12) {
                ForEach(posts) { post in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(post.body)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Text(relativeTime(post.created_at))
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
                Button("Open chat", action: onOpenChat)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
            )
        }
        .padding(.top, 8)
    }

    private func relativeTime(_ iso: String) -> String {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = fractional.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        guard let date else { return "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
