import Foundation
import AVFoundation

struct AudioManifest: Codable {
    struct Chapter: Codable, Equatable { var title: String; var start: Double }
    var title: String
    var author: String
    var duration: Double
    var chapters: [Chapter]
}

enum AudioImporter {
    static func manifestURL(_ id: String) -> URL { Store.bookDir(id).appendingPathComponent("audio.json") }

    static func loadManifest(_ id: String) -> AudioManifest? {
        guard let d = try? Data(contentsOf: manifestURL(id)) else { return nil }
        return try? JSONDecoder().decode(AudioManifest.self, from: d)
    }

    static func makeRecord(id: String, file: URL, ext: String, name: String? = nil) async throws -> BookRecord {
        let asset = AVURLAsset(url: file)
        let duration: Double
        do { duration = try await asset.load(.duration).seconds } catch { throw ImportError.damaged }
        guard duration.isFinite, duration > 1 else { throw ImportError.damaged }
        // A joined audiobook has only sound in it; a video isn't a book.
        if ext == "mov", ((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty == false { throw ImportError.unsupported(ext) }

        var title = name ?? file.deletingPathExtension().lastPathComponent
        var author = ""
        var artwork: Data?
        let metadata = (try? await asset.load(.commonMetadata)) ?? []
        for item in metadata {
            switch item.commonKey {
            case .commonKeyTitle?, .commonKeyAlbumName?:
                if let v = try? await item.load(.stringValue), !v.isEmpty, title == (name ?? file.deletingPathExtension().lastPathComponent) || item.commonKey == .commonKeyAlbumName { title = v }
            case .commonKeyArtist?, .commonKeyAuthor?, .commonKeyCreator?:
                if author.isEmpty, let v = try? await item.load(.stringValue) { author = v }
            case .commonKeyArtwork?:
                if artwork == nil { artwork = try? await item.load(.dataValue) }
            default: break
            }
        }

        var chapters = await AudioJoiner.chapters(in: asset) ?? []
        let joined = !chapters.isEmpty
        let locales = (try? await asset.load(.availableChapterLocales)) ?? []
        let groups = (try? await asset.loadChapterMetadataGroups(withTitleLocale: locales.first ?? .current, containingItemsWithCommonKeys: [])) ?? []
        for (i, g) in groups.enumerated() where !joined {
            var name = "Chapter \(i + 1)"
            if let t = g.items.first(where: { $0.commonKey == .commonKeyTitle }), let v = try? await t.load(.stringValue), !v.isEmpty { name = v }
            chapters.append(.init(title: name, start: g.timeRange.start.seconds))
        }
        if chapters.isEmpty { chapters = [.init(title: title, start: 0)] }

        let manifest = AudioManifest(title: Importer.cleanTitle(title), author: author, duration: duration, chapters: chapters)
        try JSONEncoder().encode(manifest).write(to: manifestURL(id))
        var hasCover = false
        if let artwork { hasCover = Importer.makeCovers(fromData: artwork, id: id) }
        return BookRecord(id: id, title: manifest.title, author: author, format: .audio, originalExtension: ext,
                          addedAt: .now, totalWords: 0, hasCover: hasCover, duration: duration)
    }
}
