import Foundation

/// Unpacks DRM-free Kindle books (.mobi, .azw, .azw3) into ordinary web pages the reader can show.
/// Handles both the old Mobipocket layout and Amazon's newer KF8 layout (including files that hold both).
enum MOBIUnpacker {
    static func unpack(source: URL, into dir: URL) throws -> (Publication, [String], BookFormat) {
        let data: Data
        do { data = try Data(contentsOf: source, options: .mappedIfSafe) } catch { throw ImportError.damaged }
        let bytes = [UInt8](data)
        if bytes.count > 8, bytes[0] == 0xEA, bytes[1] == 0x44, bytes[2] == 0x52, bytes[3] == 0x4D { throw ImportError.kfx } // "\xEADRMION" KFX container
        let db = try PalmDB(bytes: bytes)
        guard db.count > 1 else { throw ImportError.damaged }
        let type = String(bytes: bytes[60..<68], encoding: .ascii) ?? ""
        guard type == "BOOKMOBI" || type == "TEXtREAd" else {
            if String(bytes: bytes[0..<min(8, bytes.count)], encoding: .ascii)?.hasPrefix("CONT") == true { throw ImportError.kfx }
            throw ImportError.damaged
        }

        let first = try MobiHeader(record: db.record(0), base: 0)
        if first.encryption != 0 { throw ImportError.drm }

        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("text"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("res"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("styles"), withIntermediateDirectories: true)

        // Pick the newer KF8 part when there is one.
        var header = first
        var isKF8 = first.version >= 8
        if !isKF8, let boundary = first.exth[121]?.uint32, boundary != 0xFFFFFFFF, Int(boundary) < db.count,
           let kf8 = try? MobiHeader(record: db.record(Int(boundary)), base: Int(boundary)), kf8.version >= 8 {
            header = kf8
            isKF8 = true
        }
        let firstResource = Int(first.firstImage)

        // Pictures (and embedded fonts) are shared records; write each out once.
        let resources = writeResources(db: db, from: firstResource, to: header.base > 0 ? header.base : db.count, dir: dir)

        let rawML = try decompressText(db: db, header: header)
        guard !rawML.isEmpty else { throw ImportError.empty }

        let title = header.exthString(503, encoding: header.encoding)?.nonEmpty
            ?? header.fullName(encoding: header.encoding)?.nonEmpty
            ?? source.deletingPathExtension().lastPathComponent
        let authors = header.exthStrings(100, encoding: header.encoding)
        let language = header.exthString(524, encoding: header.encoding)?.nonEmpty ?? "en"
        let description = header.exthString(103, encoding: header.encoding).map { HTMLText.plainText(fromHTML: $0) }
        var coverPath: String?
        if let offset = first.exth[201]?.uint32 ?? header.exth[201]?.uint32, offset != 0xFFFFFFFF {
            coverPath = resources[Int(offset) + 1]
        }
        if coverPath == nil, let thumb = first.exth[202]?.uint32, thumb != 0xFFFFFFFF { coverPath = resources[Int(thumb) + 1] }

        var publication: Publication
        var texts: [String]
        if isKF8 {
            (publication, texts) = try KF8Builder(db: db, header: header, rawML: rawML, resources: resources, dir: dir).build()
        } else {
            (publication, texts) = try MOBI6Builder(db: db, header: header, rawML: rawML, resources: resources, dir: dir).build()
        }
        publication.title = title
        publication.author = authors.prefix(2).joined(separator: " & ")
        publication.language = language
        publication.summary = description?.nonEmpty
        publication.coverPath = coverPath
        guard !publication.spine.isEmpty, publication.totalWords > 0 else { throw ImportError.empty }
        for i in publication.toc.indices { publication.toc[i].spineIndex = publication.spineIndex(forHref: publication.toc[i].href) }
        if publication.toc.isEmpty { publication.toc = BookTOC.fallback(for: publication) }
        let format: BookFormat = isKF8 ? .azw3 : .mobi
        return (publication, texts, format)
    }

    // MARK: - Text

    static func decompressText(db: PalmDB, header: MobiHeader) throws -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(Int(header.textLength) + 4096)
        var huff: HuffCDIC?
        if header.compression == 17480 {
            huff = try HuffCDIC(db: db, header: header)
        }
        let count = Int(header.recordCount)
        for i in 1...max(1, count) {
            let index = header.base + i
            guard index < db.count else { break }
            var record = db.record(index)
            let trailing = trailingSize(record, flags: header.extraFlags)
            if trailing > 0 && trailing <= record.count { record.removeLast(trailing) }
            switch header.compression {
            case 1: out.append(contentsOf: record)
            case 2: out.append(contentsOf: palmDOC(record))
            case 17480:
                guard let huff else { throw ImportError.damaged }
                out.append(contentsOf: try huff.unpack(record))
            default: throw ImportError.damaged
            }
        }
        if out.count > Int(header.textLength) && header.textLength > 0 { out.removeLast(out.count - Int(header.textLength)) }
        return out
    }

    static func trailingSize(_ r: [UInt8], flags: UInt16) -> Int {
        func entry(_ size: Int) -> Int {
            var bitpos = 0, result = 0, size = size
            guard size > 0 else { return 0 }
            while true {
                let v = Int(r[size - 1])
                result |= (v & 0x7F) << bitpos
                bitpos += 7
                size -= 1
                if (v & 0x80) != 0 || bitpos >= 28 || size == 0 { return result }
            }
        }
        var num = 0
        var test = flags >> 1
        while test != 0 {
            if test & 1 != 0 { num += entry(r.count - num) }
            test >>= 1
        }
        if flags & 1 != 0, r.count - num - 1 >= 0 {
            num += Int(r[r.count - num - 1] & 0x3) + 1
        }
        return num
    }

