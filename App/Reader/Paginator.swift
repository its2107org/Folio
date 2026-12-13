import UIKit

/// Quietly lays out every chapter at the current text size, so page numbers and "pages left" are exact.
@MainActor
final class Paginator {
    private weak var controller: ReaderController?
    private let key: String
    private var pane: ChapterPane?
    private var cancelled = false

    init(controller: ReaderController, key: String) {
        self.controller = controller
        self.key = key
    }

    func start() {
        guard let controller else { return }
        let pane = ChapterPane(owner: controller)
        pane.view.frame = CGRect(origin: .zero, size: controller.textArea.size)
        pane.view.isUserInteractionEnabled = false
        pane.view.alpha = 1
        controller.view.insertSubview(pane.view, at: 0) // hidden behind the page you're reading
        self.pane = pane
        Task { await run() }
    }

    func cancel() {
        cancelled = true
        pane?.dismissWaiters()
        pane?.view.stopLoading()
        pane?.view.removeFromSuperview()
        pane = nil
    }

    private func run() async {
        guard let controller, let pane else { return }
        let model = controller.model
        var results = Paginator.cached(bookID: model.bookID, key: key) ?? [:]
        // Start a moment after opening, so the first page is never slowed down.
        try? await Task.sleep(for: .milliseconds(900))
        for chapter in model.readingOrder where results[chapter] == nil {
            if cancelled { return }
            if let known = model.exactPages[chapter], model.layoutKey == key { results[chapter] = known; continue }
            guard let item = model.publication.spine[safe: chapter] else { continue }
            let screens: Int = await withCheckedContinuation { cont in
                var done = false
                pane.load(bookID: model.bookID, chapter: chapter, href: item.href)
                pane.whenReady {
                    guard !done else { return }
                    done = true
                    cont.resume(returning: pane.screens)
                }
            }
            if cancelled { return }
            results[chapter] = screens
            if pane.overflows { model.overflowChapters.insert(chapter) }
            if pane.fixLevel > 0 { model.fixedChapters[chapter] = pane.fixLevel }
            controller.paginated(chapter: chapter, screens: screens, key: key)
            try? await Task.sleep(for: .milliseconds(15))
        }
        Paginator.save(bookID: model.bookID, key: key, pages: results)
        cancel()
    }

    // MARK: - Remembered page counts

    private struct Saved: Codable { var entries: [String: [String: Int]] }

    static func cached(bookID: String, key: String) -> [Int: Int]? {
        guard let d = try? Data(contentsOf: Store.pagesURL(bookID)), let s = try? JSONDecoder().decode(Saved.self, from: d),
              let e = s.entries[key] else { return nil }
        var out: [Int: Int] = [:]
        for (k, v) in e { if let i = Int(k) { out[i] = v } }
        return out
    }

    static func save(bookID: String, key: String, pages: [Int: Int]) {
        var saved = (try? Data(contentsOf: Store.pagesURL(bookID))).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved(entries: [:])
        if saved.entries.count > 12 { saved.entries = [:] }
        saved.entries[key] = Dictionary(uniqueKeysWithValues: pages.map { (String($0.key), $0.value) })
        if let d = try? JSONEncoder().encode(saved) { try? d.write(to: Store.pagesURL(bookID)) }
    }
}
