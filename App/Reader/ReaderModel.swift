import SwiftUI
import Observation

/// Everything the reading screen shows, shared between the page engine and the controls around it.
@MainActor
@Observable
final class ReaderModel {
    let bookID: String
    let record: BookRecord
    let publication: Publication
    let readingOrder: [Int]

    var settings: ReaderSettings {
        didSet {
            guard settings != oldValue else { return }
            ReaderSettings.saved = settings
            let layoutChanged = settings.layoutKey(width: 1, height: 1) != oldValue.layoutKey(width: 1, height: 1)
            var a = settings, b = oldValue
            a.warmth = 0; a.dim = 0; b.warmth = 0; b.dim = 0
            controller?.settingsChanged(layoutChanged: layoutChanged, restyle: a != b)
        }
    }
    /// Whether the phone is in Dark Mode (read from the system, not from the reading screen, which forces its own look).
    var isDark = UIScreen.main.traitCollection.userInterfaceStyle == .dark { didSet { if isDark != oldValue { controller?.settingsChanged(layoutChanged: false, restyle: true) } } }
    var theme: ReaderTheme { settings.theme(dark: isDark) }

    /// Days since you last read this book (0 if new), to offer a catch-up.
    let daysAway: Double
    var offerCatchUp = false
    var chromeVisible = false
    var chapter = 0
    var screen = 0
    var screens = 1
    var columns = 1
    var exactPages: [Int: Int] = [:]      // chapter -> screens, for the current layout
    var layoutKey = ""
    var paginationDone = false
    /// Chapters whose text still ran off the page after every fix (should always be empty).
    var overflowChapters: Set<Int> = []
    /// Chapters where the book's own styling had to be overridden.
    var fixedChapters: [Int: Int] = [:]
    var backLocation: Locator?
    /// Where you got to on another device, when this one had already moved on from an older place.
    var otherPlace: OtherPlace?
    var hasSelection = false

    // Sheets and pop-ups.
    var showAppearance = false
    var showContents = false
    var showSearch = false
    var showAsk = false
    var askContext: AskContext?
    var footnote: Footnote?

    struct OtherPlace: Equatable { let locator: Locator; let progress: Double; let device: String; let at: Date }

    struct Footnote: Identifiable { let id = UUID(); let text: String; let href: String? }

    weak var controller: ReaderController?

    @ObservationIgnored private var pageShownAt = Date()
    @ObservationIgnored private var lastPage: (chapter: Int, screen: Int)?
    @ObservationIgnored private var activity: NSUserActivity?
    /// The page on screen now, whether or not it's been saved.
    @ObservationIgnored private var shown: Locator?
    /// The layout the last page was measured in: a new text size or a turned iPad isn't a page turn.
    @ObservationIgnored private var shownLayout = ""
    /// Folio itself is moving to another device's place: that isn't reading here.
    /// (For a few seconds at most, in case the page there turns out to be the one already showing.)
    @ObservationIgnored private var followingUntil = Date.distantPast
    /// When the text was last laid out again: two changes in quick succession settle twice, and neither is a page turn.
    @ObservationIgnored private var relaidAt = Date.distantPast
    /// A place from another device that arrived before the first page was on screen.
    @ObservationIgnored private var earlyArrival: (state: ReadingState, isNewer: Bool)?
    /// The place this stretch of reading started from. Reading on another device after it was missed here.
    @ObservationIgnored private var startedFrom: Date

    /// The book that's open, for the built-in self-test.
    static weak var active: ReaderModel?

    init(record: BookRecord, publication: Publication) {
        self.record = record
        self.bookID = record.id
        self.publication = publication
        let linear = publication.spine.indices.filter { publication.spine[$0].linear }
        self.readingOrder = linear.isEmpty ? Array(publication.spine.indices) : linear
        self.settings = ReaderSettings.saved
        self.exactPages = [:]
        let st = Library.shared.state(record.id)
        self.startedFrom = st.updatedAt
        if let last = st.lastReadAt, st.progress > 0.02 {
            self.daysAway = Date().timeIntervalSince(last) / 86400
        } else {
            self.daysAway = 0
        }
    }

    var library: Library { Library.shared }
    var state: ReadingState { library.state(bookID) }

    // MARK: - Where we are

    var chapterTitle: String {
        publication.chapterTitle(for: chapter) ?? record.title
    }

