import Foundation

/// Unpacks an EPUB into a folder and reads its package (title, author, reading order, contents, cover).
enum EPUBUnpacker {
    static func unpack(source: URL, into dir: URL) throws -> (Publication, [String]) {
        let zip: ZipArchive
        do { zip = try ZipArchive(url: source) } catch { throw ImportError.damaged }

        if isDRMProtected(zip) { throw ImportError.drm }

        // Extract everything (a typical book is a few MB; reading straight from files is fastest later).
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let root = dir.standardizedFileURL.path
        for path in zip.orderedPaths {
            guard let entry = zip.entries[path], !entry.isDirectory else { continue }
            let clean = BookPath.normalise(path)
            guard !clean.isEmpty else { continue }
            let target = dir.appendingPathComponent(clean).standardizedFileURL
            guard target.path.hasPrefix(root) else { continue } // never write outside the book's folder
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? zip.read(entry) { try? data.write(to: target) }
        }

        // Find the package file.
        var opfPath: String?
        if let container = try? zip.read("META-INF/container.xml"), let x = XNode.parse(container) {
            opfPath = x.all("rootfile").first { ($0.attr("media-type") ?? "").contains("oebps-package") }?.attr("full-path")
                ?? x.first("rootfile")?.attr("full-path")
        }
        if opfPath == nil { opfPath = zip.orderedPaths.first { $0.lowercased().hasSuffix(".opf") } }
        guard let opfPath, let opfData = try? zip.read(opfPath), let opf = XNode.parse(opfData) else { throw ImportError.damaged }
        let opfDir = BookPath.normalise(opfPath)

        // Metadata.
        let metadata = opf.first("metadata")
        let title = metadata?.all("title").first?.allText.nonEmpty ?? source.deletingPathExtension().lastPathComponent
        let creators = metadata?.all("creator") ?? []
        let authors = creators.filter { ($0.attr("role") ?? "aut") == "aut" }.map(\.allText).filter { !$0.isEmpty }
        let author = (authors.isEmpty ? creators.map(\.allText) : authors).prefix(2).joined(separator: " & ")
        let language = metadata?.all("language").first?.allText.nonEmpty ?? "en"
        let description = metadata?.all("description").first?.allText.nonEmpty.map { HTMLText.plainText(fromHTML: $0) }
        let metas = metadata?.all("meta") ?? []
        let fixedLayout = metas.contains { $0.attr("property") == "rendition:layout" && $0.allText == "pre-paginated" }

        // Manifest.
        struct Item { let id, href, type, properties: String }
        var manifest: [String: Item] = [:]
        var items: [Item] = []
        for node in opf.first("manifest")?.childElements("item") ?? [] {
            guard let id = node.attr("id"), let href = node.attr("href") else { continue }
            let item = Item(id: id, href: BookPath.resolve(href, relativeTo: opfDir),
                            type: node.attr("media-type") ?? "", properties: node.attr("properties") ?? "")
            manifest[id] = item
            items.append(item)
        }

        // Reading order.
        let spineNode = opf.first("spine")
        let rtl = spineNode?.attr("page-progression-direction") == "rtl"
        var spine: [SpineItem] = []
        var texts: [String] = []
        var lenient: [String] = []
        for ref in spineNode?.childElements("itemref") ?? [] {
            guard let idref = ref.attr("idref"), let item = manifest[idref] else { continue }
            let lowerType = item.type.lowercased()
            guard lowerType.contains("html") || lowerType.contains("xml") || item.href.lowercased().hasSuffix("htm") || item.href.lowercased().hasSuffix("html") else { continue }
            let fileURL = dir.appendingPathComponent(item.href)
            var html = readText(fileURL)
            if tidy(&html, isXHTML: item.href.lowercased().hasSuffix("xhtml") || lowerType.contains("xhtml") && !item.href.lowercased().hasSuffix("html")) == false {
                lenient.append(item.href)
            }
            try? Data(html.utf8).write(to: fileURL)
            let text = HTMLText.plainText(fromHTML: html)
            spine.append(SpineItem(href: item.href, words: HTMLText.wordCount(text), characters: text.count,
                                   linear: ref.attr("linear") != "no", title: HTMLText.firstHeading(inHTML: html)))
            texts.append(text)
        }
        guard !spine.isEmpty else { throw ImportError.empty }

        // Contents page: EPUB 3 navigation document first, then the older NCX.
        var toc: [TOCEntry] = []
        var start: String?
        if let nav = items.first(where: { $0.properties.split(separator: " ").contains("nav") }),
           let data = try? Data(contentsOf: dir.appendingPathComponent(nav.href)), let x = XNode.parse(data) {
            let navs = x.all("nav")
            let tocNav = navs.first { ($0.attr("type") ?? "").contains("toc") } ?? navs.first
            if let list = tocNav?.first("ol") { readNavList(list, level: 0, base: nav.href, into: &toc) }
            if let marks = navs.first(where: { ($0.attr("type") ?? "").contains("landmarks") }),
               let a = marks.all("a").first(where: { ($0.attr("type") ?? "").split(separator: " ").contains { $0 == "bodymatter" } }),
               let href = a.attr("href") {
                start = BookPath.resolve(href, relativeTo: nav.href)
            }
        }
        if start == nil, let guide = opf.first("guide"),
           let ref = guide.childElements("reference").first(where: { ["text", "start"].contains(($0.attr("type") ?? "").lowercased()) }),
           let href = ref.attr("href") {
            start = BookPath.resolve(href, relativeTo: opfDir)
        }
        if toc.isEmpty {
            let ncxItem = spineNode?.attr("toc").flatMap { manifest[$0] }
                ?? items.first { $0.type.contains("ncx") || $0.href.lowercased().hasSuffix(".ncx") }
            if let ncxItem, let data = try? Data(contentsOf: dir.appendingPathComponent(ncxItem.href)), let x = XNode.parse(data),
               let navMap = x.first("navmap") {
                readNavPoints(navMap, level: 0, base: ncxItem.href, into: &toc)
            }
        }

        // Cover.
        var cover: String?
        if let c = items.first(where: { $0.properties.split(separator: " ").contains("cover-image") }) { cover = c.href }
        if cover == nil, let id = metas.first(where: { $0.attr("name") == "cover" })?.attr("content") {
            if let c = manifest[id], c.type.hasPrefix("image") { cover = c.href }
            else { cover = items.first { $0.type.hasPrefix("image") && $0.href.lowercased().contains(id.lowercased()) }?.href }
        }
        if cover == nil {
            cover = items.first { $0.type.hasPrefix("image") && ($0.id.lowercased().contains("cover") || $0.href.lowercased().contains("cover")) }?.href
        }
        if cover == nil, let guide = opf.first("guide"),
           let ref = guide.childElements("reference").first(where: { ($0.attr("type") ?? "").lowercased() == "cover" }),
           let href = ref.attr("href") {
            let page = BookPath.resolve(href, relativeTo: opfDir).components(separatedBy: "#")[0]
            let html = readText(dir.appendingPathComponent(page))
            if let src = firstImageSource(in: html) { cover = BookPath.resolve(src, relativeTo: page) }
        }
        if cover == nil, let first = spine.first {
            // Many books open with a page that is just the cover picture.
            let html = readText(dir.appendingPathComponent(first.href))
            if first.words < 30, let src = firstImageSource(in: html) { cover = BookPath.resolve(src, relativeTo: first.href) }
        }

        var publication = Publication(title: title, author: author, language: language, summary: description,
                                      spine: spine, toc: toc, coverPath: cover, rightToLeft: rtl, fixedLayout: fixedLayout)
        publication.lenientFiles = lenient.isEmpty ? nil : lenient
        if let start, let i = publication.spineIndex(forHref: start), i > 0, i < max(2, spine.count / 2) { publication.start = start }
        for i in publication.toc.indices { publication.toc[i].spineIndex = publication.spineIndex(forHref: publication.toc[i].href) }
        if publication.toc.isEmpty { publication.toc = BookTOC.fallback(for: publication) }
        return (publication, texts)
    }

