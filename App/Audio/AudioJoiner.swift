import Foundation
import AVFoundation

/// Joins a folder of numbered audio files (one per chapter, the way many audiobooks come) into one audiobook
/// file. The sound itself is copied across unchanged, so it takes seconds and loses nothing.
enum AudioJoiner {
    /// Files that are usually one part of a book. An M4B is usually a whole book, so those are never joined.
    static let partExtensions: Set<String> = ["mp3", "m4a", "aac"]
    /// Where the chapter list is kept inside the joined file, so the other device gets it too.
    static let chaptersKey = "folio.chapters"

    enum Found: Equatable {
        case parts([URL])
        /// Whole books to add one by one.
        case books([URL])
        case nothing
    }

    /// Everything playable or readable in a folder and the folders inside it ("CD 1", "CD 2"), in order.
    static func look(in folder: URL) -> Found {
        let base = folder.standardizedFileURL.path
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        var files: [URL] = []
        while let url = walker?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true, Importer.canImport(url) else { continue }
            files.append(url)
        }
        func place(_ url: URL) -> String { String(url.standardizedFileURL.path.dropFirst(base.count)) }
        files.sort { place($0).localizedStandardCompare(place($1)) == .orderedAscending }
        let parts = files.filter { partExtensions.contains($0.pathExtension.lowercased()) }
        if files.isEmpty { return .nothing }
        return parts.count > 1 && parts.count == files.count ? .parts(parts) : .books(files)
    }

    /// Makes one file from the parts, with a chapter for each. The caller deletes it when done.
    static func join(_ parts: [URL], folderName: String) async throws -> URL {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ImportError.damaged
        }
        var chapters: [AudioManifest.Chapter] = []
        var title: String?, author: String?, artwork: Data?
        var end = CMTime.zero
        for url in parts {
            Coordinated.fetch(url)
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  let range = try? await source.load(.timeRange), range.duration.seconds > 0 else {
                // Leaving a part out quietly would lose a chapter.
                throw JoinError.part(url.lastPathComponent)
            }
            var name = url.deletingPathExtension().lastPathComponent
            for item in (try? await asset.load(.commonMetadata)) ?? [] {
                switch item.commonKey {
                case .commonKeyTitle?: if let v = try? await item.load(.stringValue), !v.isEmpty { name = v }
                case .commonKeyAlbumName?: if title == nil, let v = try? await item.load(.stringValue), !v.isEmpty { title = v }
                case .commonKeyArtist?, .commonKeyAuthor?: if author == nil, let v = try? await item.load(.stringValue), !v.isEmpty { author = v }
                case .commonKeyArtwork?: if artwork == nil { artwork = try? await item.load(.dataValue) }
                default: break
                }
            }
            try track.insertTimeRange(range, of: source, at: end)
            chapters.append(.init(title: name, start: end.seconds))
            end = end + range.duration
        }
        // Every part named the same (often the book's name): number them instead.
        if Set(chapters.map(\.title)).count == 1 {
            for i in chapters.indices { chapters[i].title = "Chapter \(i + 1)" }
        }

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { throw ImportError.damaged }
        func text(_ key: String, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key as NSString
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        var metadata = [text(AVMetadataKey.quickTimeMetadataKeyTitle.rawValue, title ?? folderName)]
        if let author { metadata.append(text(AVMetadataKey.quickTimeMetadataKeyAuthor.rawValue, author)) }
        metadata.append(text(chaptersKey, String(decoding: try JSONEncoder().encode(chapters), as: UTF8.self)))
        if let artwork {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = AVMetadataKey.quickTimeMetadataKeyArtwork.rawValue as NSString
            item.value = artwork as NSData
            item.dataType = (artwork.starts(with: [0x89, 0x50]) ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String
            metadata.append(item)
        }
        export.metadata = metadata
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        do {
            try await export.export(to: out, as: .mov)
        } catch {
            try? FileManager.default.removeItem(at: out)
            throw JoinError.failed
        }
        return out
    }

    /// The chapter list a joined file carries, if it's one of ours.
    static func chapters(in asset: AVAsset) async -> [AudioManifest.Chapter]? {
        for item in (try? await asset.load(.metadata)) ?? [] where (item.key as? String) == chaptersKey {
            guard let v = try? await item.load(.stringValue) else { continue }
            if let list = try? JSONDecoder().decode([AudioManifest.Chapter].self, from: Data(v.utf8)), !list.isEmpty { return list }
        }
        return nil
    }

    enum JoinError: LocalizedError {
        case part(String), failed
        var errorDescription: String? {
            switch self {
            case .part(let name): "“\(name)” couldn't be read, so the audiobook wasn't added. Check that file and try again."
            case .failed: "These files couldn't be joined into one audiobook. Your iPhone or iPad may be short of space."
            }
        }
    }
}
