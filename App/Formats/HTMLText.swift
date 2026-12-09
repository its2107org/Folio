import Foundation

/// Turns a chapter's HTML into plain text (for search, word counts, reading-time estimates and the
/// book assistant). Fast and forgiving: works on tidy EPUB XHTML and messy old Kindle HTML alike.
enum HTMLText {
    private static let blockTags: Set<String> = [
        "p", "div", "br", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr", "blockquote", "section",
        "article", "header", "footer", "pre", "hr", "dt", "dd", "figcaption", "table", "aside", "td",
        "mbp:pagebreak", "title"
    ]

    static func plainText(fromHTML html: String) -> String {
        var out = String()
        out.reserveCapacity(html.utf8.count / 2)
        var bodyStarted = !html.localizedCaseInsensitiveContains("<body")
        var skipUntil: String? = nil
        var i = html.startIndex
        let end = html.endIndex
        while i < end {
            let c = html[i]
            if c == "<" {
                guard let close = html[i...].firstIndex(of: ">") else { break }
                let tagBody = html[html.index(after: i)..<close]
                i = html.index(after: close)
                if tagBody.hasPrefix("!--") {
                    // Comment: skip to the end of it.
                    if !tagBody.hasSuffix("--"), let r = html[i...].range(of: "-->") { i = r.upperBound }
                    continue
                }
                let isClosing = tagBody.hasPrefix("/")
                let nameStart = isClosing ? tagBody.index(after: tagBody.startIndex) : tagBody.startIndex
                let name = tagBody[nameStart...].prefix { !$0.isWhitespace && $0 != "/" && $0 != ">" }.lowercased()
                if let skip = skipUntil {
                    if isClosing && name == skip { skipUntil = nil }
                    continue
                }
                if !isClosing && (name == "script" || name == "style" || name == "head") && !tagBody.hasSuffix("/") {
                    skipUntil = name
                    continue
                }
                if name == "body" { bodyStarted = true; continue }
                if !bodyStarted { continue }
                if blockTags.contains(name) {
                    if !out.hasSuffix("\n") { out.append("\n") }
                } else if name == "img" {
                    // Leave a gap so words on either side don't join.
                    if !out.hasSuffix(" ") { out.append(" ") }
                }
                continue
            }
            if skipUntil != nil || !bodyStarted { i = html.index(after: i); continue }
            if c == "&" {
                if let semi = html[i...].prefix(12).firstIndex(of: ";") {
                    let entity = String(html[html.index(after: i)..<semi])
                    if let decoded = decode(entity: entity) {
                        out.append(decoded)
                        i = html.index(after: semi)
                        continue
                    }
                }
                out.append("&")
                i = html.index(after: i)
                continue
            }
            if c.isWhitespace {
                if !(out.last?.isWhitespace ?? true) { out.append(" ") }
            } else {
                out.append(c)
            }
            i = html.index(after: i)
        }
        // Tidy: trim each line and drop empty runs.
        return out.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    static func wordCount(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for u in text.unicodeScalars {
            let isSpace = u == " " || u == "\n" || u == "\t" || u == "\r" || u.properties.isWhitespace
            if isSpace { inWord = false } else if !inWord { inWord = true; count += 1 }
        }
        return count
    }

    static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "mdash": "—", "ndash": "–", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“",
        "rdquo": "”", "copy": "©", "reg": "®", "trade": "™", "eacute": "é", "egrave": "è",
        "ecirc": "ê", "euml": "ë", "aacute": "á", "agrave": "à", "acirc": "â", "auml": "ä",
        "iacute": "í", "icirc": "î", "iuml": "ï", "oacute": "ó", "ocirc": "ô", "ouml": "ö",
        "uacute": "ú", "ucirc": "û", "uuml": "ü", "ccedil": "ç", "ntilde": "ñ", "szlig": "ß",
        "aelig": "æ", "oelig": "œ", "AElig": "Æ", "OElig": "Œ", "Eacute": "É", "Agrave": "À",
        "shy": "\u{00AD}", "thinsp": "\u{2009}", "ensp": "\u{2002}", "emsp": "\u{2003}",
        "middot": "·", "bull": "•", "deg": "°", "frac12": "½", "frac14": "¼", "frac34": "¾",
        "pound": "£", "euro": "€", "sect": "§", "para": "¶", "dagger": "†", "Dagger": "‡",
        "laquo": "«", "raquo": "»", "times": "×", "divide": "÷", "prime": "′", "Prime": "″",
        "zwj": "\u{200D}", "zwnj": "\u{200C}", "oslash": "ø", "Oslash": "Ø", "aring": "å", "Aring": "Å"
    ]

    static func decode(entity: String) -> String? {
        if entity.hasPrefix("#") {
            let body = entity.dropFirst()
            let value: UInt32?
            if body.hasPrefix("x") || body.hasPrefix("X") { value = UInt32(body.dropFirst(), radix: 16) }
            else { value = UInt32(body) }
            if let value, let scalar = Unicode.Scalar(value) { return String(Character(scalar)) }
            return nil
        }
        return named[entity]
    }

    /// XML only knows five named entities; swap the rest for numeric ones so the parser copes.
    static func replaceNamedEntitiesForXML(_ s: String) -> String {
        var out = s
        for (name, value) in named where !["amp", "lt", "gt", "quot", "apos"].contains(name) {
            if let scalar = value.unicodeScalars.first {
                out = out.replacingOccurrences(of: "&\(name);", with: "&#\(scalar.value);")
            }
        }
        return out
    }

    /// The first heading in a chapter, for books whose contents page is missing.
    static func firstHeading(inHTML html: String) -> String? {
        for tag in ["h1", "h2", "h3", "title"] {
            guard let open = html.range(of: "<\(tag)", options: .caseInsensitive),
                  let gt = html[open.upperBound...].firstIndex(of: ">"),
                  let close = html.range(of: "</\(tag)>", options: .caseInsensitive, range: gt..<html.endIndex) else { continue }
            let inner = String(html[html.index(after: gt)..<close.lowerBound])
            let text = plainText(fromHTML: inner).replacingOccurrences(of: "\n", with: " ")
            if !text.isEmpty && text.count < 120 { return text }
        }
        return nil
    }
}
