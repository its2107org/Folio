import Foundation
import UIKit

/// A built-in check run on the test machine: adds real books, opens them, turns pages, changes the
/// text size and searches, then writes what happened to selftest.json. Screenshots are taken at each stage.
@MainActor
enum SelfTest {
    static var isRunning: Bool { ProcessInfo.processInfo.arguments.contains("-FolioSelfTest") }

    private static var report: [String: Any] = ["stage": "starting", "books": [[String: Any]](), "failures": [String]()]
    private static var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func prepare() {
        UserDefaults.standard.set(true, forKey: "welcomed")
        var s = ReaderSettings()
        s.autoNight = false
        ReaderSettings.saved = s
        Task { await run() }
    }

    /// For the swipe tests: opens the longest book at the start of its longest chapter.
    static func prepareUITest() {
        var s = ReaderSettings.saved
        s.autoNight = false
        s.pageTurn = ProcessInfo.processInfo.arguments.contains("-FolioCurl") ? .curl : .slide
        ReaderSettings.saved = s
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let library = Library.shared
            guard let book = library.books.filter({ !$0.isAudio && library.isAvailable($0.id) }).max(by: { $0.totalWords < $1.totalWords }),
                  let p = library.publication(book.id) else { return }
            let chapter = p.spine.indices.max { p.spine[$0].words < p.spine[$1].words } ?? 0
            library.updateState(book.id) { $0.locator = Locator(chapter: chapter, progression: 0, anchor: nil) }
            AppModel.shared.open(book.id)
        }
    }

    private static func fail(_ message: String) {
        var f = report["failures"] as? [String] ?? []
        f.append(message)
        report["failures"] = f
        write()
    }

    /// Marks a moment worth a screenshot. Waits for the screen to settle, then (when the CI script is watching)
    /// waits until it has taken the picture, so screenshots always match their names.
    private static func stage(_ name: String, hold seconds: Double = 3) async {
        if name != "starting" && name != "done" { try? await Task.sleep(for: .seconds(min(seconds, 1.2))) }
        report["stage"] = name
        write()
        guard name != "starting", name != "done" else { return }
        let ack = docs.appendingPathComponent("shot-ack.txt")
        let end = Date().addingTimeInterval(25)
        while Date() < end {
            if (try? String(contentsOf: ack, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == name { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    private static func write() {
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: docs.appendingPathComponent("selftest.json"), options: .atomic)
        }
    }

    private static func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return condition()
    }

    static func run() async {
        try? await Task.sleep(for: .seconds(2))
        let folder = docs.appendingPathComponent("SelfTest", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if files.isEmpty { fail("No test books found") }

        let library = Library.shared
        var books: [[String: Any]] = []
        var ebookIDs: [(String, String)] = []
        for file in files {
            let start = Date()
            let added = await library.importFiles([file], allowSameTitle: true)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            var entry: [String: Any] = ["file": file.lastPathComponent, "importMs": ms]
            guard let record = added.first else {
                let problem = library.importProblems.last?.message ?? "unknown"
                entry["error"] = problem
                // Files deliberately broken or locked should be refused politely, not crash.
                if !file.lastPathComponent.contains("expect-refuse") { fail("\(file.lastPathComponent) didn't import: \(problem)") }
                library.importProblems.removeAll()
                books.append(entry)
                continue
            }
            if file.lastPathComponent.contains("expect-refuse") { fail("\(file.lastPathComponent) should have been refused") }
            entry["title"] = record.title
            entry["author"] = record.author
            entry["format"] = record.format.rawValue
            entry["words"] = record.totalWords
            entry["hasCover"] = record.hasCover
            if record.isAudio {
                entry["duration"] = record.duration ?? 0
                if (record.duration ?? 0) < 1 { fail("\(file.lastPathComponent): audiobook has no length") }
            } else if let p = library.publication(record.id) {
                entry["chapters"] = p.spine.count
                entry["contents"] = p.toc.count
                let main = p.spine.firstIndex { $0.words > 200 } ?? 0
                entry["firstWords"] = String(Store.chapterText(record.id, main).prefix(160))
                if let html = try? String(contentsOf: Store.contentDir(record.id).appendingPathComponent(p.spine[main].href), encoding: .utf8) {
                    entry["firstHTML"] = String(html.prefix(700))
                }
                if let html = try? String(contentsOf: Store.contentDir(record.id).appendingPathComponent(p.spine[0].href), encoding: .utf8) {
                    entry["coverHTML"] = String(html.suffix(900))
                }
                entry["start"] = p.start ?? "none"
                if file.lastPathComponent.contains("tough"), p.start?.hasSuffix("ch1.xhtml") != true { fail("\(file.lastPathComponent): didn't find where the book begins (\(p.start ?? "none"))") }
                entry["spineSample"] = p.spine.prefix(4).map { "\($0.href) \($0.words)w" }
                if record.totalWords < 2000 { fail("\(file.lastPathComponent): only \(record.totalWords) words found") }
                if p.spine.count < 2 { fail("\(file.lastPathComponent): only \(p.spine.count) chapter") }
                if record.title.isEmpty || record.title.lowercased().hasPrefix("unknown") { fail("\(file.lastPathComponent): no title") }
                ebookIDs.append((record.id, file.lastPathComponent))
            } else {
                fail("\(file.lastPathComponent): imported but can't be read back")
            }
            books.append(entry)
            report["books"] = books
            write()
        }
        // Adding the same file again must not make a duplicate.
        if let first = files.first {
            let before = library.books.count
            _ = await library.importFiles([first])
            if library.books.count != before { fail("Adding a book twice made a duplicate") }
            if !library.importProblems.isEmpty { fail("Adding a book twice showed: \(library.importProblems.map(\.message))") }
            library.importProblems.removeAll()
            if !library.isAvailable(library.books.first { $0.title == library.books.first?.title }?.id ?? "") { fail("Adding a book twice lost its files") }
        }
        await stage("library")

        // Open each book, wait for exact page counts, turn pages.
        for (index, (id, name)) in ebookIDs.enumerated() {
            report["opening"] = name
            write()
            AppModel.shared.open(id)
            let opened = await waitFor(15) { ReaderModel.active?.bookID == id && ReaderModel.active?.controller != nil }
            guard opened, let model = ReaderModel.active else {
                let app = AppModel.shared
                fail("\(name): reader didn't open (notice: \(app.notice ?? "none"), reading: \(app.reading?.id ?? "nil"), active: \(ReaderModel.active?.bookID ?? "nil"), controller: \(ReaderModel.active?.controller != nil))")
                continue
            }
            let start = Date()
            let paged = await waitFor(120) { model.paginationDone }
            if !paged { fail("\(name): page count never finished") }
            var info = books.firstIndex { ($0["file"] as? String) == name }.map { books[$0] } ?? [:]
            info["pages"] = model.totalPages
            info["paginateMs"] = Int(Date().timeIntervalSince(start) * 1000)
            if model.totalPages < 20 { fail("\(name): only \(model.totalPages) pages") }
            if !model.overflowChapters.isEmpty { fail("\(name): text runs off the page in chapters \(model.overflowChapters.sorted())") }
            // A chapter that wasn't split into pages shows up as far too many words on one page.
            let crammed = model.readingOrder.filter { c in
                let words = model.publication.spine[safe: c]?.words ?? 0
                let n = model.exactPages[c] ?? 1
                return words > 120 && Double(words) / Double(n * max(1, model.columns)) > 900
            }
            if !crammed.isEmpty { fail("\(name): chapters \(crammed) weren't split into pages (too many words per page)") }
            info["restyledChapters"] = model.fixedChapters.map { "\($0.key):\($0.value)" }.sorted()
            // Every page of every chapter, measured: no text below the text area, above it, or across two pages.
            await everyPageCheck(model, name: name, info: &info, label: "pageCheck")
            if index == 0 {
                // And again at large text, in Night, the way many people read in bed.
                let size = model.settings.fontSize
                model.settings.fontSize = 24
                _ = await waitFor(60) { model.paginationDone }
                await everyPageCheck(model, name: name + " at 24 pt", info: &info, label: "pageCheck24")
                model.settings.fontSize = size
                _ = await waitFor(60) { model.paginationDone }
            }
            // Every chapter of the first book, for checking by eye.
            if index == 0 {
                for (k, c) in model.readingOrder.prefix(14).enumerated() {
                    model.controller?.goTo(chapter: c, target: .start)
                    try? await Task.sleep(for: .milliseconds(900))
                    if model.controller?.currentPaneOverflows == true { fail("\(name): chapter \(c) runs off the page") }
                    await stage("tour-\(k)", hold: 1.2)
                }
            }

            // Turn forward into the text, checking the page number moves.
            model.controller?.goTo(chapter: model.readingOrder[min(model.readingOrder.count - 1, model.readingOrder.count / 3)], target: .start)
            try? await Task.sleep(for: .seconds(1.5))
            let pageBefore = model.currentPage
            for _ in 0..<3 {
                model.controller?.turn(1)
                try? await Task.sleep(for: .milliseconds(700))
            }
            if model.currentPage <= pageBefore { fail("\(name): turning pages didn't move forward (\(pageBefore) → \(model.currentPage))") }
            info["pageAfterTurns"] = model.currentPage
            let hy = model.controller?.currentPaneHyphenation ?? ""
            info["hyphenation"] = hy
            if model.settings.hyphenate && hy == "no" { fail("\(name): long words aren't being hyphenated") }
            if index == 0 { await stage("reader") } else { await stage("reader-\(index)", hold: 2) }

            if index == 0 {
                await textSizeCheck(model, name: name, info: &info)
                await screensCheck(model, id: id, name: name)
                await otherDeviceCheck(model, id: id, name: name)
            }
            if let i = books.firstIndex(where: { ($0["file"] as? String) == name }) { books[i] = info }
            report["books"] = books
            write()
            AppModel.shared.reading = nil
            try? await Task.sleep(for: .seconds(1.2))
        }

        // The audiobook player, for checking by eye.
        if let audio = library.books.first(where: { $0.isAudio && library.isAvailable($0.id) }) {
            AppModel.shared.open(audio.id)
            try? await Task.sleep(for: .seconds(2))
            await stage("audiobook", hold: 2)
            AudioPlayer.shared.pause()
            AppModel.shared.listening = nil
            try? await Task.sleep(for: .seconds(1.2))
        }

        await audioChecks()

        // Search across a whole book.
        if let (id, name) = ebookIDs.first, let p = library.publication(id) {
            let hits = BookSearch.search(bookID: id, publication: p, query: "the", limit: 400)
            report["searchHits"] = hits.count
            if hits.count < 50 { fail("\(name): search for “the” found only \(hits.count)") }
        }

        // Widgets got something to show.
        if WidgetBridge.last?.current == nil && WidgetSnapshot.load()?.current == nil { fail("Widget data wasn't saved") }

        let failures = report["failures"] as? [String] ?? []
        report["passed"] = failures.isEmpty
        await stage("done", hold: 0)
    }

    /// Reading the same book on another device while it's open here.
    private static func otherDeviceCheck(_ model: ReaderModel, id: String, name: String) async {
        let library = Library.shared
        guard model.readingOrder.count > 4 else { return }
        model.backLocation = nil
        func elsewhere(_ chapter: Int, at date: Date) -> Library.Saved {
            var state = ReadingState()
            state.locator = Locator(chapter: chapter)
            state.updatedAt = date
            state.savedBy = "another-device"
            state.savedOn = "iPad"
            return Library.Saved(states: [id: state])
        }
        let here = model.chapter
        let there = model.readingOrder.last { $0 != here } ?? 0
        model.flushState()
        let later = Date()
        library.merge(elsewhere(there, at: later))
        if !(await waitFor(10) { model.chapter == there }) { fail("\(name): didn't follow the place read on another device") }
        try? await Task.sleep(for: .seconds(2.5))
        if abs(library.state(id).updatedAt.timeIntervalSince(later)) > 0.01 { fail("\(name): following another device was saved as reading here") }
        if model.backLocation == nil { fail("\(name): no way back after following another device") }
        model.controller?.goBack()
        _ = await waitFor(10) { model.chapter == here }
        // A page turned here just before the other place arrives: both are kept.
        let between = Date()
        try? await Task.sleep(for: .milliseconds(300))
        model.controller?.goTo(chapter: model.readingOrder.first { $0 != here && $0 != there } ?? here, target: .start)
        try? await Task.sleep(for: .seconds(2.5))
        let mine = model.chapter
        library.merge(elsewhere(there, at: between))
        if model.chapter != mine || library.state(id).locator.chapter != mine { fail("\(name): an older place moved the open book") }
        if model.otherPlace?.locator.chapter != there { fail("\(name): the other device's place wasn't offered") }
        await stage("reader-other-place", hold: 2)
        model.goToOtherPlace()
        if !(await waitFor(10) { model.chapter == there }) { fail("\(name): couldn't go to the other device's place") }
        try? await Task.sleep(for: .seconds(2))
        if library.state(id).locator.chapter != there { fail("\(name): going to the other device's place wasn't kept") }
        // A highlight isn't a page turn: the place keeps its time, so it can't pull the other device back.
        let placed = library.state(id).updatedAt
        library.updateState(id, newPlace: false) { $0.highlights.append(Highlight(chapter: there, start: "0", end: "0", text: "test")) }
        if library.state(id).updatedAt != placed { fail("\(name): a highlight counted as a new place") }
        library.updateState(id, newPlace: false) { $0.highlights.removeAll { $0.text == "test" } }
        model.backLocation = nil
    }

    /// Joining a folder of numbered files, and the short rewind after a pause.
    private static func audioChecks() async {
        if AudioPlayer.rewind(afterPause: 5) != 0 || AudioPlayer.rewind(afterPause: 60) != 3 || AudioPlayer.rewind(afterPause: 86_400) != 20 {
            fail("Audiobook rewind after a pause is wrong")
        }
        let folder = docs.appendingPathComponent("SelfTestFolder", isDirectory: true)
        let parts = AudioJoiner.look(in: folder)
        guard case .parts(let files, let others) = parts, files.count == 3, others.isEmpty else { fail("Test folder of audio files not found or misread: \(parts)"); return }
        if files.map(\.lastPathComponent) != ["part 1.mp3", "part 2.mp3", "part 10.mp3"] { fail("Audio files joined in the wrong order: \(files.map(\.lastPathComponent))") }
        let added = await Library.shared.importFolder(folder)
        guard let book = added.first, let manifest = AudioImporter.loadManifest(book.id) else {
            fail("A folder of audio files didn't become a book: \(Library.shared.importProblems.map(\.message))")
            return
        }
        report["joined"] = ["title": book.title, "duration": manifest.duration, "chapters": manifest.chapters.map { "\($0.title) @\($0.start)" }]
        if manifest.chapters.count != 3 { fail("Joined audiobook has \(manifest.chapters.count) chapters, not 3") }
        if !(zip(manifest.chapters, manifest.chapters.dropFirst()).allSatisfy { $1.start > $0.start + 1 }) { fail("Joined chapters aren't in order") }
        // It really plays, from the last chapter.
        let player = AudioPlayer.shared
        player.load(book)
        player.goToChapter(2)
        let from = player.time
        player.play()
        if !(await waitFor(10) { player.time > from + 1 }) { fail("Joined audiobook didn't play") }
        player.pause()
        player.stop()
    }

    private static func everyPageCheck(_ model: ReaderModel, name: String, info: inout [String: Any], label: String) async {
        var bad = 0, lines = 0, pages = 0
        var samples: [String] = []
        for c in model.readingOrder {
            model.controller?.goTo(chapter: c, target: .start)
            _ = await waitFor(8) { model.controller?.currentPane.chapter == c && model.controller?.currentPane.isReady == true }
            try? await Task.sleep(for: .milliseconds(250))
            guard let pane = model.controller?.currentPane,
                  let r = await pane.js("return window.folio.layoutProblems();") as? [String: Any] else { continue }
            let b = (r["bad"] as? Int) ?? 0
            bad += b
            lines += (r["lines"] as? Int) ?? 0
            pages += (r["screens"] as? Int) ?? 0
            if b > 0, samples.count < 6 {
                if samples.count < 2, let d = await pane.js("return window.folio.diag();") as? String { samples.append("diag \(c): " + d) }
                samples.append("chapter \(c) (\(model.publication.chapterTitle(for: c) ?? "")): \(b) bad lines, e.g. \((r["samples"] as? [String])?.first ?? "")")
            }
        }
        info[label] = "\(pages) pages, \(lines) lines checked, \(bad) bad"
        if bad > 0 { fail("\(name): \(bad) lines of text sit outside their page. " + samples.joined(separator: " | ")) }
    }

    private static func textSizeCheck(_ model: ReaderModel, name: String, info: inout [String: Any]) async {
        let small = model.totalPages
        let progressBefore = model.progress
        let keyBefore = model.layoutKey
        let sizeBefore = model.settings.fontSize
        model.settings.fontSize = 26
        _ = await waitFor(10) { model.layoutKey != keyBefore }
        let paged = await waitFor(120) { model.paginationDone }
        let large = model.totalPages
        info["pagesAt26"] = large
        if !paged { fail("\(name): page count at bigger text never finished") }
        if Double(large) < Double(small) * 1.3 { fail("\(name): bigger text should mean more pages (\(small) → \(large))") }
        if abs(model.progress - progressBefore) > 0.03 { fail("\(name): changing text size lost your place (\(progressBefore) → \(model.progress))") }
        await stage("reader-large", hold: 2)
        model.settings.fontSize = sizeBefore
        _ = await waitFor(60) { model.paginationDone }
        if model.totalPages != small { fail("\(name): going back to normal size gave \(model.totalPages) pages, not \(small)") }
    }

    private static func screensCheck(_ model: ReaderModel, id: String, name: String) async {
        model.settings.themeID = "sepia"
        await stage("reader-sepia", hold: 2)
        model.settings.themeID = "night"
        await stage("reader-night", hold: 2)
        if let c = model.controller, let next = model.readingOrder.first(where: { $0 > c.currentPane.chapter }) {
            c.goTo(chapter: next, target: .start, rememberBack: true)
            _ = await waitFor(8) { model.controller?.currentPane.chapter == next && model.controller?.currentPane.isReady == true }
            await stage("reader-back", hold: 2)
            model.controller?.goBack()
            _ = await waitFor(8) { model.backLocation == nil }
            try? await Task.sleep(for: .seconds(1))
        }
        model.settings.themeID = "paper"
        model.chromeVisible = true
        await stage("reader-controls", hold: 2)
        model.showAppearance = true
        await stage("reader-appearance", hold: 3)
        model.showAppearance = false
        try? await Task.sleep(for: .seconds(1))
        model.showContents = true
        await stage("reader-contents", hold: 3)
        model.showContents = false
        model.chromeVisible = false
        try? await Task.sleep(for: .seconds(1))
        model.askContext = AskContext(term: "", mode: .recap)
        model.showAsk = true
        await stage("reader-ask", hold: 6)
        model.showAsk = false
        try? await Task.sleep(for: .seconds(1))
    }
}
