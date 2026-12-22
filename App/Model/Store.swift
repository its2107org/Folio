import Foundation
import UIKit
import ImageIO
import CryptoKit
import UniformTypeIdentifiers

/// Where everything lives on the device.
enum Store {
    static let root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Folio", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A book leaves iPhone backups only once its file is safely in the sync folder (books can be gigabytes);
    /// otherwise the backup may be its only other copy, so it stays in.
    static func setBookBackedUp(_ id: String, _ backedUp: Bool) {
        var dir = bookDir(id)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        if (try? dir.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == !backedUp { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = !backedUp
        try? dir.setResourceValues(values)
    }

    /// Undo an earlier test version that left the whole Books folder out of backups.
    static func includeBooksFolder() {
        var books = booksDir
        guard (try? books.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try? books.setResourceValues(values)
    }

    /// Every book back into backups (no sync folder any more).
    static func backUpAllBooks() {
        // The whole folder may have been left out by an earlier test version.
        var books = booksDir
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try? books.setResourceValues(values)
        for id in (try? FileManager.default.contentsOfDirectory(atPath: booksDir.path)) ?? [] { setBookBackedUp(id, true) }
    }

    static var libraryURL: URL { root.appendingPathComponent("library.json") }
    static var libraryBackupURL: URL { root.appendingPathComponent("library-backup.json") }
    static var booksDir: URL { root.appendingPathComponent("Books", isDirectory: true) }
    static func bookDir(_ id: String) -> URL { booksDir.appendingPathComponent(id, isDirectory: true) }
    static func contentDir(_ id: String) -> URL { bookDir(id).appendingPathComponent("content", isDirectory: true) }
    static func manifestURL(_ id: String) -> URL { bookDir(id).appendingPathComponent("book.json") }
    static func originalURL(_ id: String, ext: String) -> URL { bookDir(id).appendingPathComponent("original.\(ext)") }
    static func textURL(_ id: String, _ chapter: Int) -> URL { bookDir(id).appendingPathComponent("text/\(chapter).txt") }
    static func coverURL(_ id: String) -> URL { bookDir(id).appendingPathComponent("cover.jpg") }
    static func thumbURL(_ id: String) -> URL { bookDir(id).appendingPathComponent("thumb.jpg") }
    static func notesURL(_ id: String) -> URL { bookDir(id).appendingPathComponent("notes.json") }
    static func pagesURL(_ id: String) -> URL { bookDir(id).appendingPathComponent("pages.json") }

    static func chapterText(_ id: String, _ chapter: Int) -> String {
        (try? String(contentsOf: textURL(id, chapter), encoding: .utf8)) ?? ""
    }
}

/// Turns a file (from Files, the share sheet, or the sync folder) into a book in the library.
enum Importer {
    static let ebookExtensions: Set<String> = ["epub", "mobi", "azw", "azw3", "prc", "kf8", "kepub"]
    static let audioExtensions: Set<String> = ["m4b", "m4a", "mp3", "aac", "wav", "aiff", "aif", "flac", "caf",
                                              "mov" /* a folder of files joined into one, see AudioJoiner */]

    static func canImport(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ebookExtensions.contains(ext) || audioExtensions.contains(ext) || ext == "kfx" || ext == "awz"
    }

    /// A stable id for a file: the same book imported on iPhone and iPad gets the same id.
    static func fingerprint(of url: URL) throws -> (String, Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int64((try? handle.seekToEnd()) ?? 0)
        try handle.seek(toOffset: 0)
        var hasher = SHA256()
        hasher.update(data: try handle.read(upToCount: 4 << 20) ?? Data())
        if size > 5 << 20 {
            try handle.seek(toOffset: UInt64(size - (1 << 20)))
            hasher.update(data: try handle.read(upToCount: 1 << 20) ?? Data())
        }
        withUnsafeBytes(of: size.bigEndian) { hasher.update(bufferPointer: $0) }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (String(hex.prefix(20)), size)
    }

    /// Works out what a file really is, even when it has an odd name.
    static func sniffExtension(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ext == "awz" { return "azw" }
        if ebookExtensions.contains(ext) || audioExtensions.contains(ext) { return ext }
        guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: 80) else { return ext }
        try? h.close()
        let bytes = [UInt8](head)
        if bytes.count > 4, bytes[0] == 0x50, bytes[1] == 0x4B { return "epub" }
        if bytes.count >= 68, String(bytes: bytes[60..<68], encoding: .ascii) == "BOOKMOBI" { return "azw3" }
        if bytes.count > 8, String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp" { return "m4b" }
        if bytes.count > 3, (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) || (bytes[0] == 0xFF && bytes[1] & 0xE0 == 0xE0) { return "mp3" }
        return ext
    }

    /// Imports one file. Safe to call off the main thread. Returns the finished record.
    static func importFile(at source: URL, existingIDs: Set<String>) async throws -> BookRecord {
        let ext = sniffExtension(source)
        if ext == "kfx" { throw ImportError.kfx }
        guard ebookExtensions.contains(ext) || audioExtensions.contains(ext) else {
            throw ImportError.unsupported(source.pathExtension.isEmpty ? "?" : source.pathExtension)
        }
        let (id, size) = try fingerprint(of: source)
        let fm = FileManager.default
        let dir = Store.bookDir(id)

        // Already have it (and it unpacked fine)? Then just return the record.
        if existingIDs.contains(id), let record = loadRecord(id: id) { return record }

        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let original = Store.originalURL(id, ext: ext)
        try fm.copyItem(at: source, to: original)

        do {
            var record: BookRecord
            if audioExtensions.contains(ext) {
                record = try await AudioImporter.makeRecord(id: id, file: original, ext: ext, name: source.deletingPathExtension().lastPathComponent)
            } else {
                record = try unpackEbook(id: id, file: original, ext: ext)
            }
            record.fileSize = size
            try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("record.json"))
            return record
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    static func unpackEbook(id: String, file: URL, ext: String) throws -> BookRecord {
        let content = Store.contentDir(id)
        var publication: Publication
        var texts: [String]
        var format: BookFormat
        if ext == "epub" || ext == "kepub" {
            (publication, texts) = try EPUBUnpacker.unpack(source: file, into: content)
            format = .epub
        } else {
            (publication, texts, format) = try MOBIUnpacker.unpack(source: file, into: content)
        }
        guard publication.totalWords > 0 else { throw ImportError.empty }
        try saveTexts(id: id, texts: texts)
        let encoder = JSONEncoder()
        try encoder.encode(publication).write(to: Store.manifestURL(id))
        var hasCover = false
        if let cover = publication.coverPath {
            hasCover = makeCovers(from: content.appendingPathComponent(cover), id: id)
        }
        return BookRecord(id: id, title: cleanTitle(publication.title), author: publication.author, format: format,
                          originalExtension: ext, addedAt: .now, totalWords: publication.totalWords, hasCover: hasCover)
    }

    static func saveTexts(id: String, texts: [String]) throws {
        let dir = Store.bookDir(id).appendingPathComponent("text", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, t) in texts.enumerated() {
            try Data(t.utf8).write(to: Store.textURL(id, i))
        }
    }

    static func loadRecord(id: String) -> BookRecord? {
        guard let data = try? Data(contentsOf: Store.bookDir(id).appendingPathComponent("record.json")) else { return nil }
        return try? JSONDecoder().decode(BookRecord.self, from: data)
    }

    static func cleanTitle(_ t: String) -> String {
        var s = t.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        // Downloads often carry junk like "Title (z-lib.org)" or "-- Author -- 2019 -- Publisher".
        if let r = s.range(of: " -- ") { s = String(s[..<r.lowerBound]) }
        s = s.replacingOccurrences(of: #"\s*\((z-lib|libgen|annas?-archive)[^)]*\)"#, with: "", options: [.regularExpression, .caseInsensitive])
        return s.isEmpty ? t : s
    }

    /// Makes a sharp cover and a small one for the library grid.
    @discardableResult
    static func makeCovers(from image: URL, id: String) -> Bool {
        guard let src = CGImageSourceCreateWithURL(image as CFURL, nil) else { return false }
        func write(_ maxPixel: Int, to url: URL) -> Bool {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
                  let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.85) else { return false }
            return (try? data.write(to: url)) != nil
        }
        return write(1400, to: Store.coverURL(id)) && write(420, to: Store.thumbURL(id))
    }

    static func makeCovers(fromData data: Data, id: String) -> Bool {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? data.write(to: tmp)) != nil else { return false }
        return makeCovers(from: tmp, id: id)
    }
}
