import CoreLocation
import SwiftUI
import UIKit

/// Tonight carousel on Activity: paged deals with a peek of the next card.
struct TonightDealsCarousel: View {
    let items: [CatalogListing]
    let venueCounts: [String: Int]
    let displayLocation: CLLocation?
    let venuesByName: [String: CatalogVenue]
    let areaAccents: [String: Color]
    let areaTitle: String?
    @State private var scrolledID: UUID?
    @State private var detailItem: CatalogListing?

    static let gold = Color(red: 0.95, green: 0.72, blue: 0.28)
    static let cardStroke = Color(red: 1.0, green: 0.78, blue: 0.35).opacity(0.55)

    private var currentIndex: Int {
        guard let scrolledID, let idx = items.firstIndex(where: { $0.id == scrolledID }) else {
            return 0
        }
        return idx
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(areaTitle.map { "Tonight in \($0)" } ?? "Tonight")
                    .font(.caption.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(.white.opacity(0.7))
                Spacer(minLength: 8)
                Text("\(currentIndex + 1) / \(items.count)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(items) { item in
                        TonightDealCard(
                            item: item,
                            liveCount: venueCounts[item.venue_name] ?? 0,
                            distanceText: distanceText(for: item),
                            areaAccent: areaAccents[item.area] ?? CampusArea.matching(areaRaw: item.area)?.accentColor ?? .blue
                        )
                        .containerRelativeFrame(.horizontal) { length, _ in
                            length * 0.85
                        }
                        .id(item.id)
                        .onTapGesture { self.detailItem = item }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $scrolledID)
            .onChange(of: scrolledID) { old, new in
                guard old != nil, new != nil, old != new else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
        .animation(.easeInOut(duration: 0.28), value: items.map(\.id))
        .onAppear {
            if self.scrolledID == nil {
                self.scrolledID = self.items.first?.id
            }
        }
        .onChange(of: items.map(\.id)) { _, ids in
            if let scrolledID = self.scrolledID, ids.contains(scrolledID) { return }
            self.scrolledID = ids.first
        }
        .sheet(item: $detailItem) { item in
            PriorityDealDetailSheet(item: item)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func distanceText(for item: CatalogListing) -> String? {
        guard let displayLocation, let venue = venuesByName[item.venue_name] else { return nil }
        let meters = GeographyResolver.haversineMeters(
            lat1: displayLocation.coordinate.latitude,
            lon1: displayLocation.coordinate.longitude,
            lat2: venue.latitude,
            lon2: venue.longitude
        )
        return USDistanceFormat.string(meters: meters)
    }
}

private struct TonightDealCard: View {
    let item: CatalogListing
    let liveCount: Int
    let distanceText: String?
    let areaAccent: Color

    private var featured: Bool { item.priority > 0 }
    private var titleText: String {
        let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? item.venue_name : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if featured && liveCount > 0 {
                HStack {
                    Spacer(minLength: 0)
                    featuredPill
                }
            }

            HStack(alignment: .center, spacing: 8) {
                Text(item.venue_name.uppercased())
                    .font(.caption.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if liveCount > 0 {
                    livePill
                } else if featured {
                    featuredPill
                }
            }

            Text(titleText)
                .font(.title3.bold())
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                let time = item.time_label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !time.isEmpty || distanceText != nil {
                    Text(bottomMeta(time: time))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                ForEach(Array(item.type_labels.prefix(2)), id: \.self) { label in
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(badgeColor(for: label).opacity(0.28))
                        .foregroundStyle(badgeColor(for: label))
                        .clipShape(Capsule())
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 130, alignment: .topLeading)
        .background(cardBackground)
        .overlay(alignment: .leading) {
            if !featured {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(areaAccent)
                    .frame(width: 3)
                    .padding(.vertical, 10)
                    .padding(.leading, 1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
    }

    private var featuredPill: some View {
        Text(DealPlacement.featuredLabel)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(TonightDealsCarousel.gold.opacity(0.22))
            .foregroundStyle(TonightDealsCarousel.gold)
            .clipShape(Capsule())
    }

    private var livePill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Color(red: 0.32, green: 0.82, blue: 0.48))
                .frame(width: 6, height: 6)
                .modifier(SoftPulse())
            Text("\(liveCount) here")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.1))
        .clipShape(Capsule())
    }

    @ViewBuilder
    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        if featured {
            shape
                .fill(Color.white.opacity(0.07))
                .overlay(shape.strokeBorder(TonightDealsCarousel.cardStroke, lineWidth: 1))
                .shadow(color: TonightDealsCarousel.gold.opacity(0.18), radius: 10, y: 2)
        } else {
            shape
                .fill(Color.white.opacity(0.07))
                .overlay(shape.strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
        }
    }

    private func bottomMeta(time: String) -> String {
        if time.isEmpty { return distanceText ?? "" }
        if let distanceText { return "\(time) · \(distanceText)" }
        return time
    }

    private func badgeColor(for label: String) -> Color {
        if label.localizedCaseInsensitiveContains("event") {
            return Color(red: 0.78, green: 0.58, blue: 0.95)
        }
        return TonightDealsCarousel.gold
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if featured { parts.append("\(DealPlacement.featuredLabel).") }
        parts.append("\(titleText) at \(item.venue_name)")
        let time = item.time_label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !time.isEmpty { parts.append(time) }
        if liveCount > 0 { parts.append("\(liveCount) here now") }
        if let distanceText { parts.append(distanceText) }
        return parts.joined(separator: ", ")
    }
}

private struct SoftPulse: ViewModifier {
    @State private var on = false

    func body(content: Content) -> some View {
        content
            .opacity(on ? 1 : 0.45)
            .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: on)
            .onAppear { self.on = true }
    }
}

struct PriorityDealDetailSheet: View {
    let item: CatalogListing
    @Environment(\.dismiss) private var dismiss

    private static let fullDayNames = [
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 6) {
                        ForEach(item.type_labels, id: \.self) { label in
                            Text(label)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.12))
                                .clipShape(Capsule())
                        }
                    }

                    if !item.title.isEmpty {
                        Text(item.title)
                            .font(.title2.bold())
                    }
                    Text(item.venue_name)
                        .font(.title3.weight(.semibold))
                    if !item.area.isEmpty {
                        Text(item.area)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    if !item.time_label.isEmpty || !item.days_of_week.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            if !item.days_of_week.isEmpty {
                                Text(dayNames(item.days_of_week))
                                    .font(.subheadline.weight(.medium))
                            }
                            if !item.time_label.isEmpty {
                                Text(item.time_label)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if !item.details.isEmpty {
                        Divider()
                        Text(item.details)
                            .font(.body)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(item.type_labels.contains(where: { $0.localizedCaseInsensitiveContains("event") }) ? "Bar Event" : "Bar Deal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func dayNames(_ days: [Int]) -> String {
        days.sorted().compactMap { d in
            (0 ..< Self.fullDayNames.count).contains(d) ? Self.fullDayNames[d] : nil
        }.joined(separator: ", ")
    }
}