    private var charsPerScreen: Double {
        let c = Double(publication.spine[safe: chapter]?.characters ?? 0)
        if screens > 0, c > 400 { return max(200, c / Double(screens)) }
        // Rough guess from the text size until a chapter has been laid out.
        return max(200, 1700 * pow(19 / settings.fontSize, 2) * Double(columns))
    }

    func screensFor(_ c: Int) -> Int {
        if let exact = exactPages[c] { return exact }
        if c == chapter { return screens }
        let chars = Double(publication.spine[safe: c]?.characters ?? 0)
        return max(1, Int((chars / charsPerScreen).rounded(.up)))
    }

    var pagesBefore: Int {
        readingOrder.filter { $0 < chapter }.reduce(0) { $0 + screensFor($1) } * columns
    }
    var currentPage: Int { pagesBefore + screen * columns + 1 }
    var totalPages: Int { readingOrder.reduce(0) { $0 + screensFor($1) } * columns }
    var pagesLeftInChapter: Int { max(0, screens - screen - 1) * columns }

    private var wordsBeforeChapter: Int {
        readingOrder.filter { $0 < chapter }.reduce(0) { $0 + (publication.spine[$1].words) }
    }

    var progress: Double {
        let total = Double(max(1, readingOrder.reduce(0) { $0 + publication.spine[$1].words }))
        let words = Double(publication.spine[safe: chapter]?.words ?? 0)
        let inChapter = screens > 1 ? Double(screen) / Double(screens) : 0
        return min(1, (Double(wordsBeforeChapter) + words * inChapter) / total)
    }

    var wpm: Double { library.wordsPerMinute(bookID) }

    var minutesLeftInChapter: Double {
        let words = Double(publication.spine[safe: chapter]?.words ?? 0)
        let left = screens > 0 ? words * Double(screens - screen) / Double(screens) : words
        return left / wpm
    }

    var minutesLeftInBook: Double {
        let total = Double(readingOrder.reduce(0) { $0 + publication.spine[$1].words })
        return total * (1 - progress) / wpm
    }

    // MARK: - Called by the page engine

