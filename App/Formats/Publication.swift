import Foundation

/// A book, unpacked into a folder in a form the reader can show directly, whatever format it came in.
struct Publication: Codable, Equatable {
    var title: String
    var author: String
    var language: String
    var summary: String?
    var spine: [SpineItem]
    var toc: [TOCEntry]
    var coverPath: String?
    var rightToLeft: Bool = false
    var fixedLayout: Bool = false
    /// Chapters that aren't tidy XHTML, so they're shown with the more forgiving HTML reader.
    var lenientFiles: [String]? = nil
    /// Where the book itself begins (past the cover, title pages and front matter), as the publisher marked it.
    var start: String? = nil
    /// Bumped when the unpacking code changes in a way that needs older books redone.
    var formatVersion: Int = Publication.currentFormatVersion

    static let currentFormatVersion = 1

    var totalWords: Int { spine.reduce(0) { $0 + $1.words } }
    var totalCharacters: Int { spine.reduce(0) { $0 + $1.characters } }

    func spineIndex(forHref href: String) -> Int? {
        let path = href.components(separatedBy: "#").first ?? href
        let clean = (path.removingPercentEncoding ?? path).lowercased()
        return spine.firstIndex { ($0.href.removingPercentEncoding ?? $0.href).lowercased() == clean }
    }

    /// The contents-page title for a chapter (the closest entry at or before it).
    func chapterTitle(for spineIndex: Int) -> String? {
        rawChapterTitle(spineIndex).map(Self.tidyTitle).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// "CHAPTER 37. Sunset." -> "Chapter 37. Sunset"; "VIII" -> "Chapter VIII".
    static func tidyTitle(_ raw: String) -> String {
        var t = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’ \n\t"))
        while t.hasSuffix(".") && !t.hasSuffix("..") { t.removeLast() }
        for word in ["CHAPTER", "PART", "BOOK", "LETTER", "VOLUME"] where t.hasPrefix(word + " ") {
            t = String(word.prefix(1)) + word.dropFirst().lowercased() + String(t.dropFirst(word.count))
        }
        if t.range(of: "^([IVXLC]+|[0-9]+)$", options: .regularExpression) != nil { t = "Chapter " + t }
        return t
    }

    private func rawChapterTitle(_ spineIndex: Int) -> String? {
        if let exact = toc.first(where: { $0.spineIndex == spineIndex }) { return exact.title }
        var best: TOCEntry?
        for entry in toc {
            guard let i = entry.spineIndex, i < spineIndex else { continue }
            if best == nil || i >= (best?.spineIndex ?? -1) { best = entry }
        }
        return best?.title ?? spine[safe: spineIndex]?.title
    }
}

struct SpineItem: Codable, Equatable {
    var href: String          // path inside the book's content folder
    var words: Int
    var characters: Int
    var linear: Bool = true
    var title: String?
}

struct TOCEntry: Codable, Equatable, Identifiable {
    var id: Int
    var title: String
    var href: String
    var level: Int
    var spineIndex: Int?
    var fragment: String? {
        let parts = href.components(separatedBy: "#")
        return parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
    }
}

enum BookFormat: String, Codable {
    case epub, mobi, azw3, audio
    var label: String {
        switch self {
        case .epub: "EPUB"
        case .mobi: "Kindle (MOBI)"
        case .azw3: "Kindle (AZW3)"
        case .audio: "Audiobook"
        }
    }
}

enum ImportError: LocalizedError {
    case drm, unsupported(String), damaged, empty, kfx

    var errorDescription: String? {
        switch self {
        case .drm: "This book is copy-protected, so it can't be opened outside the shop's own app."
        case .unsupported(let ext): "Folio can't open .\(ext) files yet. EPUB, AZW3, AZW and MOBI books, and audiobooks, all work."
        case .damaged: "This file looks damaged or incomplete. Try downloading it again."
        case .empty: "This book doesn't seem to have any text in it."
        case .kfx: "This is Amazon's newer KFX format, which can't be read outside Kindle. Look for an EPUB or AZW3 copy instead."
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Resolves a link inside a book relative to the file it's in ("../Text/ch2.xhtml#n1").
enum BookPath {
    static func resolve(_ href: String, relativeTo base: String) -> String {
        if href.hasPrefix("/") { return normalise(String(href.dropFirst())) }
        let dir = (base as NSString).deletingLastPathComponent
        return normalise(dir.isEmpty ? href : dir + "/" + href)
    }

    static func normalise(_ path: String) -> String {
        let (main, frag): (String, String?) = {
            let parts = path.components(separatedBy: "#")
            return (parts[0], parts.count > 1 ? parts[1] : nil)
        }()
        var out: [String] = []
        for part in main.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { _ = out.popLast(); continue }
            out.append(String(part))
        }
        let joined = out.joined(separator: "/")
        let decoded = joined.removingPercentEncoding ?? joined
        return frag.map { decoded + "#" + $0 } ?? decoded
    }
}