    /// Makes a chapter safe to show. Returns false if it isn't tidy XHTML (it'll be shown as ordinary HTML).
    static func tidy(_ html: inout String, isXHTML: Bool) -> Bool {
        let fixed = HTMLText.replaceNamedEntitiesForXML(html)
        if fixed != html { html = fixed }
        guard isXHTML else {
            html = KindleHTML.expandSelfClosing(html)
            return false
        }
        let parser = XMLParser(data: Data(html.utf8))
        parser.shouldResolveExternalEntities = false
        if parser.parse() { return true }
        html = KindleHTML.expandSelfClosing(html)
        return false
    }

    static func isDRMProtected(_ zip: ZipArchive) -> Bool {
        if zip.contains("META-INF/rights.xml") { return true }
        guard let data = try? zip.read("META-INF/encryption.xml"), let x = XNode.parse(data) else { return false }
        let fontObfuscation = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]
        let methods = x.all("encryptionmethod").compactMap { $0.attr("Algorithm") }
        return methods.contains { !fontObfuscation.contains($0) }
    }

    private static func readNavList(_ ol: XNode, level: Int, base: String, into toc: inout [TOCEntry]) {
        for li in ol.childElements("li") {
            let link = li.childElements("a").first ?? li.first("a")
            let label = (link ?? li.childElements("span").first)?.allText ?? ""
            if let href = link?.attr("href"), !label.isEmpty {
                toc.append(TOCEntry(id: toc.count, title: label, href: BookPath.resolve(href, relativeTo: base), level: level))
            }
            if let sub = li.childElements("ol").first { readNavList(sub, level: level + 1, base: base, into: &toc) }
        }
    }

    private static func readNavPoints(_ node: XNode, level: Int, base: String, into toc: inout [TOCEntry]) {
        for point in node.childElements("navpoint") {
            let label = point.first("navlabel")?.allText ?? ""
            if let src = point.first("content")?.attr("src"), !label.isEmpty {
                toc.append(TOCEntry(id: toc.count, title: label, href: BookPath.resolve(src, relativeTo: base), level: level))
            }
            readNavPoints(point, level: level + 1, base: base, into: &toc)
        }
    }

    static func readText(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? ""
    }

    static func firstImageSource(in html: String) -> String? {
        let pattern = #"<(?:img[^>]+src|image[^>]+(?:xlink:)?href)\s*=\s*["']([^"']+)["']"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        return String(html[r])
    }
}

enum BookTOC {
    /// When a book has no contents page, list its chapters by their first heading.
    static func fallback(for p: Publication) -> [TOCEntry] {
        var out: [TOCEntry] = []
        for (i, item) in p.spine.enumerated() where item.linear && item.words > 0 {
            out.append(TOCEntry(id: out.count, title: item.title ?? "Section \(out.count + 1)", href: item.href, level: 0, spineIndex: i))
        }
        return out
    }
}

extension String {
    var nonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