    func pageSettled(chapter c: Int, screen s: Int, screens n: Int, anchor: String?) {
        let previous = lastPage
        // Only a real move is saved as reading. Opening a book, or laying it out again, would otherwise stamp an old
        // place as the newest and overwrite where you got to on another device.
        let moved = previous.map { $0.chapter != c || $0.screen != s } ?? false
        let turned = moved && shownLayout == layoutKey && Date() > followingUntil && Date().timeIntervalSince(relaidAt) > 1
        shownLayout = layoutKey
        if moved { followingUntil = .distantPast }
        chapter = c
        screen = s
        screens = n
        exactPages[c] = n

        // Learn reading pace from forward page turns made here.
        let now = Date()
        if turned, let previous, isNextPage(from: previous, to: (c, s)) {
            let words = (publication.spine[safe: previous.chapter]?.words ?? 0) / max(1, screensFor(previous.chapter))
            let seconds = now.timeIntervalSince(pageShownAt)
            pendingPace.append((words, seconds))
        }
        if previous == nil || previous!.chapter != c || previous!.screen != s { pageShownAt = now }
        lastPage = (c, s)

        let progression = n > 1 ? Double(s) / Double(n - 1) : 0
        let locator = Locator(chapter: c, progression: progression, anchor: anchor)
        let overall = progress
        shown = locator
        if let other = otherPlace, !isFar(other.locator, from: locator) { otherPlace = nil }
        // Saving to the library makes the whole library redraw, so it waits until page turning pauses:
        // a page turn never has to wait for it.
        if turned {
            pendingPosition = (locator, overall)
            flushTask?.cancel()
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                self?.flushState()
            }
        } else if previous == nil {
            library.rememberStart(bookID, locator: locator)
            if let early = earlyArrival {
                earlyArrival = nil
                Task { [weak self] in self?.placeArrived(early.state, isNewer: early.isNewer) }
            }
        }
        if overall > 0.985 && record.finishedAt == nil && c == readingOrder.last && s >= n - 1 {
            library.setFinished(bookID, true)
        }
        updateActivity(locator)
        AssistantNotes.shared.noteProgress(bookID: bookID, chapter: c)
    }

    private var pendingPace: [(words: Int, seconds: Double)] = []
    private var pendingPosition: (Locator, Double)?
    private var flushTask: Task<Void, Never>?

    /// Writes the reading position and pace to the library now.
    func flushState() {
        flushTask?.cancel()
        flushTask = nil
        guard pendingPosition != nil || !pendingPace.isEmpty else { return }
        let pace = pendingPace, position = pendingPosition
        pendingPace = []
        pendingPosition = nil
        // Picked up again after a break: anything read elsewhere since the last page here was missed.
        let last = state.updatedAt
        if Date().timeIntervalSince(last) > 600 { startedFrom = max(startedFrom, last) }
        library.updateState(bookID, newPlace: position != nil) { state in
            for p in pace { _ = Pace.record(words: p.words, seconds: p.seconds, into: &state) }
            if let position {
                state.locator = position.0
                state.progress = position.1
            }
        }
    }

    // MARK: - Reading on another device

    /// A place read on another device has arrived while this book is open here.
    func placeArrived(_ theirs: ReadingState, isNewer: Bool) {
        guard let shown else {
            if isNewer || earlyArrival == nil { earlyArrival = (theirs, isNewer) }
            return
        }
        // Known about from now on, even when it's the page already showing, so it's never offered later on.
        let far = isFar(theirs.locator, from: shown)
        if isNewer || (!far && theirs.savedBy != SyncEngine.deviceID) { startedFrom = max(startedFrom, theirs.updatedAt) }
        // Any earlier offer is out of date.
        if isNewer { otherPlace = nil }
        guard far else { return }
        if isNewer {
            // Read there after the last page turned here: go there, with a way back.
            follow(theirs.locator)
        } else if let by = theirs.savedBy, by != SyncEngine.deviceID, theirs.updatedAt > startedFrom {
            // A page was turned here before that place arrived. Don't pull the book away mid-page: offer it.
            startedFrom = theirs.updatedAt
            otherPlace = OtherPlace(locator: theirs.locator, progress: theirs.progress, device: theirs.savedOn ?? "other device", at: theirs.updatedAt)
        }
    }

    func follow(_ locator: Locator) {
        guard let controller, let shown, isFar(locator, from: shown) else { return }
        if backLocation == nil { backLocation = shown }
        otherPlace = nil
        followingUntil = Date().addingTimeInterval(5)
        controller.open(locator: locator)
    }

    func goToOtherPlace() {
        guard let place = otherPlace else { return }
        otherPlace = nil
        backLocation = shown
        flushState()
        // Your place now, but only just newer than the last page turned here: if the other device has read on since,
        // that still counts as later.
        library.updateState(bookID, at: state.updatedAt.addingTimeInterval(0.001)) {
            $0.locator = place.locator
            $0.progress = place.progress
        }
        followingUntil = Date().addingTimeInterval(5)
        controller?.open(locator: place.locator)
    }

    private func isFar(_ a: Locator, from b: Locator) -> Bool {
        a.chapter != b.chapter || abs(a.progression - b.progression) > 0.02
    }

    private func isNextPage(from a: (chapter: Int, screen: Int), to b: (chapter: Int, screen: Int)) -> Bool {
        if a.chapter == b.chapter { return b.screen == a.screen + 1 }
        guard let i = readingOrder.firstIndex(of: a.chapter), i + 1 < readingOrder.count else { return false }
        return readingOrder[i + 1] == b.chapter && b.screen == 0
    }

    func layoutChanged(key: String) {
        if key != layoutKey {
            if !layoutKey.isEmpty { relaidAt = Date() }
            layoutKey = key
            exactPages = Paginator.cached(bookID: bookID, key: key) ?? [:]
            paginationDone = exactPages.count >= readingOrder.count
        }
    }

    func paginated(chapter c: Int, screens n: Int, key: String) {
        guard key == layoutKey else { return }
        exactPages[c] = n
        paginationDone = readingOrder.allSatisfy { exactPages[$0] != nil }
    }

    func resetPace() {
        pageShownAt = Date()
    }

    // MARK: - Handoff between iPhone and iPad

    func updateActivity(_ locator: Locator) {
        if activity == nil {
            let a = NSUserActivity(activityType: "folio.reading")
            a.title = record.title
            a.isEligibleForHandoff = true
            a.isEligibleForSearch = false
            activity = a
            a.becomeCurrent()
        }
        if let data = try? JSONEncoder().encode(locator) {
            activity?.addUserInfoEntries(from: ["book": bookID, "locator": data])
            activity?.needsSave = true
        }
    }

    func endActivity() {
        flushState()
        activity?.invalidate()
        activity = nil
    }
}

/// What the book assistant was asked about.
struct AskContext: Identifiable, Equatable {
    let id = UUID()
    var term: String
    var before: String = ""
    var after: String = ""
    var mode: Mode

    enum Mode: Equatable { case recap, lookup, question }
}
