import SwiftUI
import CoreSpotlight
import WebKit

@main
struct FolioApp: App {
    @State private var app = AppModel.shared
    @Environment(\.scenePhase) private var phase

    init() {
        AppModel.shared.launch()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .onOpenURL { app.handle(url: $0) }
                .onContinueUserActivity("folio.reading") { app.continueReading($0) }
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String { app.open(id) }
                }
        }
        .onChange(of: phase) { _, new in
            switch new {
            case .active:
                SyncEngine.shared.start()
                Task { await SyncEngine.shared.syncNow() }
            case .background:
                Library.shared.saveNow()
                AudioPlayer.shared.save()
            default: break
            }
        }
    }
}

/// What's open, and the ways into it (taps, links, widgets, Siri, Handoff, files shared to Folio).
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    struct Opened: Identifiable, Equatable {
        let record: BookRecord
        let publication: Publication?
        var catchUp = false
        var id: String { record.id }
        static func == (a: Opened, b: Opened) -> Bool { a.id == b.id && a.catchUp == b.catchUp }
    }

    var reading: Opened?
    var listening: BookRecord?
    var showSettings = false
    /// Which cover the open book should grow out of.
    var zoomSource: String?
    var notice: String?

    @ObservationIgnored private var launched = false
    @ObservationIgnored private var warmWeb: WKWebView?

    func launch() {
        guard !launched else { return }
        launched = true
        if ProcessInfo.processInfo.arguments.contains("-FolioSelfTest") { SelfTest.prepare() }
        SyncEngine.shared.start()
        Spotlight.index(Library.shared.books)
        WidgetBridge.publish(library: Library.shared)
        // Start the web engine now so the first page appears instantly.
        DispatchQueue.main.async { [weak self] in
            let w = WKWebView(frame: .zero)
            w.loadHTMLString("<html></html>", baseURL: nil)
            self?.warmWeb = w
        }
    }

    func open(_ id: String, catchUp: Bool = false) {
        let library = Library.shared
        guard let record = library.book(id) else { notice = "That book isn't in your library any more."; return }
        guard library.isAvailable(id) else {
            notice = "“\(record.title)” is still arriving from your other device. Try again in a moment."
            Task { await SyncEngine.shared.syncNow() }
            return
        }
        if record.isAudio {
            reading = nil
            AudioPlayer.shared.load(record)
            library.markOpened(id)
            listening = record
            return
        }
        guard let publication = library.publication(id) else {
            notice = "Couldn't open “\(record.title)”. Try adding the file again."
            return
        }
        listening = nil
        if reading?.id == id && !catchUp { return }
        let next = Opened(record: record, publication: publication, catchUp: catchUp)
        if reading == nil {
            reading = next
        } else {
            // Close the open book first, then open the new one.
            reading = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { self.reading = next }
        }
    }

    func openCurrent(catchUp: Bool = false) {
        zoomSource = nil
        if let id = Library.shared.currentBook?.id ?? Library.shared.sortedBooks.first?.id { open(id, catchUp: catchUp) }
    }

    func handle(url: URL) {
        if url.isFileURL {
            Task {
                let added = await Library.shared.importFiles([url])
                if added.count == 1, let b = added.first { open(b.id) }
            }
            return
        }
        guard url.scheme == "folio" else { return }
        switch url.host() {
        case "open":
            let id = url.lastPathComponent
            if id.isEmpty || id == "/" { openCurrent() } else { open(id) }
        case "continue": openCurrent()
        case "catchup": openCurrent(catchUp: true)
        case "library": reading = nil; listening = nil
        default: break
        }
    }

    func continueReading(_ activity: NSUserActivity) {
        guard let id = activity.userInfo?["book"] as? String else { return }
        if let data = activity.userInfo?["locator"] as? Data, let locator = try? JSONDecoder().decode(Locator.self, from: data) {
            Library.shared.updateState(id) { $0.locator = locator }
        }
        open(id)
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("welcomed") private var welcomed = false

    var body: some View {
        @Bindable var app = app
        LibraryView()
            .sheet(isPresented: Binding(get: { !welcomed && !SelfTest.isRunning }, set: { if !$0 { welcomed = true } })) {
                WelcomeView { welcomed = true }
                    .interactiveDismissDisabled()
            }
            .alert("Folio", isPresented: Binding(get: { app.notice != nil }, set: { if !$0 { app.notice = nil } })) {
                Button("OK") { app.notice = nil }
            } message: {
                Text(app.notice ?? "")
            }
    }
}
