import SwiftUI
import UIKit

struct LogView: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject private var log = DiagnosticLog.shared
    @ObservedObject private var testMode = TestModeStore.shared
    @ObservedObject private var shadow = ShadowPresenceLab.shared
    @State private var filter = "all"
    @State private var statusText = ""
    @State private var copyFlash: String?
    @State private var truthFlash: String?
    @State private var summaryExpanded = true
    @State private var tonightTestStatus: String?
    @State private var tonightTestSending = false

    private var filtered: [DiagnosticEntry] {
        let list = log.entries.reversed()
        if filter == "all" { return Array(list) }
        return list.filter { $0.category == filter }
    }

    private var truthVenueName: String {
        shadow.selectedTruthVenue
            ?? shadow.truthCandidates.first?.name
            ?? "—"
    }

    private var truthVenueDistanceText: String {
        guard let match = shadow.truthCandidates.first(where: { $0.name == truthVenueName }) else {
            return "—"
        }
        return "\(Int(match.distanceM)) m"
    }

    private var copyDisabled: Bool {
        if filter == "shadow" { return false }
        return filtered.isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                if DevTestMode.isUIEnabled {
                    shadowSummaryCard
                        .padding(.horizontal)
                        .padding(.top, 8)

                    truthRow
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                    tonightDealsTestRow
                        .padding(.horizontal)
                        .padding(.bottom, 4)
                }

                HorizontalChipScroll {
                    ForEach(["all", "location", "shadow", "system", "chat", "error"], id: \.self) { cat in
                        Button(cat) { filter = cat }
                            .buttonStyle(.bordered)
                            .tint(filter == cat ? .accentColor : .secondary)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)

                Text(statusText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
                    .textSelection(.enabled)

                if let copyFlash {
                    Text(copyFlash)
                        .font(.caption2)
                        .foregroundStyle(.cyan)
                        .padding(.horizontal)
                        .padding(.bottom, 4)
                }

                List(filtered) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(entry.category.uppercased())
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(entry.date, style: .time)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(entry.message)
                            .font(.caption.monospaced())
                            .foregroundStyle(entry.level == "error" ? .red : .primary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                    .contextMenu {
                        Button("Copy line") {
                            copyText(formatEntry(entry), flash: "Copied line")
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Copy") {
                            copyText(formatEntry(entry), flash: "Copied line")
                        }
                        .tint(.blue)
                    }
                }
                .listStyle(.plain)
            }
            .navigationTitle("Log")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Refresh") { refreshStatus() }
                }
                ToolbarItem(placement: .principal) {
                    Button {
                        copyVisibleLogs()
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(copyDisabled)
                    .accessibilityLabel("Copy visible logs (\(filtered.count))")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear") { log.clear() }
                }
            }
            .task {
                DiagnosticLog.shared.append(category: "system", message: "Log page opened")
                refreshStatus()
            }
        }
    }

    private var shadowSummaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    summaryExpanded.toggle()
                }
            } label: {
                HStack {
                    Text("Shadow summary (this session)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: summaryExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if summaryExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        summaryHeader("Det")
                        summaryHeader("In")
                        summaryHeader("Out")
                        summaryHeader("Δin")
                        summaryHeader("Δout")
                        summaryHeader("FE")
                        summaryHeader("Miss")
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                    ForEach(shadow.summaryRows) { row in
                        HStack(spacing: 4) {
                            Text(row.name)
                                .font(.caption2.monospaced())
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(row.enters)")
                                .font(.caption2.monospaced())
                                .frame(width: 28, alignment: .trailing)
                            Text("\(row.exits)")
                                .font(.caption2.monospaced())
                                .frame(width: 28, alignment: .trailing)
                            Text(row.avgEnterDelayText)
                                .font(.caption2.monospaced())
                                .frame(width: 40, alignment: .trailing)
                            Text(row.avgExitDelayText)
                                .font(.caption2.monospaced())
                                .frame(width: 40, alignment: .trailing)
                            Text("\(row.falseEnters)")
                                .font(.caption2.monospaced())
                                .frame(width: 28, alignment: .trailing)
                            Text("\(row.misses)")
                                .font(.caption2.monospaced())
                                .frame(width: 32, alignment: .trailing)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button("Reset session") {
                        ShadowPresenceLab.shared.resetSession()
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        copyFlash = "Shadow session reset"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copyFlash == "Shadow session reset" { copyFlash = nil }
                        }
                    }
                    .buttonStyle(.bordered)

                    Button("Copy summary") {
                        copyText(shadow.summaryPlainText(), flash: "Copied shadow summary")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func summaryHeader(_ title: String) -> some View {
        Text(title)
            .frame(
                width: title == "Det" ? nil : (title == "Miss" ? 32 : (title.hasPrefix("Δ") ? 40 : 28)),
                alignment: title == "Det" ? .leading : .trailing
            )
            .frame(maxWidth: title == "Det" ? .infinity : nil, alignment: .leading)
    }

    private var truthRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Truth venue:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Menu {
                    ForEach(shadow.truthCandidates) { option in
                        Button("\(option.name) (\(Int(option.distanceM)) m)") {
                            shadow.selectedTruthVenue = option.name
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("\(truthVenueName) (\(truthVenueDistanceText))")
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(shadow.truthCandidates.isEmpty)
            }

            HStack(spacing: 8) {
                truthButton("Outside, nearby") {
                    markTruth(.outsideNearby)
                }
                truthButton("I'm inside now") {
                    markTruth(.inside)
                }
                truthButton("I just left") {
                    markTruth(.left)
                }
            }

            if let truthFlash {
                Text(truthFlash)
                    .font(.caption2)
                    .foregroundStyle(.mint)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Test build only. Sends tonight's real text in 10 s without touching the saved setting or schedule.
    private var tonightDealsTestRow: some View {
        HStack(spacing: 8) {
            Button {
                self.sendTonightDealsTest()
            } label: {
                Text("Send test deals notification")
                    .font(.caption2.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .disabled(tonightTestSending)
            if let tonightTestStatus {
                Text(tonightTestStatus)
                    .font(.caption2)
                    .foregroundStyle(.mint)
                    .lineLimit(2)
            }
        }
    }

    private func sendTonightDealsTest() {
        tonightTestSending = true
        Task { @MainActor in
            let status = await TonightDealsNotifier.shared.sendTestNotification(
                listings: self.appModel.listings,
                venues: self.appModel.venues,
                geography: self.appModel.resolvedGeography
            )
            self.tonightTestSending = false
            self.tonightTestStatus = status
        }
    }

    private func truthButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.bordered)
        .disabled(truthVenueName == "—" || shadow.truthCandidates.isEmpty)
    }

    private func markTruth(_ kind: ShadowPresenceLab.TruthKind) {
        let venue = truthVenueName
        guard venue != "—" else { return }
        ShadowPresenceLab.shared.markTruth(kind, venue: venue, source: "button")
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let flash: String
        switch kind {
        case .outsideNearby: flash = "Marked outside nearby · \(venue)"
        case .inside: flash = "Marked inside · \(venue)"
        case .left: flash = "Marked left · \(venue)"
        }
        truthFlash = flash
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if truthFlash == flash { truthFlash = nil }
        }
    }

    private func copyVisibleLogs() {
        let filterLabel = filter == "all" ? "all" : filter
        let body = filtered.map(formatEntry).joined(separator: "\n")
        let text: String
        if filter == "shadow" {
            let summary = shadow.summaryPlainText()
            text = body.isEmpty ? summary : summary + "\n\n" + body
        } else {
            text = body
        }
        let countNote = filtered.isEmpty && filter == "shadow"
            ? "Copied shadow summary"
            : "Copied \(filtered.count) \(filterLabel) log\(filtered.count == 1 ? "" : "s")"
        copyText(text, flash: countNote)
    }

    private func formatEntry(_ entry: DiagnosticEntry) -> String {
        let df = ISO8601DateFormatter()
        return "[\(df.string(from: entry.date))] \(entry.level.uppercased()) \(entry.category): \(entry.message)"
    }

    private func copyText(_ text: String, flash: String) {
        UIPasteboard.general.string = text
        copyFlash = flash
        DiagnosticLog.shared.append(category: "system", message: flash)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copyFlash == flash { copyFlash = nil }
        }
    }

    private func refreshStatus() {
        let engine = VenueLiveLocationEngine.shared.currentState()
        let uid = AnonymousIdentity.userId()
        let prefix = String(uid.prefix(20))
        let auth = LocationAuthorizationStore.shared.status.rawValue
        statusText = """
        bundle=\(Bundle.main.bundleIdentifier ?? "?")
        userId=\(prefix)…
        lastVenue=\(appModel.lastVenueName ?? "nil")
        engineRunning=\(engine.isRunning) lastWrite=\(engine.lastWriteAtMs)
        locationAuth=\(auth)
        testModeMock=\(testMode.useMockCheckIns) simLoc=\(testMode.simulateLocationAllowed)
        supabaseURL=\(AppConfig.supabaseURL.prefix(40))…
        venues=\(appModel.venues.count) listings=\(appModel.listings.count)
        """
        DiagnosticLog.shared.append(category: "system", message: "Status refresh")
    }
}