    static func palmDOC(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(4096 + 64)
        var i = 0
        let n = input.count
        while i < n {
            let c = input[i]; i += 1
            if c >= 1 && c <= 8 {
                let end = min(n, i + Int(c))
                out.append(contentsOf: input[i..<end])
                i = end
            } else if c < 0x80 {
                out.append(c)
            } else if c >= 0xC0 {
                out.append(0x20)
                out.append(c ^ 0x80)
            } else {
                guard i < n else { break }
                let pair = (Int(c) << 8) | Int(input[i]); i += 1
                let distance = (pair >> 3) & 0x7FF
                let length = (pair & 7) + 3
                guard distance > 0, distance <= out.count else { continue }
                var from = out.count - distance
                for _ in 0..<length { out.append(out[from]); from += 1 }
            }
        }
        return out
    }

    // MARK: - Resources

    /// Writes pictures and fonts to res/<n>.<ext>, keyed by their 1-based number.
    static func writeResources(db: PalmDB, from start: Int, to end: Int, dir: URL) -> [Int: String] {
        var map: [Int: String] = [:]
        guard start > 0, start < db.count else { return map }
        for index in start..<min(end, db.count) {
            let r = db.record(index)
            guard r.count > 4 else { continue }
            let number = index - start + 1
            var ext: String?
            var payload = r
            if r[0] == 0xFF && r[1] == 0xD8 { ext = "jpg" }
            else if r[0] == 0x89 && r[1] == 0x50 && r[2] == 0x4E && r[3] == 0x47 { ext = "png" }
            else if r[0] == 0x47 && r[1] == 0x49 && r[2] == 0x46 { ext = "gif" }
            else if r[0] == 0x42 && r[1] == 0x4D { ext = "bmp" }
            else if r.starts(with: Array("FONT".utf8)), let font = decodeFont(r) { payload = font.data; ext = font.ext }
            else if r.starts(with: Array("<svg".utf8)) || r.starts(with: Array("<?xml".utf8)) { ext = "svg" }
            guard let ext else { continue }
            let name = "res/\(number).\(ext)"
            try? Data(payload).write(to: dir.appendingPathComponent(name))
            map[number] = name
        }
        return map
    }

    static func decodeFont(_ r: [UInt8]) -> (data: [UInt8], ext: String)? {
        guard r.count > 24 else { return nil }
        let b = Bytes(r)
        let usize = Int(b.u32(4)), flags = b.u32(8), dstart = Int(b.u32(12)), xorLen = Int(b.u32(16)), xorStart = Int(b.u32(20))
        guard dstart < r.count else { return nil }
        var font = Array(r[dstart...])
        if flags & 2 != 0, xorLen > 0, xorStart + xorLen <= r.count {
            let key = Array(r[xorStart..<(xorStart + xorLen)])
            for n in 0..<min(font.count, 1040) { font[n] ^= key[n % xorLen] }
        }
        if flags & 1 != 0 {
            guard let inflated = try? ZipArchive.zlibInflate(Data(font), expected: usize) else { return nil }
            font = [UInt8](inflated)
        }
        guard font.count > 4 else { return nil }
        let head = Array(font[0..<4])
        if head == [0, 1, 0, 0] || head == Array("true".utf8) || head == Array("ttcf".utf8) { return (font, "ttf") }
        if head == Array("OTTO".utf8) { return (font, "otf") }
        return nil
    }
}

// MARK: - Low-level reading

struct Bytes {
    let b: [UInt8]
    init(_ b: [UInt8]) { self.b = b }
    func u8(_ o: Int) -> UInt8 { o < b.count ? b[o] : 0 }
    func u16(_ o: Int) -> UInt16 { o + 2 <= b.count ? UInt16(b[o]) << 8 | UInt16(b[o + 1]) : 0 }
    func u32(_ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }
}

struct PalmDB {
    let bytes: [UInt8]
    let offsets: [Int]
    var count: Int { offsets.count }

    init(bytes: [UInt8]) throws {
        guard bytes.count >= 78 else { throw ImportError.damaged }
        self.bytes = bytes
        let b = Bytes(bytes)
        let n = Int(b.u16(76))
        var offsets: [Int] = []
        for i in 0..<n {
            let o = Int(b.u32(78 + i * 8))
            guard o <= bytes.count else { break }
            offsets.append(o)
        }
        self.offsets = offsets
    }

    func record(_ i: Int) -> [UInt8] {
        guard i >= 0, i < offsets.count else { return [] }
        let start = offsets[i]
        let end = i + 1 < offsets.count ? offsets[i + 1] : bytes.count
        guard start <= end, end <= bytes.count else { return [] }
        return Array(bytes[start..<end])
    }
}

struct MobiHeader {
    struct ExthValue {
        let data: [UInt8]
        var uint32: UInt32? { data.count >= 4 ? Bytes(data).u32(0) : nil }
    }

