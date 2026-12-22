import Foundation
import Observation

enum AssistantChoice: String, CaseIterable, Identifiable {
    case automatic, claude, onDevice
    var id: String { rawValue }
    var label: String {
        switch self {
        case .automatic: "Best available"
        case .claude: "Claude"
        case .onDevice: "On this device"
        }
    }
}

enum AssistantSettings {
    static var choice: AssistantChoice {
        get { AssistantChoice(rawValue: UserDefaults.standard.string(forKey: "assistantChoice") ?? "") ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "assistantChoice") }
    }
    /// Keep short notes on each chapter as you finish it, so catch-ups are instant.
    static var prepareNotes: Bool {
        get { UserDefaults.standard.object(forKey: "prepareNotes") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "prepareNotes") }
    }
}

enum AssistantEngine: String, Codable {
    case claude, local

    static func current() throws -> AssistantEngine {
        switch AssistantSettings.choice {
        case .claude:
            guard KeyStore.hasKey else { throw AssistantError.noKey }
            // No signal (a plane, the subway): the built-in model answers instead of an error.
            if !NetworkWatch.shared.online, LocalModel.isAvailable { return .local }
            return .claude
        case .onDevice:
            guard LocalModel.isAvailable else { throw AssistantError.unavailable(LocalModel.unavailableReason) }
            return .local
        case .automatic:
            if KeyStore.hasKey, NetworkWatch.shared.online || !LocalModel.isAvailable { return .claude }
            if LocalModel.isAvailable { return .local }
            throw AssistantError.noKey
        }
    }

    var label: String { self == .claude ? "Claude" : "the built-in model" }
}

/// What the assistant is allowed to see: only the book up to where you are.
struct ReadingPoint {
    let bookID: String
    let title: String
    let author: String
    let publication: Publication
    let readingOrder: [Int]
    let chapter: Int
    let fractionThroughChapter: Double

    var chaptersBefore: [Int] { readingOrder.filter { $0 < chapter } }

    /// The current chapter's text up to the end of the page you're on.
    var currentChapterSoFar: String {
        let text = Store.chapterText(bookID, chapter)
        let cut = Int(Double(text.count) * min(1, max(0, fractionThroughChapter)))
        return String(text.prefix(cut))
    }

    var bookLine: String { author.isEmpty ? "“\(title)”" : "“\(title)” by \(author)" }

    /// Separate stories or essays: "so far" then means only the piece you're in, never the ones before it.
    var isCollection: Bool { Collections.scope(bookID: bookID, publication) == .story }
    var pieceTitle: String { publication.chapterTitle(for: chapter) ?? "" }
    /// The earlier chapters that belong to what you're reading now.
    var earlierChapters: [Int] { isCollection ? [] : chaptersBefore }
    /// How the prompt names what's being read.
    var workLine: String {
        isCollection && !pieceTitle.isEmpty ? "“\(pieceTitle)”, one of the separate pieces in \(bookLine). Treat it on its own: ignore every other piece in the book" : bookLine
    }
}

enum Collections {
    enum Scope: String { case book, story }

    /// What "so far" covers for this book: your choice if you've made one, otherwise Folio's guess.
    static func scope(bookID: String, _ p: Publication) -> Scope {
        if let raw = UserDefaults.standard.string(forKey: "scope." + bookID), let s = Scope(rawValue: raw) { return s }
        return isCollection(p) ? .story : .book
    }

    static func setScope(_ s: Scope, bookID: String) {
        UserDefaults.standard.set(s.rawValue, forKey: "scope." + bookID)
    }

