import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sync = SyncEngine.shared
    @State private var library = Library.shared
    @State private var choosingFolder = false
    @State private var choice = AssistantSettings.choice
    @State private var prepareNotes = AssistantSettings.prepareNotes
    @State private var keyText = ""
    @State private var hasKey = KeyStore.hasKey
    @State private var fromWineApp = KeyStore.keyCameFromWineApp

    var body: some View {
        NavigationStack {
            Form {
                syncSection
                assistantSection
                gemmaSection
                Section("Reading") {
                    LabeledContent("Your usual pace", value: "\(Int(library.overallWPM.rounded())) words a minute")
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    NavigationLink("Font licences") { LicencesView() }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { Task { await sync.choose(folder: url) } }
            }
        }
    }

    private var syncSection: some View {
        Section {
            if sync.isOn {
                LabeledContent("Folder", value: sync.folderName ?? "")
                if let last = sync.lastSynced {
                    LabeledContent("Last synced") { Text(last, style: .relative) + Text(" ago") }
                }
                if !sync.otherDevices.isEmpty {
                    LabeledContent("Also on", value: sync.otherDevices.joined(separator: ", "))
                }
                Button("Sync now") { Task { await sync.syncNow() } }
                Button("Change folder") { choosingFolder = true }
                Button("Stop syncing", role: .destructive) { sync.turnOff() }
            } else {
                Button { choosingFolder = true } label: { Label("Choose a folder in iCloud Drive", systemImage: "icloud") }
            }
        } header: {
            Text("iPhone and iPad")
                // Said once: gone after Settings closes.
                .onDisappear { sync.notice = nil }
        } footer: {
            if let notice = sync.notice {
                Text(notice)
            } else if !sync.status.isEmpty && sync.status != "Syncing…" {
                Text(sync.status)
            } else {
                Text("Choose the same iCloud Drive folder on iPhone and iPad.")
            }
        }
    }

    private var assistantSection: some View {
        Section {
            Picker("Use", selection: $choice) {
                ForEach(AssistantChoice.allCases) { Text($0.label).tag($0) }
            }
            .onChange(of: choice) { _, new in
                AssistantSettings.choice = new
                // A background notes run that started under the old choice stops; the next one follows the new one.
                AssistantNotes.shared.stopBackground()
            }

            if hasKey {
                LabeledContent("Claude key", value: fromWineApp ? "From the wine app" : "Saved")
                Button("Remove key", role: .destructive) {
                    KeyStore.useWineAppKey = false
                    KeyStore.save(nil)
                    AssistantNotes.shared.stopBackground()
                    hasKey = KeyStore.hasKey
                    fromWineApp = false
                }
            } else {
                if KeyStore.wineAppHasKey {
                    Button("Use the wine app's Claude key") {
                        KeyStore.borrowWineAppKey()
                        hasKey = KeyStore.hasKey
                        fromWineApp = KeyStore.keyCameFromWineApp
                    }
                }
                SecureField("Paste a Claude key (optional)", text: $keyText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(saveKey)
                if !keyText.isEmpty { Button("Save key", action: saveKey) }
            }
            LabeledContent("Offline", value: LocalModel.isAvailable ? LocalModel.name : "Not available")
            Toggle("Prepare chapter notes with Claude as I read", isOn: $prepareNotes)
                .onChange(of: prepareNotes) { _, new in
                    AssistantSettings.prepareNotes = new
                    if !new { AssistantNotes.shared.stopBackground() }
                }
        } header: {
            Text("Book assistant")
        } footer: {
            Text(assistantFooter)
        }
    }

    @ViewBuilder private var gemmaSection: some View {
        if GemmaModel.deviceCanRun {
            GemmaSettings()
        }
    }

    private var assistantFooter: String {
        LocalModel.isAvailable || hasKey ? "Uses only the pages you've read." : LocalModel.unavailableReason
    }

    private func saveKey() {
        let k = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        KeyStore.save(k)
        keyText = ""
        hasKey = KeyStore.hasKey
        fromWineApp = false
    }
}

struct LicencesView: View {
    var body: some View {
        ScrollView {
            Text(text).font(.footnote).padding()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Font licences")
    }

    private var text: String {
        guard let url = Bundle.main.url(forResource: "FONT-LICENCES", withExtension: "txt"),
              let s = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return s
    }
}


/// Optional download of a stronger offline model. Apple's built-in model stays the default.
private struct GemmaSettings: View {
    @State private var gemma = GemmaModel.shared
    @State private var use = GemmaModel.shared.preferred

    var body: some View {
        Section {
            switch gemma.state {
            case .notDownloaded, .failed:
                Button("Download (5.2 GB)") { gemma.download() }
            case .downloading(let f):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: f)
                    Text("Downloading, \(Int(f * 100))%").font(.footnote).foregroundStyle(.secondary)
                }
                Button("Stop download", role: .cancel) { gemma.cancelDownload() }
            case .ready:
                Toggle("Use for offline answers", isOn: $use)
                    .onChange(of: use) { _, new in gemma.preferred = new }
                Button("Remove download", role: .destructive) { gemma.remove(); use = false }
            }
        } header: {
            Text("Better offline answers")
        } footer: {
            if case .failed(let why) = gemma.state { Text(why) }
            else { Text("Google's Gemma model gives more accurate answers than the built-in one when you have no signal. It stays on this device.") }
        }
    }
}
