import SwiftUI

/// Device-only list of venues the user asked not to be counted at.
struct NotCountedPlacesView: View {
    @State private var rows: [String] = []
    @State private var pendingAllow: String?

    var body: some View {
        List {
            if rows.isEmpty {
                Text("You're counted everywhere.")
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(rows, id: \.self) { venue in
                    HStack(alignment: .center, spacing: 12) {
                        Text(venue)
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        Button("Count me again") {
                            pendingAllow = venue
                        }
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Places you're not counted")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .alert(
            "Count you here again?",
            isPresented: Binding(
                get: { pendingAllow != nil },
                set: { if !$0 { pendingAllow = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingAllow = nil }
            Button("Count me again") {
                if let venue = pendingAllow {
                    pendingAllow = nil
                    VenueLiveLocationEngine.shared.allowCounting(venue: venue)
                    reload()
                }
            }
        } message: {
            if let venue = pendingAllow {
                Text("Bar Fest can count you at \(venue) again.")
            }
        }
    }

    private func reload() {
        rows = VenueLiveLocationEngine.shared.neverCountList()
    }
}
