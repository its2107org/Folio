import AppIntents
import Foundation

struct BookEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Book"
    static let defaultQuery = BookQuery()
    var id: String
    var title: String
    var author: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: author.isEmpty ? nil : "\(author)")
    }
}

struct BookQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [BookEntity] {
        identifiers.compactMap { id in Library.shared.book(id).map(Self.entity) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [BookEntity] {
        Library.shared.sortedBooks.filter { $0.title.localizedStandardContains(string) || $0.author.localizedStandardContains(string) }.map(Self.entity)
    }

    @MainActor
    func suggestedEntities() async throws -> [BookEntity] {
        Library.shared.sortedBooks.prefix(12).map(Self.entity)
    }

    static func entity(_ b: BookRecord) -> BookEntity { BookEntity(id: b.id, title: b.title, author: b.author) }
}

struct ContinueReadingIntent: AppIntent {
    static let title: LocalizedStringResource = "Continue reading"
    static let description = IntentDescription("Opens the book you're reading at your place.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.openCurrent()
        return .result()
    }
}

struct OpenBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Open book"
    static let description = IntentDescription("Opens a book from your Folio library.")
    static let openAppWhenRun = true

    @Parameter(title: "Book") var book: BookEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.open(book.id)
        return .result()
    }
}

struct CatchMeUpIntent: AppIntent {
    static let title: LocalizedStringResource = "Catch me up"
    static let description = IntentDescription("Opens your current book with a spoiler-free recap of the story so far.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.openCurrent(catchUp: true)
        return .result()
    }
}

struct TimeLeftIntent: AppIntent {
    static let title: LocalizedStringResource = "Time left in my book"
    static let description = IntentDescription("Says how long your current book will take to finish at your pace.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let library = Library.shared
        guard let b = library.currentBook else { return .result(dialog: "You're not reading anything right now.") }
        let pct = Int((library.state(b.id).progress * 100).rounded())
        if let m = library.minutesLeft(b.id) {
            return .result(dialog: "\(Pace.format(minutes: m)) left in \(b.title). You're \(pct)% through.")
        }
        return .result(dialog: "You're \(pct)% through \(b.title).")
    }
}

struct FolioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ContinueReadingIntent(), phrases: ["Continue reading in \(.applicationName)", "Open my book in \(.applicationName)"],
                    shortTitle: "Continue reading", systemImageName: "book")
        AppShortcut(intent: CatchMeUpIntent(), phrases: ["Catch me up in \(.applicationName)", "What's happened so far in \(.applicationName)"],
                    shortTitle: "Catch me up", systemImageName: "sparkles")
        AppShortcut(intent: TimeLeftIntent(), phrases: ["How long is left in my \(.applicationName) book", "Time left in \(.applicationName)"],
                    shortTitle: "Time left", systemImageName: "clock")
        AppShortcut(intent: OpenBookIntent(), phrases: ["Open \(\.$book) in \(.applicationName)"],
                    shortTitle: "Open book", systemImageName: "books.vertical")
    }
}
