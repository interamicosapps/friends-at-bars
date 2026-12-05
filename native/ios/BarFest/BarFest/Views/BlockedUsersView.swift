import SwiftUI

struct BlockedUsersView: View {
    @State private var rows: [ChatService.ChatBlockRow] = []
    @State private var error: String?
    @State private var busyId: UUID?
    @State private var pendingUnblock: ChatService.ChatBlockRow?
    @State private var isLoading = true

    var body: some View {
        List {
            if rows.isEmpty && error == nil {
                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .listRowBackground(Color.clear)
                } else {
                    Text("You haven't blocked anyone.")
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
            } else {
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Blocked \(shortDate(row.created_at))")
                                .font(.subheadline.weight(.semibold))
                            Text(sampleLabel(row.sample_text))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("Unblock") {
                            pendingUnblock = row
                        }
                        .disabled(busyId == row.block_id)
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Blocked users")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if let error {
                VStack {
                    Spacer()
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding()
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .alert(
            "Unblock this user?",
            isPresented: Binding(
                get: { pendingUnblock != nil },
                set: { if !$0 { pendingUnblock = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingUnblock = nil }
            Button("Unblock", role: .destructive) {
                if let row = pendingUnblock {
                    pendingUnblock = nil
                    Task { await unblock(row) }
                }
            }
        } message: {
            Text("Their posts and replies can show up in Chat again.")
        }
    }

    private func sampleLabel(_ text: String?) -> String {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { return "Blocked user" }
        return "“\(trimmed)”"
    }

    private func shortDate(_ iso: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: iso)
            ?? ISO8601DateFormatter().date(from: iso)
            ?? ISO8601DateFormatter().date(
                from: iso.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression)
            )
        guard let date else { return iso }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private func load() async {
        do {
            rows = try await ChatService.listMyBlocks()
            error = nil
        } catch {
            self.error = UserFacingError.message(for: error)
        }
        isLoading = false
    }

    private func unblock(_ row: ChatService.ChatBlockRow) async {
        busyId = row.block_id
        defer { busyId = nil }
        do {
            try await ChatService.unblock(blockId: row.block_id)
            rows.removeAll { $0.block_id == row.block_id }
            error = nil
        } catch {
            self.error = UserFacingError.message(for: error)
        }
    }
}
