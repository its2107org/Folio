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
                Section("Reading") {
                    LabeledContent("Your usual pace", value: "\(Int(library.overallWPM.rounded())) words a minute")
                    Text("Time-left estimates learn from how fast you read each book, and update as you go.")
                        .font(.footnote).foregroundStyle(.secondary)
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
        } footer: {
            if !sync.status.isEmpty && sync.status != "Syncing…" {
                Text(sync.status)
            } else {
                Text("Pick the same iCloud Drive folder on each device (for example, make a folder called Folio). Books, your place, highlights and reading pace then stay the same on both. You can also drop book files into that folder from a Mac.")
            }
        }
    }

    private var assistantSection: some View {
        Section {
            Picker("Use", selection: $choice) {
                ForEach(AssistantChoice.allCases) { Text($0.label).tag($0) }
            }
            .onChange(of: choice) { _, new in AssistantSettings.choice = new }

            if hasKey {
                LabeledContent("Claude key", value: fromWineApp ? "From the wine app" : "Saved")
                Button("Remove key", role: .destructive) {
                    KeyStore.save(nil)
                    hasKey = KeyStore.hasKey
                }
            } else {
                SecureField("Paste a Claude key (optional)", text: $keyText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(saveKey)
                if !keyText.isEmpty { Button("Save key", action: saveKey) }
            }
            LabeledContent("On this device", value: LocalModel.isAvailable ? "Ready" : "Not available")
            Toggle("Prepare chapter notes as I read", isOn: $prepareNotes)
                .onChange(of: prepareNotes) { _, new in AssistantSettings.prepareNotes = new }
        } header: {
            Text("Book assistant")
        } footer: {
            Text(assistantFooter)
        }
    }

    private var assistantFooter: String {
        var s = "“Catch me up” and “Who is…?” only ever use the pages up to where you are, so nothing is spoiled. "
        if !LocalModel.isAvailable { s += LocalModel.unavailableReason + " " }
        s += "Chapter notes make catch-ups instant; they're made quietly as you finish each chapter."
        return s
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

struct WelcomeView: View {
    let done: () -> Void

    var body: some View {
        VStack(spacing: 30) {
            Spacer()
            VStack(spacing: 8) {
                Image(systemName: "book.pages").font(.system(size: 52, weight: .light)).foregroundStyle(.tint)
                Text("Folio").font(.custom("EBGaramond-Regular", size: 44))
            }
            VStack(alignment: .leading, spacing: 22) {
                item("books.vertical", "Any book", "EPUB, Kindle files and audiobooks.")
                item("moon", "Easy on the eyes", "Warm, dim and night themes, and fonts made for reading.")
                item("sparkles", "Catch up without spoilers", "Ask what's happened so far, or who someone is.")
                item("ipad.and.iphone", "On iPhone and iPad", "Pick up exactly where you left off.")
            }
            .padding(.horizontal, 32)
            Spacer()
            Button(action: done) { Text("Start reading").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }
                .buttonStyle(.glassProminent)
                .padding(.horizontal, 32)
                .padding(.bottom, 24)
        }
    }

    private func item(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tint).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