    let base: Int
    let compression: UInt16
    let textLength: UInt32
    let recordCount: UInt16
    let encryption: UInt16
    let headerLength: UInt32
    let encodingCode: UInt32
    let version: UInt32
    let firstImage: UInt32
    let huffOffset: UInt32
    let huffCount: UInt32
    let extraFlags: UInt16
    let fdstIndex: UInt32
    let ncxIndex: UInt32
    let fragmentIndex: UInt32
    let skeletonIndex: UInt32
    let fullNameOffset: UInt32
    let fullNameLength: UInt32
    let record0: [UInt8]
    var exth: [UInt32: ExthValue] = [:]
    var exthAll: [(UInt32, ExthValue)] = []

    var encoding: String.Encoding { encodingCode == 65001 ? .utf8 : .windowsCP1252 }

    init(record r: [UInt8], base: Int) throws {
        let b = Bytes(r)
        self.base = base
        record0 = r
        compression = b.u16(0)
        textLength = b.u32(4)
        recordCount = b.u16(8)
        encryption = b.u16(12)
        let hasMobi = r.count >= 20 && String(bytes: r[16..<20], encoding: .ascii) == "MOBI"
        headerLength = hasMobi ? b.u32(20) : 0
        encodingCode = hasMobi ? b.u32(28) : 1252
        version = hasMobi ? b.u32(36) : 1
        fullNameOffset = hasMobi ? b.u32(84) : 0
        fullNameLength = hasMobi ? b.u32(88) : 0
        firstImage = hasMobi ? b.u32(108) : 0xFFFFFFFF
        huffOffset = hasMobi ? b.u32(112) : 0
        huffCount = hasMobi ? b.u32(116) : 0
        let exthFlags = hasMobi ? b.u32(128) : 0
        extraFlags = (hasMobi && headerLength >= 0xE4) ? b.u16(0xF2) : 0
        fdstIndex = (hasMobi && version >= 8) ? b.u32(0xC0) : 0xFFFFFFFF
        ncxIndex = (hasMobi && headerLength >= 0xE8) ? b.u32(0xF4) : 0xFFFFFFFF
        fragmentIndex = (hasMobi && version >= 8) ? b.u32(0xF8) : 0xFFFFFFFF
        skeletonIndex = (hasMobi && version >= 8) ? b.u32(0xFC) : 0xFFFFFFFF
        if hasMobi && exthFlags & 0x40 != 0 {
            var p = 16 + Int(headerLength)
            if p + 12 <= r.count, String(bytes: r[p..<(p + 4)], encoding: .ascii) == "EXTH" {
                let count = Int(b.u32(p + 8))
                p += 12
                for _ in 0..<count {
                    guard p + 8 <= r.count else { break }
                    let type = b.u32(p), len = Int(b.u32(p + 4))
                    guard len >= 8, p + len <= r.count else { break }
                    let value = ExthValue(data: Array(r[(p + 8)..<(p + len)]))
                    if exth[type] == nil { exth[type] = value }
                    exthAll.append((type, value))
                    p += len
                }
            }
        }
    }

    func exthString(_ type: UInt32, encoding: String.Encoding) -> String? {
        guard let v = exth[type] else { return nil }
        return String(bytes: v.data, encoding: encoding) ?? String(bytes: v.data, encoding: .windowsCP1252)
    }

    func exthStrings(_ type: UInt32, encoding: String.Encoding) -> [String] {
        exthAll.filter { $0.0 == type }.compactMap { String(bytes: $0.1.data, encoding: encoding)?.nonEmpty }
    }

    func fullName(encoding: String.Encoding) -> String? {
        let start = Int(fullNameOffset), len = Int(fullNameLength)
        guard len > 0, start + len <= record0.count else { return nil }
        return String(bytes: record0[start..<(start + len)], encoding: encoding)
    }

    /// Finds a record by an index number from the header, allowing for KF8 parts that count from their own start.
    func recordIndex(_ value: UInt32, in db: PalmDB, magic: String) -> Int? {
        guard value != 0xFFFFFFFF else { return nil }
        let magicBytes = Array(magic.utf8)
        for candidate in [base + Int(value), Int(value)] where candidate >= 0 && candidate < db.count {
            if db.record(candidate).starts(with: magicBytes) { return candidate }
        }
        return nil
    }
}

// MARK: - Amazon's HUFF/CDIC compression

final class HuffCDIC {
    private var dict1: [(codelen: Int, term: Bool, maxcode: UInt64)] = []
    private var mincode: [UInt64] = []
    private var maxcode: [UInt64] = []
    private var dictionary: [(bytes: [UInt8], done: Bool)?] = []

    init(db: PalmDB, header: MobiHeader) throws {
        guard let huffIndex = header.recordIndex(header.huffOffset, in: db, magic: "HUFF") else { throw ImportError.damaged }
        try loadHuff(db.record(huffIndex))
        for i in 1..<max(1, Int(header.huffCount)) {
            try loadCDIC(db.record(huffIndex + i))
        }
    }

    private func loadHuff(_ h: [UInt8]) throws {
        let b = Bytes(h)
        guard h.count > 24, Array(h[0..<8]) == Array("HUFF".utf8) + [0, 0, 0, 0x18] else { throw ImportError.damaged }
        let off1 = Int(b.u32(8)), off2 = Int(b.u32(12))
        for i in 0..<256 {
            let v = b.u32(off1 + i * 4)
            let codelen = Int(v & 0x1F)
            let term = (v & 0x80) != 0
            let mc = UInt64(v >> 8)
            let maxc = codelen == 0 ? 0 : ((mc + 1) << UInt64(32 - codelen)) &- 1
            dict1.append((codelen, term, maxc))
        }
        mincode = [0]
        maxcode = [0]
        for codelen in 1...32 {
            let mn = UInt64(b.u32(off2 + (codelen - 1) * 8))
            let mx = UInt64(b.u32(off2 + (codelen - 1) * 8 + 4))
            mincode.append(mn << UInt64(32 - codelen))
            maxcode.append(((mx + 1) << UInt64(32 - codelen)) &- 1)
        }
    }

