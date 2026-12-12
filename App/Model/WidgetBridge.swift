import Foundation
import UIKit
import WidgetKit
import CoreSpotlight
import UniformTypeIdentifiers

/// Hands the widgets a fresh picture of what you're reading, only when something they show has changed.
@MainActor
enum WidgetBridge {
    private(set) static var last: WidgetSnapshot?
    private static var covers: [String: Data] = [:]

    static func publish(library: Library) {
        let books = library.sortedBooks.filter { $0.finishedAt == nil && library.isAvailable($0.id) }
        let current = library.currentBook ?? books.first
        func item(_ b: BookRecord) -> WidgetBook {
            let s = library.state(b.id)
            var chapterTitle: String?
            var chapterLeft: Double?
            if !b.isAudio, let p = library.publication(b.id), let spine = p.spine[safe: s.locator.chapter] {
                chapterTitle = p.chapterTitle(for: s.locator.chapter)
                chapterLeft = Double(spine.words) * (1 - s.locator.progression) / library.wordsPerMinute(b.id)
            }
            return WidgetBook(id: b.id, title: b.title, author: b.author, progress: s.progress,
                              minutesLeft: library.minutesLeft(b.id), chapterTitle: chapterTitle,
                              minutesLeftInChapter: chapterLeft, isAudio: b.isAudio, cover: cover(b))
        }
        // Round so tiny changes don't wake the widgets.
        func rounded(_ b: WidgetBook) -> WidgetBook {
            var c = b
            c.progress = (c.progress * 100).rounded() / 100
            c.minutesLeft = c.minutesLeft.map { ($0 / 5).rounded() * 5 }
            c.minutesLeftInChapter = c.minutesLeftInChapter.map { $0 < 5 ? $0.rounded() : ($0 / 5).rounded() * 5 }
            return c
        }
        var snap = WidgetSnapshot()
        snap.current = current.map(item).map(rounded)
        snap.others = books.filter { $0.id != current?.id }.prefix(3).map(item).map(rounded)
        guard snap != last else { return }
        last = snap
        guard let data = try? JSONEncoder().encode(snap) else { return }
        SharedVault.write(data, service: WidgetSnapshot.service, account: WidgetSnapshot.account)
        WidgetCenter.shared.reloadAllTimelines()
    }

    private static func cover(_ b: BookRecord) -> Data? {
        if let c = covers[b.id] { return c }
        guard b.hasCover, let image = UIImage(contentsOfFile: Store.thumbURL(b.id).path) else { return nil }
        let size = CGSize(width: 120, height: 120 * image.size.height / max(1, image.size.width))
        let small = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        let data = small.jpegData(compressionQuality: 0.75)
        covers[b.id] = data
        return data
    }
}

/// Lets you find your books from the iPhone's search.
enum Spotlight {
    static func index(_ records: [BookRecord]) {
        let items = records.map { b -> CSSearchableItem in
            let a = CSSearchableItemAttributeSet(contentType: b.isAudio ? .audio : .text)
            a.title = b.title
            a.contentDescription = b.author
            if b.hasCover { a.thumbnailURL = Store.thumbURL(b.id) }
            return CSSearchableItem(uniqueIdentifier: b.id, domainIdentifier: "books", attributeSet: a)
        }
        CSSearchableIndex.default().indexSearchableItems(items)
    }

    static func remove(_ id: String) {
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [id])
    }
}
