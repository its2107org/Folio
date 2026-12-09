import SwiftUI
import UIKit

/// Decoded covers kept in memory so scrolling the library never waits on the disk.
@MainActor
final class CoverCache {
    static let shared = CoverCache()
    private let cache = NSCache<NSString, UIImage>()
    init() { cache.countLimit = 300 }

    func cached(_ id: String, large: Bool) -> UIImage? { cache.object(forKey: key(id, large)) }

    func load(_ id: String, large: Bool) async -> UIImage? {
        if let hit = cached(id, large: large) { return hit }
        let url = large ? Store.coverURL(id) : Store.thumbURL(id)
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let img = UIImage(contentsOfFile: url.path) else { return nil }
            return img.preparingForDisplay() ?? img
        }.value
        if let image { cache.setObject(image, forKey: key(id, large)) }
        return image
    }

    func forget(_ id: String) {
        cache.removeObject(forKey: key(id, true))
        cache.removeObject(forKey: key(id, false))
    }

    private func key(_ id: String, _ large: Bool) -> NSString { "\(id)-\(large ? "L" : "S")" as NSString }
}

/// A book's cover, or a neat type-set one when the book has none.
struct CoverView: View {
    let record: BookRecord
    var large = false
    @State private var loaded: (id: String, image: UIImage)?

    init(record: BookRecord, large: Bool = false) {
        self.record = record
        self.large = large
        if record.hasCover, let hit = CoverCache.shared.cached(record.id, large: large) {
            _loaded = State(initialValue: (record.id, hit))
        }
    }

    /// Only ever this book's picture, even when the view is reused for another book.
    private var image: UIImage? {
        guard record.hasCover, let loaded, loaded.id == record.id else { return nil }
        return loaded.image
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                GeneratedCover(title: record.title, author: record.author, isAudio: record.isAudio)
            }
        }
        .aspectRatio(record.isAudio ? 1 : 2 / 3, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: large ? 10 : 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: large ? 10 : 5, style: .continuous).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
        .task(id: record.id) {
            guard record.hasCover, image == nil else { return }
            let id = record.id
            if let img = await CoverCache.shared.load(id, large: large), id == record.id { loaded = (id, img) }
        }
        .accessibilityHidden(true)
    }
}

struct GeneratedCover: View {
    let title: String
    let author: String
    var isAudio = false

    var body: some View {
        let (bg, fg) = CoverPalette.pair(for: title)
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                Color(hex: bg)
                VStack(spacing: w * 0.06) {
                    Rectangle().fill(Color(hex: fg).opacity(0.5)).frame(width: w * 0.22, height: max(1, w * 0.008))
                    Text(title)
                        .font(.custom("EBGaramond-Regular", size: w * 0.13))
                        .multilineTextAlignment(.center)
                        .lineLimit(5)
                        .minimumScaleFactor(0.5)
                    if !author.isEmpty {
                        Text(author.uppercased())
                            .font(.system(size: w * 0.055, weight: .medium))
                            .tracking(w * 0.006)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .minimumScaleFactor(0.6)
                            .opacity(0.8)
                    }
                    Rectangle().fill(Color(hex: fg).opacity(0.5)).frame(width: w * 0.22, height: max(1, w * 0.008))
                }
                .foregroundStyle(Color(hex: fg))
                .padding(w * 0.1)
                if isAudio {
                    Image(systemName: "headphones").font(.system(size: w * 0.08)).foregroundStyle(Color(hex: fg).opacity(0.7))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(w * 0.06)
                }
            }
        }
    }
}