    private func loadCDIC(_ c: [UInt8]) throws {
        let b = Bytes(c)
        guard c.count > 16, Array(c[0..<8]) == Array("CDIC".utf8) + [0, 0, 0, 0x10] else { throw ImportError.damaged }
        let phrases = Int(b.u32(8)), bits = Int(b.u32(12))
        let n = min(1 << bits, phrases - dictionary.count)
        guard n > 0 else { return }
        for i in 0..<n {
            let off = Int(b.u16(16 + i * 2))
            let blen = Int(b.u16(16 + off))
            let start = 18 + off
            let end = min(c.count, start + (blen & 0x7FFF))
            let slice = start <= end ? Array(c[start..<end]) : []
            dictionary.append((slice, (blen & 0x8000) != 0))
        }
    }

    func unpack(_ input: [UInt8], depth: Int = 0) throws -> [UInt8] {
        guard depth < 32 else { throw ImportError.damaged }
        var bitsLeft = input.count * 8
        let data = input + [UInt8](repeating: 0, count: 8)
        func q(_ pos: Int) -> UInt64 {
            var v: UInt64 = 0
            for k in 0..<8 { v = (v << 8) | UInt64(data[pos + k]) }
            return v
        }
        var pos = 0
        var x = q(pos)
        var n = 32
        var out: [UInt8] = []
        while true {
            if n <= 0 {
                pos += 4
                guard pos + 8 <= data.count else { break }
                x = q(pos)
                n += 32
            }
            let code = (x >> UInt64(n)) & 0xFFFF_FFFF
            var (codelen, term, maxc) = dict1[Int(code >> 24)]
            if !term {
                while codelen < 32 && code < mincode[codelen] { codelen += 1 }
                maxc = maxcode[codelen]
            }
            guard codelen > 0 else { throw ImportError.damaged }
            n -= codelen
            bitsLeft -= codelen
            if bitsLeft < 0 { break }
            let r = Int((maxc &- code) >> UInt64(32 - codelen))
            guard r >= 0, r < dictionary.count, let entry = dictionary[r] else { throw ImportError.damaged }
            if entry.done {
                out.append(contentsOf: entry.bytes)
            } else {
                dictionary[r] = nil
                let expanded = try unpack(entry.bytes, depth: depth + 1)
                dictionary[r] = (expanded, true)
                out.append(contentsOf: expanded)
            }
        }
        return out
    }
}

// MARK: - Kindle index tables (contents, KF8 file layout)

struct MobiIndex {
    struct Entry { let text: [UInt8]; let tags: [Int: [Int]] }
    var entries: [Entry] = []
    var cncx: [Int: [UInt8]] = [:]

    init?(db: PalmDB, header: MobiHeader, index value: UInt32) {
        guard let idx = header.recordIndex(value, in: db, magic: "INDX") else { return nil }
        let main = db.record(idx)
        let mb = Bytes(main)
        let headerLength = Int(mb.u32(4))
        let count = Int(mb.u32(24))       // number of entry records
        let nctoc = Int(mb.u32(52))       // number of text (CNCX) records
        // Text records follow the entry records.
        var recOff = 0
        for j in 0..<nctoc {
            let c = db.record(idx + count + 1 + j)
            var o = 0
            while o < c.count {
                if c[o] == 0 { break }
                let start = o
                let (consumed, len) = MobiIndex.vwi(c, o)
                o += consumed
                let end = min(c.count, o + len)
                cncx[start + recOff] = Array(c[o..<end])
                o = end
            }
            recOff += 0x10000
        }
        // Tag layout.
        var controlBytes = 0
        var tagTable: [(tag: Int, perEntry: Int, mask: Int, end: Int)] = []
        if headerLength + 12 <= main.count, String(bytes: main[headerLength..<(headerLength + 4)], encoding: .ascii) == "TAGX" {
            let firstEntry = Int(mb.u32(headerLength + 4))
            controlBytes = Int(mb.u32(headerLength + 8))
            var i = 12
            while i < firstEntry {
                let p = headerLength + i
                guard p + 3 < main.count else { break }
                tagTable.append((Int(main[p]), Int(main[p + 1]), Int(main[p + 2]), Int(main[p + 3])))
                i += 4
            }
        }
        for i in (idx + 1)..<(idx + 1 + count) {
            let d = db.record(i)
            let db32 = Bytes(d)
            guard d.count > 28, String(bytes: d[0..<4], encoding: .ascii) == "INDX" else { continue }
            let idxtPos = Int(db32.u32(20))
            let entryCount = Int(db32.u32(24))
            var positions: [Int] = []
            for j in 0..<entryCount { positions.append(Int(db32.u16(idxtPos + 4 + 2 * j))) }
            positions.append(idxtPos)
            for j in 0..<entryCount {
                let start = positions[j], end = positions[j + 1]
                guard start < d.count, start < end else { continue }
                let textLength = Int(d[start])
                let textEnd = min(d.count, start + 1 + textLength)
                let text = Array(d[(start + 1)..<textEnd])
                let tags = MobiIndex.tagMap(controlBytes: controlBytes, table: tagTable, data: d, start: textEnd, end: end)
                entries.append(Entry(text: text, tags: tags))
            }
        }
    }