    /// Story and essay collections, anthologies: from the title or a clear statement in the description.
    /// Just mentioning "stories" (often in the author's biography) isn't enough.
    static func isCollection(_ p: Publication) -> Bool {
        let title = p.title.lowercased()
        let about = (p.summary ?? "").lowercased()
        let titleWords = ["stories", "essays", "tales", "collected", "anthology", "short fiction", "novellas", "relatos", "cuentos", "nouvelles"]
        let titleHit = titleWords.contains { w in
            title.range(of: "\\b\(w)\\b", options: .regularExpression) != nil
        }
        if titleHit && title.range(of: #"\bnovel\b"#, options: .regularExpression) == nil { return true }
        let phrases = [#"\b(a|this|the|new|first|latest|brilliant|stunning|remarkable)( \w+){0,2} (collection|anthology|book) of (\w+ ){0,2}(stories|essays|novellas|short fiction|tales)\b"#,
                       #"\b(these|eight|nine|ten|eleven|twelve|seven|six|five|\d+) (\w+ ){0,2}(stories|essays|novellas|tales)\b"#,
                       #"\bshort story collection\b"#, #"\bstory collection\b"#, #"\bessay collection\b"#,
                       #"\b(colecci[oó]n|antolog[ií]a|libro|volumen) de (\w+ ){0,2}(relatos|cuentos|ensayos)\b"#,
                       #"\b(estos|estas|seis|siete|ocho|nueve|diez|once|doce|\d+) (\w+ ){0,2}(relatos|cuentos|ensayos)\b"#]
        // A clear statement that it's a collection wins (an author bio can mention their "debut novel").
        return phrases.contains { about.range(of: $0, options: .regularExpression) != nil }
    }
}

// MARK: - Chapter notes (cached summaries)

@MainActor
final class AssistantNotes {
    static let shared = AssistantNotes()

    private struct File: Codable {
        var chapters: [String: String] = [:]
        /// Set once notes cut short by earlier versions have been cleared out.
        var checked: Bool?
    }
    private var cache: [String: File] = [:]
    private var lastChapter: [String: Int] = [:]
    /// Chapters whose notes couldn't be finished: not tried again in the background until the app restarts.
    private var unfinished: Set<String> = []
    private var background: Task<Void, Never>?

    func note(_ bookID: String, _ chapter: Int) -> String? { load(bookID).chapters[String(chapter)] }

    /// Notes on the current chapter up to where you are, made by the built-in model a piece at a time.
    /// Finished pieces are kept, so asking again later in the chapter only reads the new pages.
    func notesSoFar(_ point: ReadingPoint, progress: @escaping (Int, Int) -> Void) async throws -> String {
        let pieces = Self.chunks(point.currentChapterSoFar, size: LocalModel.chunkCharacters)
        guard !pieces.isEmpty else { return "" }
        let instructions = "You keep concise notes on a book for its reader. Plain prose, no headings, no preamble. Only what the passage says; never invent anything."
        var notes: [String] = []
        for (i, piece) in pieces.enumerated() {
            try Task.checkCancellation()
            progress(i, pieces.count)
            let key = "\(point.chapter)#\(i)"
            let complete = i < pieces.count - 1
            if complete, let n = load(point.bookID).chapters[key] { notes.append(n); continue }
            let n = try await LocalModel.complete(instructions: instructions, prompt: """
            Passage \(i + 1) of \(point.workLine):

            \(piece)

            In 2 to 4 sentences, note what happens here and who is involved, by name. Only what this passage says.
            """)
            if complete { var f = load(point.bookID); f.chapters[key] = n; cache[point.bookID] = f; if let d = try? JSONEncoder().encode(f) { try? d.write(to: Store.notesURL(point.bookID)) } }
            notes.append(n)
        }
        progress(pieces.count, pieces.count)
        return try await Self.combine(notes, book: point.workLine, instructions: instructions)
    }

    /// Notes end with a full stop or similar ("—" marks a page with nothing to note).
    nonisolated static func looksFinished(_ note: String) -> Bool {
        guard let last = note.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return ".!?…—\"'”’)*»》]_。！？」』）】".contains(last)
    }

    private func load(_ id: String) -> File {
        if let f = cache[id] { return f }
        var f = (try? Data(contentsOf: Store.notesURL(id))).flatMap { try? JSONDecoder().decode(File.self, from: $0) } ?? File()
        if f.checked != true {
            // Earlier versions could keep a blank note or half of one: those are made again when next needed.
            f.chapters = f.chapters.filter { Self.looksFinished($0.value) }
            f.checked = true
        }
        cache[id] = f
        return f
    }

    private func store(_ id: String, _ chapter: Int, _ text: String) {
        var f = load(id)
        f.chapters[String(chapter)] = text
        cache[id] = f
        if let d = try? JSONEncoder().encode(f) { try? d.write(to: Store.notesURL(id)) }
    }

    private var backgroundID = 0

    /// Stop preparing notes in the background (the setting was switched off).
    func stopBackground() {
        background?.cancel()
        background = nil
        backgroundID += 1
    }

    /// When you move on to a new chapter, quietly make notes on the ones you've finished.
    func noteProgress(bookID: String, chapter: Int) {
        defer { lastChapter[bookID] = chapter }
        guard let previous = lastChapter[bookID], chapter > previous, AssistantSettings.prepareNotes,
              let engine = try? AssistantEngine.current(), engine == .claude,
              let record = Library.shared.book(bookID), let pub = Library.shared.publication(bookID) else { return }
        let order = pub.spine.indices.filter { pub.spine[$0].linear }
        let finished = order.filter { $0 < chapter && note(bookID, $0) == nil && !unfinished.contains("\(bookID)#\($0)") }.suffix(40)
        guard !finished.isEmpty, background == nil else { return }
        backgroundID += 1
        let id = backgroundID
        background = Task { [weak self] in
            // (stopBackground() cancels this when the setting is switched off)
            try? await self?.ensure(bookID: bookID, title: record.title, author: record.author, chapters: Array(finished), engine: engine, background: true) { _, _ in }
            if self?.backgroundID == id { self?.background = nil }
        }
    }

    /// Makes sure every listed chapter has notes, reporting progress as it goes.
    func ensure(bookID: String, title: String, author: String, chapters: [Int], engine: AssistantEngine, background: Bool = false,
                progress: @escaping (Int, Int) -> Void) async throws {
        // (Claude couldn't finish some earlier: not tried again, at a cost each time, until the app restarts.)
        let missing = chapters.filter { note(bookID, $0) == nil && !(engine == .claude && unfinished.contains("\(bookID)#\($0)")) }
        guard !missing.isEmpty else { return }
        var done = 0
        progress(0, missing.count)
        let book = author.isEmpty ? "“\(title)”" : "“\(title)” by \(author)"
        if engine == .claude {
            // A few at a time; small fast model, so a whole novel takes well under a minute.
            var index = 0
            while index < missing.count {
                try Task.checkCancellation()
                // In the background, stop if notes were switched off or Claude is no longer the choice.
                if background, !AssistantSettings.prepareNotes || (try? AssistantEngine.current()) != .claude { return }
                let batch = Array(missing[index..<min(missing.count, index + 5)])
                index += batch.count
                try await withThrowingTaskGroup(of: (Int, String?).self) { group in
                    for c in batch {
                        let text = Store.chapterText(bookID, c)
                        group.addTask {
                            // One chapter that can't be finished is skipped, not allowed to stop all the others.
                            do { return (c, try await Self.summarise(text: text, book: book, engine: .claude)) }
                            catch AssistantError.unfinished { return (c, nil) }
                            catch AssistantError.declined { return (c, nil) }
                        }
                    }
                    for try await (c, summary) in group {
                        if let summary { self.store(bookID, c, summary) } else { self.unfinished.insert("\(bookID)#\(c)") }
                        done += 1
                        progress(done, missing.count)
                    }
                }
            }
        } else {
            for c in missing {
                try Task.checkCancellation()
                let summary = try await Self.summarise(text: Store.chapterText(bookID, c), book: book, engine: .local)
                store(bookID, c, summary)
                done += 1
                progress(done, missing.count)
            }
        }
    }

    nonisolated static func summarise(text: String, book: String, engine: AssistantEngine) async throws -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if HTMLText.wordCount(clean) < 60 { return "—" } // title pages, dedications and so on
        let instructions = "You keep concise notes on a book for its reader. Write plain prose, no headings, no preamble. Never invent anything that isn't in the text."
        switch engine {
        case .claude:
            let prompt = """
            Here is one section of \(book).

            <section>
            \(clean.prefix(500_000))
            </section>

            Write notes on this section in 120–180 words: what happens (or, for non-fiction, the main points and evidence), who appears (with a few words on who each new person is), and anything revealed that matters later. Use names exactly as the book does.
            """
            // The limit covers Claude's thinking as well as the notes, so it's roomy; if they're still cut short,
            // once more with a lot more room. Unfinished notes are never kept.
            do {
                return try await Claude.complete(model: Claude.notesModel, system: instructions, prompt: prompt, maxTokens: 2000, effort: "low")
            } catch AssistantError.unfinished {
                return try await Claude.complete(model: Claude.notesModel, system: instructions, prompt: prompt, maxTokens: 6000, effort: "low")
            }
        case .local:
            let pieces = chunks(clean, size: LocalModel.chunkCharacters)
            var notes: [String] = []
            for piece in pieces {
                let n = try await LocalModel.complete(instructions: instructions, prompt: """
                Passage from \(book):

                \(piece)

                In 2 to 4 sentences, note what happens here and who is involved, by name.
                """)
                notes.append(n)
            }
            return try await combine(notes, book: book, instructions: instructions)
        }
    }

    /// Folds many short notes into one, in rounds that fit the built-in model.
    nonisolated static func combine(_ notes: [String], book: String, instructions: String) async throws -> String {
        var current = notes
        while current.count > 1 {
            var next: [String] = []
            var group: [String] = []
            var size = 0
            func flush() async throws {
                guard !group.isEmpty else { return }
                if group.count == 1 { next.append(group[0]) }
                else {
                    next.append(try await LocalModel.complete(instructions: instructions, prompt: """
                    Notes on consecutive passages from \(book), in order:

                    \(group.joined(separator: "\n\n"))

                    Combine these into one summary of 100 to 150 words, keeping the order of events and the names.
                    """))
                }
                group = []; size = 0
            }
            for n in current {
                if size + n.count > 5500 { try await flush() }
                group.append(n); size += n.count
            }
            try await flush()
            if next.count >= current.count { return next.joined(separator: " ") }
            current = next
        }
        return current.first ?? ""
    }

    nonisolated static func chunks(_ text: String, size: Int) -> [String] {
        var out: [String] = []
        var current = ""
        for para in text.split(separator: "\n") {
            if current.count + para.count > size, !current.isEmpty { out.append(current); current = "" }
            if para.count > size {
                var rest = Substring(para)
                while rest.count > size { out.append(String(rest.prefix(size))); rest = rest.dropFirst(size) }
                current = String(rest)
            } else {
                current += (current.isEmpty ? "" : "\n") + para
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}

// MARK: - Finding mentions

enum Mentions {
    struct Passage { let chapter: Int; let text: String }

    /// Every passage (up to where you are) that mentions the term, with some text either side.
    static func passages(of term: String, in point: ReadingPoint, context: Int = 350) -> [Passage] {
        let q = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        var out: [Passage] = []
        for c in point.earlierChapters + [point.chapter] {
            let text = c == point.chapter ? point.currentChapterSoFar : Store.chapterText(point.bookID, c)
            var ranges: [Range<String.Index>] = []
            var search = text.startIndex..<text.endIndex
            while let r = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: search) {
                search = r.upperBound..<text.endIndex
                // Whole words only: "Ben" shouldn't find "bench".
                guard isWholeWord(r, in: text) else { continue }
                let s = text.index(r.lowerBound, offsetBy: -context, limitedBy: text.startIndex) ?? text.startIndex
                let e = text.index(r.upperBound, offsetBy: context, limitedBy: text.endIndex) ?? text.endIndex
                if let last = ranges.last, s <= last.upperBound { ranges[ranges.count - 1] = last.lowerBound..<e }
                else { ranges.append(s..<e) }
            }
            out += ranges.map { Passage(chapter: c, text: String(text[$0]).replacingOccurrences(of: "\n", with: " ")) }
        }
        return out
    }

    static func isWholeWord(_ r: Range<String.Index>, in text: String) -> Bool {
        func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        if r.lowerBound > text.startIndex, isWordChar(text[text.index(before: r.lowerBound)]) { return false }
        if r.upperBound < text.endIndex, isWordChar(text[r.upperBound]) { return false }
        return true
    }

    /// How many times the term appears (as a whole word or not, matching the book search) in this text.
    static func count(of term: String, in text: String) -> Int {
        var n = 0
        var search = text.startIndex..<text.endIndex
        while let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: search) {
            n += 1
            search = r.upperBound..<text.endIndex
        }
        return n
    }

    /// Passages for a question's key words, the ones mentioning most of them first.
    static func passages(forWords words: [String], in point: ReadingPoint, context: Int) -> [Passage] {
        var all: [Passage] = []
        for w in words { all += passages(of: w, in: point, context: context) }
        // Drop near-duplicates (the same stretch found through two words).
        var seen = Set<String>()
        all = all.filter { seen.insert("\($0.chapter):\($0.text.prefix(80))").inserted }
        let lowered = words.map { $0.lowercased() }
        func score(_ p: Passage) -> Int {
            let t = p.text.lowercased()
            return lowered.filter { t.contains($0) }.count
        }
        let maxScore = all.map(score).max() ?? 0
        guard maxScore > 1 else { return all }
        // Passages that tie several words together carry the answer; keep them, then the rest.
        let strong = all.filter { score($0) >= 2 }
        let weak = all.filter { score($0) < 2 }
        return strong + weak
    }

    /// Takes passages in the order given (best first) until the size is reached, then puts them back in book order.
    static func pickRanked(_ ranked: [Passage], maxCharacters: Int) -> [Passage] {
        var budget = maxCharacters
        var keep: [Int] = []
        for (i, p) in ranked.enumerated() where p.text.count <= budget {
            keep.append(i); budget -= p.text.count
        }
        let chosen = keep.map { ranked[$0] }
        return chosen.sorted { $0.chapter < $1.chapter }
    }

    /// Picks passages to fit a size: the first few, the most recent, and some from between.
    static func pick(_ all: [Passage], maxCharacters: Int) -> [Passage] {
        var total = all.reduce(0) { $0 + $1.text.count }
        guard total > maxCharacters else { return all }
        var keep = Set<Int>()
        var budget = maxCharacters
        func take(_ i: Int) { if !keep.contains(i), all[i].text.count <= budget { keep.insert(i); budget -= all[i].text.count } }
        for i in 0..<min(3, all.count) { take(i) }
        for i in stride(from: all.count - 1, through: max(0, all.count - 10), by: -1) { take(i) }
        let stepSize = max(1, all.count / 20)
        for i in stride(from: 3, to: all.count, by: stepSize) { take(i) }
        total = 0
        return keep.sorted().map { all[$0] }
    }
}

// MARK: - The answers

@MainActor
@Observable
final class AskSession {
    var text = ""
    var status = ""
    var error: String?
    var working = false
    var engineLabel = ""
    var mentionCount = 0
    var mentionHits: [SearchHit] = []

    private var task: Task<Void, Never>?

    func cancel() { task?.cancel() }

    private var runID = 0
    /// Capitalised only because they start the question.
    static let commonOpeners: Set<String> = ["but", "our", "and", "so", "then", "also", "please", "now", "ok", "okay", "hi", "hey", "if", "remind", "explain", "describe", "summarise", "summarize", "list"]

    func run(_ context: AskContext, point: ReadingPoint) {
        task?.cancel()
        runID += 1
        let id = runID
        text = ""; error = nil; status = ""; working = true
        task = Task {
            defer {
                // A cancelled earlier run mustn't tidy up over the one that replaced it.
                if id == runID { working = false; status = "" }
            }
            do {
                let engine = try AssistantEngine.current()
                do {
                    try await answer(context, point, engine)
                } catch let e as AssistantError where engine == .claude && e.isConnection && LocalModel.isAvailable {
                    // Lost the connection partway: carry on with the built-in model, no error.
                    try await answer(context, point, .local)
                } catch let e as URLError where engine == .claude && LocalModel.isAvailable && e.code != .cancelled {
                    try await answer(context, point, .local)
                }
            } catch is CancellationError {
            } catch {
                guard id == runID, !Task.isCancelled else { return }
                // Our own errors are written for people; anything else (system errors) gets a plain message.
                self.error = (error as? AssistantError)?.errorDescription
                    ?? ((error as? URLError)?.code == .notConnectedToInternet ? AssistantError.offline.errorDescription : nil)
                    ?? "Couldn't get an answer just now. Try again in a moment."
            }
        }
    }

    private func answer(_ context: AskContext, _ point: ReadingPoint, _ engine: AssistantEngine) async throws {
        try Task.checkCancellation()
        text = ""
        engineLabel = engine == .claude ? "Claude" : "On this device"
        switch context.mode {
        case .recap: try await recap(point, engine)
        case .lookup: try await lookup(context, point, engine)
        case .question: try await question(context.term, point, engine)
        }
    }

    /// Only the current answer may write (an answer being replaced can still deliver a last piece).
    private func show(_ s: String) {
        guard !Task.isCancelled else { return }
        text = s
    }

    /// Strips headings the model adds by itself, so our own headings are the only ones.
    static func plain(_ s: String, keepList: Bool = false) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("#") { return false }
                if t.hasPrefix("**"), t.hasSuffix("**"), t.count < 40 { return false }
                return true
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func ensureNotes(_ point: ReadingPoint, _ engine: AssistantEngine) async throws {
        let needed = point.earlierChapters
        try await AssistantNotes.shared.ensure(bookID: point.bookID, title: point.title, author: point.author,
                                               chapters: needed, engine: engine) { [weak self] done, total in
            Task { @MainActor in
                self?.status = total > 0 ? "Reading back through the book (\(done) of \(total) chapters)…" : ""
            }
        }
    }

    private func notesText(_ point: ReadingPoint, maxCharacters: Int) -> String {
        var parts: [String] = []
        for c in point.earlierChapters {
            let title = point.publication.chapterTitle(for: c) ?? "Section"
            guard let n = AssistantNotes.shared.note(point.bookID, c) else {
                // Better to say so than to leave a gap that looks like nothing happened.
                parts.append("[\(title)] (No notes could be made on this section. If it matters to the answer, say it isn't covered.)")
                continue
            }
            guard n != "—" else { continue }
            parts.append("[\(title)] \(n)")
        }
        var joined = parts.joined(separator: "\n\n")
        if joined.count > maxCharacters { joined = "…" + String(joined.suffix(maxCharacters)) }
        return joined
    }

    private func recap(_ point: ReadingPoint, _ engine: AssistantEngine) async throws {
        status = "Getting ready…"
        try await ensureNotes(point, engine)
        status = "Writing your catch-up…"
        let current = point.currentChapterSoFar
        let system = """
        You help someone pick a book back up after a break. Use ONLY the notes and text given, which stop exactly where the reader stopped; ignore anything you may know about this book from elsewhere. Never reveal, hint at or guess what happens next. Write in warm, plain British English. Use Markdown: short paragraphs, bold names the first time they appear, and bullet lists where asked. No preamble.
        """
        switch engine {
        case .claude:
            let prompt = """
            Reading: \(point.workLine)

            Notes on each earlier section of it read so far:
            \(notesText(point, maxCharacters: 300_000))

            The current section, up to where the reader stopped:
            <current>
            \(current.suffix(150_000))
            </current>

            Write a catch-up with these parts:
            **The story so far** – the main events, in order, in about 200–300 words (for non-fiction: the argument so far).
            **Where you left off** – two or three sentences on the last few pages.
            **People to remember** – a bullet list of the important people (or key ideas), each with a few words on who they are and where things stand.
            """
            _ = try await Claude.stream(model: Claude.answerModel, system: system, prompt: prompt, maxTokens: 4000) { [weak self] in self?.show($0) }
        case .local:
            // The built-in model has a small memory: read this chapter (or story) so far in pieces first,
            // so the catch-up covers all of it, not just the last page.
            status = "Reading back through \(point.isCollection ? "this story" : "this chapter")…"
            let soFar = try await AssistantNotes.shared.notesSoFar(point) { [weak self] done, total in
                Task { @MainActor in self?.status = total > 1 ? "Reading back through \(point.isCollection ? "this story" : "this chapter") (\(done) of \(total))…" : "Thinking…" }
            }
            status = "Writing your catch-up…"
            var earlier = notesText(point, maxCharacters: 100_000)
            if earlier.count > 2500 {
                let pieces = AssistantNotes.chunks(earlier, size: 5500)
                var condensed: [String] = []
                for p in pieces {
                    condensed.append(try await LocalModel.complete(instructions: system, prompt: "Summarise these notes on part of \(point.bookLine) in about 100 words, keeping names and the order of events:\n\n\(p)"))
                }
                earlier = try await AssistantNotes.combine(condensed, book: point.bookLine, instructions: system)
                if earlier.count > 2500 { earlier = String(earlier.suffix(2500)) }
            }
            // Three small, separate asks: the built-in model does each far better than one big one,
            // and the headings are ours, so they're never doubled or missing.
            let piece = point.isCollection ? "this story" : "this chapter"
            let background = (earlier.isEmpty ? "" : "Earlier chapters, in brief:\n\(earlier)\n\n") + "What has happened so far in \(piece), in order:\n\(String(soFar.suffix(2500)))"
            var out = "**The story so far**\n\n"
            var shown = out
            let story = try await LocalModel.stream(instructions: system, prompt: """
            Reading: \(point.workLine)

            \(background)

            In one paragraph of 80 to 130 words, retell what has happened so far, in order. Plain prose only: no heading, no list.
            """) { [weak self, shown] in self?.show(shown + $0) }
            out += Self.plain(story) + "\n\n**Where you left off**\n\n"
            show(out)
            shown = out
            let left = try await LocalModel.stream(instructions: system, prompt: """
            Reading: \(point.workLine)

            The last lines the reader read:
            \(String(current.suffix(1500)))

            In two sentences of your own words, say what is happening at this point. Don't quote the text. No heading.
            """) { [weak self, shown] in self?.show(shown + $0) }
            out += Self.plain(left) + "\n\n**People to remember**\n\n"
            show(out)
            shown = out
            let people = try await LocalModel.stream(instructions: system, prompt: """
            Reading: \(point.workLine)

            \(background)

            The last lines the reader read:
            \(String(current.suffix(800)))

            List the 3 to 6 most important people so far, one per line, as "- Name: who they are, in a few words". Only people named above. No heading.
            """) { [weak self, shown] in self?.show(shown + $0) }
            out += Self.plain(people, keepList: true)
            show(out)
        }
    }

    private func lookup(_ context: AskContext, _ point: ReadingPoint, _ engine: AssistantEngine) async throws {
        let term = context.term
        status = "Finding every mention so far…"
        let all = await Task.detached(priority: .userInitiated) { Mentions.passages(of: term, in: point) }.value
        try Task.checkCancellation()
        mentionCount = all.count
        // In the chapter you're in, only matches before your page (the search itself reads the whole chapter).
        let seenHere = Mentions.count(of: term, in: point.currentChapterSoFar)
        mentionHits = BookSearch.search(bookID: point.bookID, publication: point.publication, query: term, upTo: point.chapter,
                                        from: point.isCollection ? point.chapter : nil, limit: 200)
            .filter { ($0.chapter < point.chapter && !point.isCollection) || ($0.chapter == point.chapter && $0.occurrence < seenHere) }
        status = all.isEmpty ? "Thinking…" : "Reading \(all.count) mention\(all.count == 1 ? "" : "s")…"
        let system = """
        You explain things to a reader partway through a book. Use ONLY the passages given, which all come from before the reader's current point (ignore anything you may know about this book from elsewhere); never reveal, hint at or guess anything later. If the book doesn't explain the term, you may give a brief general definition, clearly labelled "Generally:", with nothing about this book's plot. Plain British English, Markdown, no preamble.
        """
        let seen = context.before.isEmpty ? "" : "\nWhere the reader just saw it: “…\(context.before.suffix(250))\(term)\(context.after.prefix(250))…”\n"
        switch engine {
        case .claude:
            let picked = Mentions.pick(all, maxCharacters: 60_000)
            let passages = picked.map { "[\(point.publication.chapterTitle(for: $0.chapter) ?? "")] …\($0.text)…" }.joined(separator: "\n\n")
            let prompt = """
            Reading: \(point.workLine)
            The reader asks: who or what is “\(term)”?
            \(seen)
            Passages mentioning it, in order (\(all.count) in total so far):
            \(passages.isEmpty ? "(none)" : passages)

            Answer with a one-sentence summary in bold, then the key facts as short bullets (who they are, relationships, what they've done so far, how they've changed). Keep it under 220 words.
            """
            _ = try await Claude.stream(model: Claude.answerModel, system: system, prompt: prompt, maxTokens: 3000) { [weak self] in self?.show($0) }
        case .local:
            let picked = Mentions.pick(all, maxCharacters: 5200)
            let passages = picked.map { "…\($0.text)…" }.joined(separator: "\n")
            let prompt = """
            Reading: \(point.workLine). Who or what is “\(term)”?
            \(seen)
            Passages that mention it:
            \(passages.isEmpty ? "(none)" : passages)

            Answer about “\(term)” only (not anyone else named in the passages): one bold sentence, then 3 to 5 short bullet points of key facts from the passages.
            """
            _ = try await LocalModel.stream(instructions: system, prompt: prompt) { [weak self] in self?.show($0) }
        }
    }

    private func question(_ q: String, _ point: ReadingPoint, _ engine: AssistantEngine) async throws {
        status = "Getting ready…"
        try await ensureNotes(point, engine)
        status = "Thinking…"
        // Pull in passages that share the question's key words.
        let stop: Set<String> = ["what", "when", "where", "which", "who", "whom", "why", "how", "does", "did", "the", "and", "that", "this", "with", "from", "have", "has", "was", "were", "about", "into", "they", "their", "there", "would", "could", "should", "been", "being", "is", "are", "do", "can", "tell", "me", "him", "her", "his", "she", "he", "it", "in", "on", "of", "to", "an", "you", "for", "at", "so", "far", "yet", "now", "will", "has", "had", "be", "my", "we", "us", "explain", "remind", "summarise", "summarize", "list", "then", "also", "please", "describe", "any", "just", "current", "chapter", "characters", "main"]
        // Keep names however short (Sam, Ned, Jo) and other words of four letters or more.
        let raw = q.split { !$0.isLetter && $0 != "'" && $0 != "’" }.map { part -> String in
            var w = String(part)
            for suffix in ["'s", "’s", "'", "’"] where w.hasSuffix(suffix) { w = String(w.dropLast(suffix.count)) }
            return w
        }.filter { !$0.isEmpty }
        var words: [String] = []
        for w in raw {
            let lower = w.lowercased()
            let isName = w.first?.isUppercase == true && w.count >= 2 && (w != raw.first || !Self.commonOpeners.contains(lower))
            guard !stop.contains(lower), isName || lower.count > 3, !words.contains(where: { $0.lowercased() == lower }) else { continue }
            words.append(w)
        }
        let passages = Mentions.passages(forWords: Array(words.prefix(6)), in: point, context: 250)
        let system = """
        You answer questions about a book for someone partway through it. Use ONLY the notes and passages given, which all come from before the reader's current point; ignore anything you may know about this book from elsewhere. Never reveal or guess what happens later; if the answer isn't in what they've read, say plainly that the book hasn't said yet. Plain British English, Markdown, no preamble, under 200 words.
        """
        switch engine {
        case .claude:
            let picked = Mentions.pickRanked(passages, maxCharacters: 40_000).map { "…\($0.text)…" }.joined(separator: "\n\n")
            let prompt = """
            Reading: \(point.workLine)
            Notes so far:
            \(notesText(point, maxCharacters: 200_000))

            Latest pages:
            \(point.currentChapterSoFar.suffix(20_000))

            Related passages:
            \(picked)

            Question: \(q)
            """
            _ = try await Claude.stream(model: Claude.answerModel, system: system, prompt: prompt, maxTokens: 3000) { [weak self] in self?.show($0) }
        case .local:
            let soFar = try await AssistantNotes.shared.notesSoFar(point) { [weak self] done, total in
                Task { @MainActor in self?.status = total > 1 ? "Reading back (\(done) of \(total))…" : "Thinking…" }
            }
            status = "Thinking…"
            let picked = Mentions.pickRanked(passages, maxCharacters: 2500).map { "…\($0.text)…" }.joined(separator: "\n")
            let prompt = """
            Reading: \(point.workLine)
            Earlier: \(notesText(point, maxCharacters: 1200))
            So far in \(point.isCollection ? "this story" : "this chapter"): \(String(soFar.suffix(1800)))
            Latest pages: \(point.currentChapterSoFar.suffix(1200))
            Related passages:
            \(picked)

            Question: \(q)
            """
            _ = try await LocalModel.stream(instructions: system, prompt: prompt) { [weak self] in self?.show($0) }
        }
    }
}
