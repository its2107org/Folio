import Foundation

struct BookRecord: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var author: String
    var format: BookFormat
    var originalExtension: String
    var addedAt: Date
    var lastOpenedAt: Date?
    var finishedAt: Date?
    var totalWords: Int = 0
    var hasCover: Bool = false
    var duration: Double? = nil          // audiobooks, in seconds
    var fileSize: Int64 = 0

    var isAudio: Bool { format == .audio }
    var syncFileName: String { "\(id).\(originalExtension)" }
}

/// Where you are in a book.
struct Locator: Codable, Equatable {
    var chapter: Int = 0
    /// How far through the chapter, 0...1.
    var progression: Double = 0
    /// A precise spot in the chapter's text, so changing the text size keeps your place.
    var anchor: String? = nil
    /// For audiobooks, seconds from the start.
    var audioTime: Double? = nil
}

struct Highlight: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var chapter: Int
    var start: String       // DOM position
    var end: String
    var text: String
    var note: String? = nil
    var colour: String = "yellow"
    var createdAt: Date = .now
    var deleted: Bool = false
}

struct ReadingState: Codable, Equatable {
    var locator = Locator()
    var updatedAt: Date = .distantPast
    /// Overall progress through the book, 0...1 (by words read).
    var progress: Double = 0
    var highlights: [Highlight] = []
    /// Recent reading pace for this book: weighted words and seconds (older pages count for less).
    var paceWords: Double = 0
    var paceSeconds: Double = 0
    var totalSeconds: Double = 0
    var lastReadAt: Date?
    /// Which device set this place, and what kind it is ("iPhone"), so another one can offer to go there.
    var savedBy: String?
    var savedOn: String?
}

/// Reading pace, learned per book and overall.
enum Pace {
    static let defaultWPM = 240.0
    static let priorWords = 1500.0

    static func wordsPerMinute(book: ReadingState?, overall: Double) -> Double {
        let base = overall > 0 ? overall : defaultWPM
        guard let book, book.paceSeconds > 0 else { return base }
        // Blend this book's pace with your usual pace until there's enough reading to trust it.
        let words = book.paceWords + priorWords
        let minutes = book.paceSeconds / 60 + priorWords / base
        return min(1200, max(60, words / minutes))
    }

    /// Adds one page's worth of reading, discarding skims and breaks.
    static func record(words: Int, seconds: Double, into state: inout ReadingState) -> Bool {
        guard words > 20, seconds >= 2.5 else { return false }
        let wpm = Double(words) / (seconds / 60)
        guard wpm >= 40, wpm <= 1500 else { return false } // put down, or flicking through
        let decay = 0.992 // roughly the last 150 pages matter most
        state.paceWords = state.paceWords * decay + Double(words)
        state.paceSeconds = state.paceSeconds * decay + seconds
        state.totalSeconds += seconds
        return true
    }

    static func format(minutes: Double) -> String {
        let m = Int(minutes.rounded())
        if m < 1 { return "Less than a minute" }
        if m < 60 { return "\(m) min" }
        let h = m / 60, rem = m % 60
        return rem == 0 ? "\(h) hr" : "\(h) hr \(rem) min"
    }
}