    static func vwi(_ d: [UInt8], _ offset: Int) -> (Int, Int) {
        var value = 0, consumed = 0
        while offset + consumed < d.count {
            let v = Int(d[offset + consumed])
            consumed += 1
            value = (value << 7) | (v & 0x7F)
            if v & 0x80 != 0 { break }
        }
        return (consumed, value)
    }

    static func tagMap(controlBytes: Int, table: [(tag: Int, perEntry: Int, mask: Int, end: Int)], data d: [UInt8], start: Int, end: Int) -> [Int: [Int]] {
        var found: [(tag: Int, count: Int?, bytes: Int?, perEntry: Int)] = []
        var controlIndex = 0
        var dataStart = start + controlBytes
        for t in table {
            if t.end == 1 { controlIndex += 1; continue }
            guard start + controlIndex < d.count else { break }
            let cbyte = Int(d[start + controlIndex])
            var value = cbyte & t.mask
            guard value != 0 else { continue }
            if value == t.mask {
                if t.mask.nonzeroBitCount > 1 {
                    let (consumed, v) = vwi(d, dataStart)
                    dataStart += consumed
                    found.append((t.tag, nil, v, t.perEntry))
                } else {
                    found.append((t.tag, 1, nil, t.perEntry))
                }
            } else {
                var mask = t.mask
                while mask & 1 == 0 { mask >>= 1; value >>= 1 }
                found.append((t.tag, value, nil, t.perEntry))
            }
        }
        var map: [Int: [Int]] = [:]
        for f in found {
            var values: [Int] = []
            if let count = f.count {
                for _ in 0..<(count * max(1, f.perEntry)) {
                    guard dataStart < end else { break }
                    let (consumed, v) = vwi(d, dataStart)
                    dataStart += consumed
                    values.append(v)
                }
            } else if let total = f.bytes {
                var used = 0
                while used < total && dataStart < end {
                    let (consumed, v) = vwi(d, dataStart)
                    dataStart += consumed
                    used += consumed
                    values.append(v)
                }
            }
            map[f.tag] = values
        }
        return map
    }
}

enum Base32 {
    static func decode(_ s: Substring) -> Int {
        var v = 0
        for ch in s.uppercased() {
            guard let d = Int(String(ch), radix: 32) else { return 0 }
            v = v * 32 + d
        }
        return v
    }
}

// MARK: - Shared helpers for both builders

enum KindleHTML {
    /// If `pos` falls inside a tag, moves it to just after that tag.
    static func safeInsertPosition(_ b: [UInt8], _ pos: Int) -> Int {
        var p = min(max(0, pos), b.count)
        var i = p - 1
        var insideTag = false
        while i >= 0 && p - i < 4096 {
            if b[i] == UInt8(ascii: ">") { break }
            if b[i] == UInt8(ascii: "<") { insideTag = true; break }
            i -= 1
        }
        if insideTag {
            var j = p
            while j < b.count && b[j] != UInt8(ascii: ">") { j += 1 }
            p = min(b.count, j + 1)
        }
        return p
    }

    static func insert(_ s: String, into b: inout [UInt8], at pos: Int) {
        b.insert(contentsOf: Array(s.utf8), at: min(pos, b.count))
    }

    static func decode(_ b: [UInt8], _ encoding: String.Encoding) -> String {
        if encoding == .utf8 { return String(decoding: b, as: UTF8.self) }
        return String(bytes: b, encoding: encoding) ?? String(decoding: b, as: UTF8.self)
    }

