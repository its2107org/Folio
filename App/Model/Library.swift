import Foundation
import Observation
import UIKit

/// The books on this device and where you are in each. Saved locally and shared with your other devices.
@MainActor
@Observable
final class Library {
    static let shared = Library()

    struct Saved: Codable {
        var books: [BookRecord] = []
        var states: [String: ReadingState] = [:]
        var removed: [String: Date] = [:]
    }

    struct ImportProblem: Identifiable { let id = UUID(); let fileName: String; let message: String }

    private(set) var books: [BookRecord] = []
    private(set) var states: [String: ReadingState] = [:]
    /// Books deleted on any device, so they stay deleted everywhere.
    private(set) var removed: [String: Date] = [:]
    var importingCount = 0
    var importProblems: [ImportProblem] = []
    var lastImported: BookRecord?
    /// Books whose files are still arriving from another device.
    var downloading: Set<String> = []

    @ObservationIgnored private var publications: [String: Publication] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    @ObservationIgnored private var widgetTask: Task<Void, Never>?
    /// Started from a backup or rebuilt from the books: this device's own copy in the sync folder may be newer.
    @ObservationIgnored var recovered: Bool {
        get { UserDefaults.standard.bool(forKey: "libraryRecovered") }
        set { UserDefaults.standard.set(newValue, forKey: "libraryRecovered") }
    }
    /// Saves happen one at a time, off the screen-drawing thread.
    @ObservationIgnored private let writer = DispatchQueue(label: "folio.library.save", qos: .utility)

    private init() {
        if let saved = Self.load(Store.libraryURL) {
            apply(saved)
        } else if FileManager.default.fileExists(atPath: Store.libraryURL.path) {
            // Never start empty and save over a library we couldn't read: keep it aside, then recover.
            let aside = Store.root.appendingPathComponent("library-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: Store.libraryURL, to: aside)
            if let backup = Self.load(Store.libraryBackupURL) {
                apply(backup)
            } else {
                books = Self.recoverBooksFromDisk()
            }
            recovered = true
        } else if let backup = Self.load(Store.libraryBackupURL) {
            apply(backup)
            recovered = true
        }
    }

    private func apply(_ saved: Saved) {
        books = saved.books
        states = saved.states
        removed = saved.removed
    }

    private static func load(_ url: URL) -> Saved? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.folio.decode(Saved.self, from: data)
    }

