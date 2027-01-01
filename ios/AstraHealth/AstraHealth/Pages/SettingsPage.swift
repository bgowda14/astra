import SwiftUI

/// Where photo estimates come from, and what the app does with your data.
struct SettingsPage: View {
    @Environment(\.dismiss) private var dismiss

    private enum Check: Equatable { case none, checking, works, failed(String) }

    @State private var typed = ""
    @State private var savedKey = Keychain.readKey()
    @State private var check = Check.none
    @State private var isRemoving = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.gap) {
                    keyCard
                    astraCard
                    GlassCard {
                        VStack(alignment: .leading, spacing: 8) {
                            SectionLabel(text: "Your data", symbol: "lock", tint: Theme.ink)
                            Text("Your diary, My Foods and goals are on this iPhone, and Astra keeps a copy on your "
                                 + "Linux laptop. When you snap a meal, the photo, your My Foods list and what you say about it "
                                 + (usesAstra ? "go through Astra to OpenAI" : "go to Anthropic")
                                 + " for the estimate. Neither the app nor Astra keeps the photo. When you talk "
                                 + "to Astra, your voice becomes text on this iPhone (or at Apple, if iOS can't do it here), and the text and your recent meals "
                                 + "go through Astra to OpenAI for the answer.")
                                .font(.astra(size: 14))
                        }
                    }
                }
                .padding(16)
            }
            .onBackdrop()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(Theme.rose)
        .alert("Remove the API key?", isPresented: $isRemoving) {
            Button("Remove", role: .destructive) {
                Keychain.deleteKey()
                savedKey = nil
                check = .none
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Syncer.configuredServer == nil ? "Photo estimates stop working until you add one again."
                 : "Photo estimates will use Astra's key instead.")
        }
    }

    private var astraCard: some View {
        let syncer = Syncer.shared
        return GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: "Astra", symbol: "arrow.triangle.2.circlepath", tint: Theme.ink)
                if syncer.server == nil {
                    Text("Not connected. Set Astra's address in Local.xcconfig and build again.").font(.astra(size: 14))
                } else {
                    if let problem = syncer.problem {
                        Text("\(problem) Your changes are safe here and will be sent later.").font(.astra(size: 14))
                    }
                    Text(syncer.lastSync.map { "Last synced at \($0.formatted(date: .omitted, time: .shortened))" }
                         ?? "Not synced since you opened the app")
                        .font(.astra(size: 14, weight: .medium))
                    Button(syncer.isSyncing ? "Syncing" : "Sync now") { syncer.syncNow() }
                        .font(.astra(size: 15, weight: .medium))
                        .frame(minHeight: 44)
                        .disabled(syncer.isSyncing)
                }
            }
        }
    }

    private var keyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "Photo estimates", symbol: "key", tint: Theme.ink)
            Text(savedKey.map { "Using your key, ending in \($0.suffix(4))" } ?? (usesAstra ? "Using Astra's key" : "No key yet"))
                .font(.astra(size: 18, weight: .medium))
            if usesAstra {
                Text("Nothing to set up. Keep Tailscale on and the Linux laptop running. To use Claude instead, "
                     + "add your own Anthropic API key.")
                    .font(.astra(size: 14))
            }
            HStack(spacing: 8) {
                SecureField(savedKey == nil ? "Paste an Anthropic key" : "Paste a new key", text: $typed)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.astra(size: 16))
                    .padding(.horizontal, 14).frame(height: 48)
                    .background(Theme.inset, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                PasteButton(payloadType: String.self) { strings in
                    let text = strings.first ?? ""
                    Task { @MainActor in typed = text }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.capsule)
            }
            status
            DropletButton(title: check == .checking ? "Checking" : "Save key", symbol: "checkmark", height: 50) { save() }
                .disabled(cleanKey.isEmpty || check == .checking)
                .opacity(cleanKey.isEmpty ? 0.5 : 1)
            HStack {
                Link("Get a key", destination: URL(string: "https://platform.claude.com/settings/keys")!)
                Spacer()
                if savedKey != nil { Button("Remove key") { isRemoving = true } }
            }
            .font(.astra(size: 15, weight: .medium))
            .frame(minHeight: 44)
        }
        .foregroundStyle(Theme.ink)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(.paper)
    }

    @ViewBuilder
    private var status: some View {
        switch check {
        case .none, .checking: EmptyView()
        case .works: Label("The key works", systemImage: "checkmark.circle.fill").font(.astra(size: 14)).foregroundStyle(Theme.sage)
        case .failed(let message): Text(message).font(.astra(size: 14)).foregroundStyle(Theme.alarm)
        }
    }

    private var usesAstra: Bool { savedKey == nil && Syncer.configuredServer != nil }

    private var cleanKey: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard Keychain.saveKey(cleanKey) else {
            check = .failed("The key couldn't be saved. Try again.")
            return
        }
        savedKey = Keychain.readKey()
        typed = ""
        check = .checking
        Task {
            do {
                try await ClaudeClient().checkKey()
                check = .works
            } catch {
                check = .failed("Saved, but not confirmed. \(error.localizedDescription)")
            }
        }
    }
}
