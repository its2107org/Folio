import SwiftUI
import CoreSpotlight
import WebKit

@main
struct FolioApp: App {
    @State private var app = AppModel.shared
    @Environment(\.scenePhase) private var phase

    init() {
        _ = NetworkWatch.shared
        _ = GemmaModel.shared // so the offline model lets go of memory on warnings and in the background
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
                AudioPlayer.shared.save()
                Library.shared.flush()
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

    var reading: Opened? {
        didSet { if reading == nil, oldValue != nil { closedAt = Date() } }
    }
    /// When the last book closed: a new full-screen book can't appear while the old one is still sliding away.
    @ObservationIgnored private var closedAt = Date.distantPast
    var listening: BookRecord? {
        didSet { if listening == nil, oldValue != nil { closedAt = Date() } }
    }
    /// The one book waiting to open once the last one has gone (newest wins).
    @ObservationIgnored private var pendingOpen: UUID?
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
        if AITest.isRunning { AITest.prepare() }
        if ProcessInfo.processInfo.arguments.contains("-FolioUITest") { SelfTest.prepareUITest() }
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
        // Whatever was waiting to open is replaced by this.
        pendingOpen = nil
        let library = Library.shared
        guard let record = library.book(id) else { notice = "That book isn't in your library any more."; return }
        guard library.isAvailable(id) else {
            notice = "“\(record.title)” is still arriving from your other device. Try again in a moment."
            Task { await SyncEngine.shared.syncNow() }
            return
        }
        if record.isAudio {
            if reading != nil { reading = nil }
            if listening?.id == record.id { return }
            if listening != nil { listening = nil }
            let show = {
                AudioPlayer.shared.load(record)
                Library.shared.markOpened(record.id)
                self.listening = record
            }
            // Same wait as for books: a screen still sliding away would swallow the player.
            let wait = 0.6 - Date().timeIntervalSince(closedAt)
            guard wait > 0 else { show(); return }
            let token = UUID()
            pendingOpen = token
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                guard self.pendingOpen == token else { return }
                self.pendingOpen = nil
                guard self.reading == nil, self.listening == nil, Library.shared.book(record.id) != nil else { return }
                show()
            }
            return
        }
        guard let publication = library.publication(id) else {
            notice = "Couldn't open “\(record.title)”. Try adding the file again."
            return
        }
        listening = nil
        if reading?.id == id && !catchUp { return }
        let next = Opened(record: record, publication: publication, catchUp: catchUp)
        // Close the open book first, then open the new one.
        if reading != nil { reading = nil }
        // A book that closed a moment ago may still be animating away; SwiftUI drops a new one shown on top of that.
        let wait = 0.6 - Date().timeIntervalSince(closedAt)
        guard wait > 0 else { pendingOpen = nil; reading = next; return }
        let token = UUID()
        pendingOpen = token
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            guard self.pendingOpen == token else { return }
            self.pendingOpen = nil
            guard self.reading == nil, self.listening == nil, Library.shared.book(next.id) != nil else { return }
            self.reading = next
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
        case "library": pendingOpen = nil; reading = nil; listening = nil
        default: break
        }
    }

    func continueReading(_ activity: NSUserActivity) {
        guard let id = activity.userInfo?["book"] as? String else { return }
        if let data = activity.userInfo?["locator"] as? Data, let locator = try? JSONDecoder().decode(Locator.self, from: data) {
            Library.shared.updateState(id) { $0.locator = locator }
            // Already open here: go to the page that was handed over.
            if let reader = ReaderModel.active, reader.bookID == id { reader.follow(locator) }
        }
        open(id)
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        LibraryView()
            .alert("Folio", isPresented: Binding(get: { app.notice != nil }, set: { if !$0 { app.notice = nil } })) {
                Button("OK") { app.notice = nil }
            } message: {
                Text(app.notice ?? "")
            }
    }
}