    /// Every imported book keeps its own record next to its files, so the shelf can be rebuilt from them.
    private static func recoverBooksFromDisk() -> [BookRecord] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: Store.booksDir.path)) ?? []
        return ids.compactMap { Importer.loadRecord(id: $0) }
    }

    // MARK: - Reading

    var sortedBooks: [BookRecord] {
        books.sorted { ($0.lastOpenedAt ?? $0.addedAt) > ($1.lastOpenedAt ?? $1.addedAt) }
    }

    var currentBook: BookRecord? {
        books.filter { $0.lastOpenedAt != nil && $0.finishedAt == nil }.max { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) }
    }

    func book(_ id: String) -> BookRecord? { books.first { $0.id == id } }

    func state(_ id: String) -> ReadingState { states[id] ?? ReadingState() }

    func isAvailable(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: Store.bookDir(id).appendingPathComponent("record.json").path)
    }

    func publication(_ id: String) -> Publication? {
        if let p = publications[id] { return p }
        guard let data = try? Data(contentsOf: Store.manifestURL(id)), let p = try? JSONDecoder().decode(Publication.self, from: data) else { return nil }
        publications[id] = p
        return p
    }

    /// Your usual reading pace across all books, in words per minute.
    var overallWPM: Double {
        var words = 0.0, seconds = 0.0
        for s in states.values { words += s.paceWords; seconds += s.paceSeconds }
        guard seconds > 120 else { return Pace.defaultWPM }
        let w = words + Pace.priorWords, m = seconds / 60 + Pace.priorWords / Pace.defaultWPM
        return min(1000, max(80, w / m))
    }

    func wordsPerMinute(_ id: String) -> Double { Pace.wordsPerMinute(book: states[id], overall: overallWPM) }

    /// Time left in the book at your pace for it.
    func minutesLeft(_ id: String) -> Double? {
        guard let b = book(id) else { return nil }
        if b.isAudio, let d = b.duration {
            let t = state(id).locator.audioTime ?? 0
            return max(0, d - t) / 60 / AudioSettings.rate
        }
        guard b.totalWords > 0 else { return nil }
        let left = Double(b.totalWords) * (1 - state(id).progress)
        return left / wordsPerMinute(id)
    }

    // MARK: - Changing

    func importFiles(_ urls: [URL], removeSource: Bool = false, allowSameTitle: Bool = false, shownAs: String? = nil) async -> [BookRecord] {
        var added: [BookRecord] = []
        for url in urls {
            importingCount += 1
            defer { importingCount -= 1 }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let ids = Set(books.map(\.id))
            do {
                let record = try await Task.detached(priority: .userInitiated) {
                    try await Importer.importFile(at: url, existingIDs: ids)
                }.value
                if !allowSameTitle, !books.contains(where: { $0.id == record.id }), let twin = books.first(where: { $0.id != record.id && Self.sameBook($0, record) }) {
                    // The same book in another file (say, EPUB and Kindle copies): keep the one you have.
                    try? FileManager.default.removeItem(at: Store.bookDir(record.id))
                    importProblems.append(ImportProblem(fileName: shownAs ?? url.lastPathComponent, message: "“\(twin.title)” is already in your library."))
                    if removeSource { try? FileManager.default.removeItem(at: url) }
                    continue
                }
                add(record)
                added.append(record)
                if removeSource { try? FileManager.default.removeItem(at: url) }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "Couldn't open this file."
                importProblems.append(ImportProblem(fileName: shownAs ?? url.lastPathComponent, message: message))
                // Only ever a temporary copy, and it can be hundreds of megabytes.
                if removeSource { try? FileManager.default.removeItem(at: url) }
            }
        }
        if let last = added.last { lastImported = last }
        if !added.isEmpty {
            SyncEngine.shared.uploadBooks(added)
        }
        return added
    }

    /// Adds a folder: numbered audio files become one audiobook; whole books in it are added one by one.
    func importFolder(_ folder: URL) async -> [BookRecord] {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let name = folder.lastPathComponent
        importingCount += 1
        let result: Result<AudioJoiner.Found, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let found = AudioJoiner.look(in: folder)
                switch found {
                case .parts(let parts, let others):
                    others.forEach(Coordinated.fetch)
                    return .success(.parts([try await AudioJoiner.join(parts, folderName: name)], others: others))
                case .books(let files): files.forEach(Coordinated.fetch)
                case .nothing: break
                }
                return .success(found)
            } catch {
                return .failure(error)
            }
        }.value
        importingCount -= 1
        switch result {
        case .success(.parts(let joined, let others)):
            return await importFiles(joined, removeSource: true, shownAs: name) + importFiles(others)
        case .success(.books(let files)): return await importFiles(files)
        case .success(.nothing):
            importProblems.append(ImportProblem(fileName: name, message: "There are no books or audiobook files in this folder."))
        case .failure(let error):
            importProblems.append(ImportProblem(fileName: name, message: (error as? LocalizedError)?.errorDescription ?? "Couldn't open this folder."))
        }
        return []
    }

    static func sameBook(_ a: BookRecord, _ b: BookRecord) -> Bool {
        func norm(_ s: String) -> String {
            s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }
        return a.isAudio == b.isAudio && !norm(a.title).isEmpty && norm(a.title) == norm(b.title) && norm(a.author) == norm(b.author)
    }

    func add(_ record: BookRecord) {
        removed[record.id] = nil
        if let i = books.firstIndex(where: { $0.id == record.id }) {
            var r = record
            r.lastOpenedAt = books[i].lastOpenedAt
            r.finishedAt = books[i].finishedAt
            r.addedAt = min(books[i].addedAt, record.addedAt)
            books[i] = r
        } else {
            books.append(record)
        }
        publications[record.id] = nil
        scheduleSave()
        Spotlight.index([record])
    }

    func delete(_ id: String) {
        let record = book(id)
        books.removeAll { $0.id == id }
        states[id] = nil
        removed[id] = .now
        publications[id] = nil
        try? FileManager.default.removeItem(at: Store.bookDir(id))
        scheduleSave(sync: false)
        Spotlight.remove(id)
        // Tells the other devices first, then removes the shared file.
        if let record { SyncEngine.shared.bookDeleted(record) }
    }

    func markOpened(_ id: String) {
        guard let i = books.firstIndex(where: { $0.id == id }) else { return }
        books[i].lastOpenedAt = .now
        scheduleSave()
    }

    func setFinished(_ id: String, _ finished: Bool) {
        guard let i = books.firstIndex(where: { $0.id == id }) else { return }
        books[i].finishedAt = finished ? .now : nil
        scheduleSave()
    }

    /// Changes what's kept about reading a book. `newPlace`: you moved to a place here, so it counts as the latest
    /// one. Anything else (a highlight, reading pace) mustn't, or an old page would pull your other device back.
    /// `at`: when that was, if not now.
    func updateState(_ id: String, newPlace: Bool = true, at date: Date = .now, _ change: (inout ReadingState) -> Void) {
        var s = states[id] ?? ReadingState()
        change(&s)
        if newPlace {
            s.updatedAt = date
            s.lastReadAt = .now
            s.savedBy = SyncEngine.deviceID
            s.savedOn = UIDevice.current.model
        }
        states[id] = s
        scheduleSave()
    }

    /// The first page shown in a new book. Kept without a time, so it never counts as newer than real reading on
    /// another device.
    func rememberStart(_ id: String, locator: Locator) {
        var s = states[id] ?? ReadingState()
        guard s.updatedAt == .distantPast else { return }
        s.locator = locator
        states[id] = s
    }

    /// Takes in what another device knows, keeping whichever is newer.
    func merge(_ other: Saved) {
        var changed = false
        // A page just turned here counts before comparing places.
        let reader = ReaderModel.active
        reader?.flushState()
        for (id, date) in other.removed where (removed[id] ?? .distantPast) < date {
            if let b = book(id), b.addedAt > date { continue } // re-added since
            removed[id] = date
            if books.contains(where: { $0.id == id }) {
                books.removeAll { $0.id == id }
                states[id] = nil
                try? FileManager.default.removeItem(at: Store.bookDir(id))
            }
            changed = true
        }
        for record in other.books where removed[record.id] == nil || (removed[record.id]! < record.addedAt) {
            if let i = books.firstIndex(where: { $0.id == record.id }) {
                let mine = books[i]
                var merged = mine
                if let o = record.lastOpenedAt, o > (mine.lastOpenedAt ?? .distantPast) { merged.lastOpenedAt = o }
                // The latest add wins, so a re-add isn't undone by an older deletion seen through a third device.
                if record.addedAt > mine.addedAt { merged.addedAt = record.addedAt }
                if record.finishedAt != mine.finishedAt, let o = record.finishedAt, o > (mine.lastOpenedAt ?? .distantPast) { merged.finishedAt = o }
                if merged != mine { books[i] = merged; changed = true }
            } else {
                removed[record.id] = nil
                books.append(record)
                changed = true
            }
        }
        for (id, theirs) in other.states {
            var mine = states[id] ?? ReadingState()
            let before = mine
            let theirsIsNewer = theirs.updatedAt > mine.updatedAt
            if theirs.updatedAt > mine.updatedAt {
                mine.locator = theirs.locator
                mine.progress = theirs.progress
                mine.updatedAt = theirs.updatedAt
                mine.lastReadAt = theirs.lastReadAt
                mine.savedBy = theirs.savedBy
                mine.savedOn = theirs.savedOn
            }
            // Pace and time read: take the larger, so neither device's reading is lost.
            if theirs.paceSeconds > mine.paceSeconds { mine.paceSeconds = theirs.paceSeconds; mine.paceWords = theirs.paceWords }
            mine.totalSeconds = max(mine.totalSeconds, theirs.totalSeconds)
            // Highlights: union by id, newest edit wins.
            var byID = Dictionary(uniqueKeysWithValues: mine.highlights.map { ($0.id, $0) })
            for h in theirs.highlights {
                if let m = byID[h.id] { if h.deleted && !m.deleted { byID[h.id] = h } } else { byID[h.id] = h }
            }
            mine.highlights = byID.values.sorted { $0.createdAt < $1.createdAt }
            if mine != before { states[id] = mine; changed = true }
            if let reader, reader.bookID == id { reader.placeArrived(theirs, isNewer: theirsIsNewer) }
        }
        if changed { scheduleSave(sync: false) }
    }

    var snapshot: Saved { Saved(books: books, states: states, removed: removed) }

    func scheduleSave(sync: Bool = true) {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            self.saveNow(sync: sync)
        }
    }

    /// Save, and wait until it's really on disk. False if the write failed.
    func saveAndWait() async -> Bool {
        saveTask?.cancel(); saveTask = nil
        let saved = snapshot
        scheduleWidget()
        return await withCheckedContinuation { cont in
            writer.async { cont.resume(returning: Self.write(saved)) }
        }
    }

    func saveNow(sync: Bool = true) {
        let saved = snapshot
        writer.async { _ = Self.write(saved) }
        scheduleWidget()
        if sync { SyncEngine.shared.stateChanged() }
    }

    /// Runs on the writer queue.
    nonisolated private static func write(_ saved: Saved) -> Bool {
        guard let data = try? JSONEncoder.folio.encode(saved) else { return false }
        // Keep the last good copy before replacing it.
        if let previous = try? Data(contentsOf: Store.libraryURL),
           (try? JSONDecoder.folio.decode(Saved.self, from: previous)) != nil {
            try? previous.write(to: Store.libraryBackupURL, options: .atomic)
        }
        return (try? data.write(to: Store.libraryURL, options: .atomic)) != nil
    }

    /// Wait until page turning settles before telling the widgets (they're rationed by iOS).
    private func scheduleWidget() {
        widgetTask?.cancel()
        widgetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self else { return }
            self.widgetTask = nil
            WidgetBridge.publish(library: self)
        }
    }

    /// Run any waiting saves now (going to the background).
    func flush() {
        // Always save on the way out (an earlier write may have failed, for example with a full disk).
        saveTask?.cancel(); saveTask = nil
        saveNow()
        if widgetTask != nil { widgetTask?.cancel(); widgetTask = nil; WidgetBridge.publish(library: self) }
        writer.sync {}
    }
}

extension JSONEncoder {
    static let folio: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }()
}

extension JSONDecoder {
    static let folio: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }()
}