    static func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }

    /// Replaces every match of `re` in `s` with the result of `f`.
    static func replace(_ s: String, _ re: NSRegularExpression, _ f: ([String]) -> String?) -> String {
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            var groups: [String] = []
            for g in 0..<m.numberOfRanges {
                let r = m.range(at: g)
                groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            guard let replacement = f(groups) else { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += replacement
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// In ordinary HTML, "<a id='x'/>" isn't closed, which would swallow the text after it. Close such tags properly.
    static func expandSelfClosing(_ s: String) -> String {
        s.replacingOccurrences(of: #"<(a|div|span|p|i|b|em|strong|section|td|li|h[1-6])(\s[^<>]*?)?\s*/>"#,
                               with: "<$1$2></$1>", options: [.regularExpression, .caseInsensitive])
    }

    static func resourceName(_ number: Int, _ resources: [Int: String]) -> String? {
        resources[number].map { "../" + $0 }
    }
}

// MARK: - Old Mobipocket books

struct MOBI6Builder {
    let db: PalmDB
    let header: MobiHeader
    let rawML: [UInt8]
    let resources: [Int: String]
    let dir: URL

    func build() throws -> (Publication, [String]) {
        var raw = rawML
        let latin = String(decoding: raw.map { $0 < 0x80 ? $0 : UInt8(ascii: "?") }, as: UTF8.self) // positions only

        // 1. Every place something links to gets an anchor, so links and the contents page work.
        var targets = Set<Int>()
        let fileposRE = KindleHTML.regex(#"filepos\s*=\s*["']?0*(\d+)"#)
        let ns = latin as NSString
        for m in fileposRE.matches(in: latin, range: NSRange(location: 0, length: ns.length)) {
            if let v = Int(ns.substring(with: m.range(at: 1))) { targets.insert(v) }
        }
        var tocRaw: [(title: String, pos: Int, level: Int)] = []
        if let index = MobiIndex(db: db, header: header, index: header.ncxIndex) {
            for e in index.entries {
                guard let pos = e.tags[1]?.first else { continue }
                let title = e.tags[3]?.first.flatMap { index.cncx[$0] }.map { KindleHTML.decode($0, header.encoding) } ?? ""
                let level = e.tags[4]?.first ?? 0
                if !title.isEmpty { tocRaw.append((title, pos, level)); targets.insert(pos) }
            }
        }
        for pos in targets.sorted(by: >) where pos < raw.count {
            let p = KindleHTML.safeInsertPosition(raw, pos)
            KindleHTML.insert("<a id=\"fp\(pos)\"></a>", into: &raw, at: p)
        }

        // 2. Split into chapters at page breaks, so each chapter lays out quickly.
        let text = KindleHTML.decode(raw, header.encoding)
        var chunks = splitAtPageBreaks(text)
        chunks = chunks.map(stripDocumentWrapper)
        // Merge chunks with no words or pictures into the next one.
        var merged: [String] = []
        var carry = ""
        for chunk in chunks {
            let combined = carry + chunk
            let hasContent = HTMLText.wordCount(HTMLText.plainText(fromHTML: combined)) > 0 || combined.range(of: "<img", options: .caseInsensitive) != nil
            if hasContent { merged.append(combined); carry = "" } else { carry = combined }
        }
        if !carry.isEmpty { if merged.isEmpty { merged.append(carry) } else { merged[merged.count - 1] += carry } }
        guard !merged.isEmpty else { throw ImportError.empty }

        // 3. Where each anchor ended up.
        var anchorFile: [Int: Int] = [:]
        let idRE = KindleHTML.regex(#"id="fp(\d+)""#)
        for (i, chunk) in merged.enumerated() {
            let cns = chunk as NSString
            for m in idRE.matches(in: chunk, range: NSRange(location: 0, length: cns.length)) {
                if let v = Int(cns.substring(with: m.range(at: 1))) { anchorFile[v] = i }
            }
        }
        func fileName(_ i: Int) -> String { String(format: "text/part%04d.html", i) }

        // 4. Rewrite links and pictures, and write each chapter.
        let linkRE = KindleHTML.regex(#"filepos\s*=\s*["']?0*(\d+)["']?"#)
        let imgRE = KindleHTML.regex(#"(?:hi|lo)?recindex\s*=\s*["']?0*(\d+)["']?"#)
        var spine: [SpineItem] = []
        var texts: [String] = []
        for (i, chunk) in merged.enumerated() {
            var body = KindleHTML.replace(chunk, linkRE) { g in
                guard let pos = Int(g[1]) else { return nil }
                let file = anchorFile[pos].map { ($0 == i ? "" : (fileName($0) as NSString).lastPathComponent) } ?? ""
                return "href=\"\(file)#fp\(pos)\""
            }
            body = KindleHTML.replace(body, imgRE) { g in
                guard let n = Int(g[1]), let name = KindleHTML.resourceName(n, resources) else { return "" }
                return "src=\"\(name)\""
            }
            body = body.replacingOccurrences(of: "<mbp:pagebreak/>", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "<mbp:pagebreak />", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "<mbp:pagebreak>", with: "", options: .caseInsensitive)
            let html = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"/><title></title></head><body class=\"folio-mobi\">\n\(body)\n</body></html>"
            try Data(html.utf8).write(to: dir.appendingPathComponent(fileName(i)))
            let plain = HTMLText.plainText(fromHTML: html)
            texts.append(plain)
            spine.append(SpineItem(href: fileName(i), words: HTMLText.wordCount(plain), characters: plain.count,
                                   linear: true, title: HTMLText.firstHeading(inHTML: body)))
        }

        var toc: [TOCEntry] = []
        for t in tocRaw {
            guard let file = anchorFile[t.pos] else { continue }
            toc.append(TOCEntry(id: toc.count, title: t.title, href: "\(fileName(file))#fp\(t.pos)", level: t.level))
        }
        let pub = Publication(title: "", author: "", language: "en", summary: nil, spine: spine, toc: toc, coverPath: nil)
        return (pub, texts)
    }

    private func splitAtPageBreaks(_ s: String) -> [String] {
        let re = KindleHTML.regex(#"<mbp:pagebreak\s*/?>"#)
        let ns = s as NSString
        var parts: [String] = []
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            parts.append(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            last = m.range.location + m.range.length
        }
        parts.append(ns.substring(from: last))
        // Very long stretches without page breaks are split at paragraph ends, so layout stays fast.
        var out: [String] = []
        for p in parts {
            if (p as NSString).length < 400_000 { out.append(p); continue }
            var rest = p as NSString
            while rest.length > 300_000 {
                let r = rest.range(of: "</p>", options: .caseInsensitive, range: NSRange(location: 250_000, length: rest.length - 250_000))
                guard r.location != NSNotFound else { break }
                out.append(rest.substring(to: r.location + r.length))
                rest = rest.substring(from: r.location + r.length) as NSString
            }
            out.append(rest as String)
        }
        return out
    }

    private func stripDocumentWrapper(_ s: String) -> String {
        var t = s
        if let headEnd = t.range(of: "</head>", options: .caseInsensitive) { t = String(t[headEnd.upperBound...]) }
        for pattern in [#"<\?xml[^>]*>"#, #"<!DOCTYPE[^>]*>"#, #"</?html[^>]*>"#, #"</?body[^>]*>"#, #"<head[^>]*>"#, #"<guide>.*?</guide>"#] {
            t = t.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return t
    }
}

// MARK: - KF8 (AZW3) books

struct KF8Builder {
    let db: PalmDB
    let header: MobiHeader
    let rawML: [UInt8]
    let resources: [Int: String]
    let dir: URL

    struct Fragment { let insertPos: Int; let selector: String; let fileNumber: Int; let start: Int; let length: Int }
    struct Skeleton { let name: String; let fragmentCount: Int; let start: Int; let length: Int }

    func build() throws -> (Publication, [String]) {
        // Flows: 0 is the book's text, the rest are style sheets and pictures drawn in code.
        var flowStarts: [Int] = [0]
        if let fdst = header.recordIndex(header.fdstIndex, in: db, magic: "FDST") {
            let r = db.record(fdst)
            let b = Bytes(r)
            let count = Int(b.u32(8))
            flowStarts = (0..<count).map { Int(b.u32(12 + $0 * 8)) }
            if flowStarts.isEmpty { flowStarts = [0] }
        }
        flowStarts.append(rawML.count)
        var flows: [[UInt8]] = []
        for i in 0..<(flowStarts.count - 1) {
            let s = min(flowStarts[i], rawML.count), e = min(max(flowStarts[i + 1], s), rawML.count)
            flows.append(Array(rawML[s..<e]))
        }
        let text = flows.first ?? rawML

        // Layout tables.
        var skeletons: [Skeleton] = []
        if let idx = MobiIndex(db: db, header: header, index: header.skeletonIndex) {
            for e in idx.entries {
                let pos = e.tags[6] ?? []
                guard pos.count >= 2 else { continue }
                skeletons.append(Skeleton(name: String(decoding: e.text, as: UTF8.self), fragmentCount: e.tags[1]?.first ?? 0,
                                          start: pos[0], length: pos[1]))
            }
        }
        var fragments: [Fragment] = []
        if let idx = MobiIndex(db: db, header: header, index: header.fragmentIndex) {
            for e in idx.entries {
                let pos = e.tags[6] ?? []
                guard pos.count >= 2, let insert = Int(String(decoding: e.text, as: UTF8.self)) else { continue }
                let selector = e.tags[2]?.first.flatMap { idx.cncx[$0] }.map { String(decoding: $0, as: UTF8.self) } ?? ""
                fragments.append(Fragment(insertPos: insert, selector: selector, fileNumber: e.tags[3]?.first ?? 0,
                                          start: pos[0], length: pos[1]))
            }
        }

        // Rebuild each file: its skeleton with fragments slotted in.
        var parts: [[UInt8]] = []
        var partRanges: [(start: Int, end: Int)] = []
        if skeletons.isEmpty {
            parts = [text]
            partRanges = [(0, text.count)]
        } else {
            var fragPointer = 0
            for sk in skeletons {
                var baseptr = sk.start + sk.length
                guard sk.start <= text.count else { break }
                var skeleton = Array(text[sk.start..<min(baseptr, text.count)])
                for _ in 0..<sk.fragmentCount {
                    guard fragPointer < fragments.count else { break }
                    let f = fragments[fragPointer]
                    let sliceEnd = min(text.count, baseptr + f.length)
                    let slice = baseptr <= sliceEnd ? Array(text[baseptr..<sliceEnd]) : []
                    var insert = f.insertPos - sk.start
                    insert = max(0, min(insert, skeleton.count))
                    // Guard against tables that point into the middle of a tag.
                    let head = skeleton[0..<insert], tail = skeleton[insert...]
                    let tailGT = tail.firstIndex(of: UInt8(ascii: ">")), tailLT = tail.firstIndex(of: UInt8(ascii: "<"))
                    let headGT = head.lastIndex(of: UInt8(ascii: ">")), headLT = head.lastIndex(of: UInt8(ascii: "<"))
                    if (tailGT ?? Int.max) < (tailLT ?? Int.max) || (headGT ?? -1) < (headLT ?? -1) {
                        insert = KindleHTML.safeInsertPosition(skeleton, insert)
                    }
                    skeleton.insert(contentsOf: slice, at: insert)
                    baseptr += f.length
                    fragPointer += 1
                }
                parts.append(skeleton)
                partRanges.append((sk.start, baseptr))
            }
        }

        func partFor(position pos: Int) -> Int? {
            partRanges.firstIndex { pos >= $0.start && pos < $0.end }
        }
        func fileName(_ i: Int) -> String { String(format: "text/part%04d.html", i) }

        // Link targets: every "kindle:pos" link and contents entry gets an anchor.
        let posRE = KindleHTML.regex(#"kindle:pos:fid:([0-9A-V]{4}):off:([0-9A-V]{10})"#)
        var targets: [(fid: Int, off: Int)] = []
        for p in parts {
            let s = String(decoding: p.map { $0 < 0x80 ? $0 : UInt8(ascii: "?") }, as: UTF8.self)
            let ns = s as NSString
            for m in posRE.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                targets.append((Base32.decode(Substring(ns.substring(with: m.range(at: 1)))), Base32.decode(Substring(ns.substring(with: m.range(at: 2))))))
            }
        }
        var tocRaw: [(title: String, fid: Int, off: Int, level: Int)] = []
        if let idx = MobiIndex(db: db, header: header, index: header.ncxIndex) {
            for e in idx.entries {
                let title = e.tags[3]?.first.flatMap { idx.cncx[$0] }.map { String(decoding: $0, as: UTF8.self) } ?? ""
                guard !title.isEmpty, let pf = e.tags[6], pf.count >= 2 else { continue }
                tocRaw.append((title, pf[0], pf[1], e.tags[4]?.first ?? 0))
                targets.append((pf[0], pf[1]))
            }
        }
        var anchorFor: [String: (part: Int, id: String)] = [:]
        var insertions: [Int: [(Int, String)]] = [:]
        for t in targets {
            let key = "\(t.fid):\(t.off)"
            guard anchorFor[key] == nil else { continue }
            var part: Int?
            var local = 0
            if t.fid < fragments.count {
                let pos = fragments[t.fid].insertPos + t.off
                if let p = partFor(position: pos) { part = p; local = pos - partRanges[p].start }
                else if let p = partFor(position: fragments[t.fid].insertPos) { part = p; local = fragments[t.fid].insertPos - partRanges[p].start }
            }
            guard let part else { continue }
            let id = "kp\(t.fid)_\(t.off)"
            anchorFor[key] = (part, id)
            insertions[part, default: []].append((local, id))
        }
        for (part, list) in insertions {
            var bytes = parts[part]
            for (local, id) in list.sorted(by: { $0.0 > $1.0 }) {
                var p = KindleHTML.safeInsertPosition(bytes, local)
                // Never before the body starts.
                if let bodyEnd = bodyStart(bytes), p < bodyEnd { p = bodyEnd }
                KindleHTML.insert("<a id=\"\(id)\"></a>", into: &bytes, at: p)
            }
            parts[part] = bytes
        }

        // Style sheets and other flows.
        var flowFiles: [Int: String] = [:]
        let embedRE = KindleHTML.regex(#"kindle:embed:([0-9A-V]{4})(?:\?mime=[a-z0-9/+.-]+)?"#)
        for (i, flow) in flows.enumerated() where i > 0 {
            var s = String(decoding: flow, as: UTF8.self)
            let isSVG = s.range(of: "<svg", options: .caseInsensitive) != nil && s.range(of: "{") == nil
            s = KindleHTML.replace(s, embedRE) { g in KindleHTML.resourceName(Base32.decode(Substring(g[1])), resources) ?? "" }
            let name = "styles/flow\(i).\(isSVG ? "svg" : "css")"
            try? Data(s.utf8).write(to: dir.appendingPathComponent(name))
            flowFiles[i] = name
        }

        // Write the files.
        let flowRE = KindleHTML.regex(#"kindle:flow:([0-9A-V]{4})(?:\?mime=[a-z0-9/+.-]+)?"#)
        var spine: [SpineItem] = []
        var texts: [String] = []
        for (i, p) in parts.enumerated() {
            var s = String(decoding: p, as: UTF8.self)
            s = KindleHTML.replace(s, posRE) { g in
                let key = "\(Base32.decode(Substring(g[1]))):\(Base32.decode(Substring(g[2])))"
                guard let a = anchorFor[key] else { return "#" }
                return (a.part == i ? "" : (fileName(a.part) as NSString).lastPathComponent) + "#" + a.id
            }
            s = KindleHTML.replace(s, embedRE) { g in KindleHTML.resourceName(Base32.decode(Substring(g[1])), resources) ?? "" }
            s = KindleHTML.replace(s, flowRE) { g in flowFiles[Base32.decode(Substring(g[1]))].map { "../" + $0 } ?? "" }
            // Served as ordinary HTML, so drop the XML declaration.
            s = s.replacingOccurrences(of: #"^\s*<\?xml[^>]*\?>"#, with: "", options: .regularExpression)
            s = KindleHTML.expandSelfClosing(s)
            try Data(s.utf8).write(to: dir.appendingPathComponent(fileName(i)))
            let plain = HTMLText.plainText(fromHTML: s)
            texts.append(plain)
            spine.append(SpineItem(href: fileName(i), words: HTMLText.wordCount(plain), characters: plain.count,
                                   linear: true, title: HTMLText.firstHeading(inHTML: s)))
        }

        var toc: [TOCEntry] = []
        for t in tocRaw {
            guard let a = anchorFor["\(t.fid):\(t.off)"] else { continue }
            toc.append(TOCEntry(id: toc.count, title: t.title, href: "\(fileName(a.part))#\(a.id)", level: t.level))
        }
        return (Publication(title: "", author: "", language: "en", summary: nil, spine: spine, toc: toc, coverPath: nil), texts)
    }

    private func bodyStart(_ b: [UInt8]) -> Int? {
        let needle = Array("<body".utf8)
        guard b.count > needle.count else { return nil }
        var i = 0
        while i + needle.count <= b.count {
            if b[i] == needle[0] && Array(b[i..<(i + needle.count)]).map({ $0 | 0x20 }) == needle {
                var j = i
                while j < b.count && b[j] != UInt8(ascii: ">") { j += 1 }
                return min(b.count, j + 1)
            }
            i += 1
        }
        return nil
    }
}
