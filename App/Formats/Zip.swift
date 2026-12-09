import Foundation
import Compression

/// A small, fast reader for ZIP files (an EPUB is a ZIP). Reads the central directory once,
/// then pulls out individual files on demand.
struct ZipArchive {
    struct Entry {
        let path: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        var isDirectory: Bool { path.hasSuffix("/") }
    }

    enum ZipError: Error { case notZip, corrupt, unsupported }

    let data: Data
    private(set) var entries: [String: Entry] = [:]
    private(set) var orderedPaths: [String] = []

    init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    init(data: Data) throws {
        self.data = data
        try readCentralDirectory()
    }

    private func u16(_ o: Int) -> Int {
        guard o + 2 <= data.count else { return 0 }
        return data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: o, as: UInt16.self).littleEndian) }
    }
    private func u32(_ o: Int) -> Int {
        guard o + 4 <= data.count else { return 0 }
        return data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian) }
    }
    private func u64(_ o: Int) -> Int {
        guard o + 8 <= data.count else { return 0 }
        return data.withUnsafeBytes { Int(truncatingIfNeeded: $0.loadUnaligned(fromByteOffset: o, as: UInt64.self).littleEndian) }
    }

    private mutating func readCentralDirectory() throws {
        let count = data.count
        guard count >= 22 else { throw ZipError.notZip }
        // Find the end-of-central-directory record (within the last 64 KB + 22 bytes).
        var eocd = -1
        var i = count - 22
        let lowest = max(0, count - 65_557)
        while i >= lowest {
            if data[data.startIndex + i] == 0x50, u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.notZip }
        var total = u16(eocd + 10)
        var cdOffset = u32(eocd + 16)
        // ZIP64 locator, for very large archives.
        if (cdOffset == 0xFFFFFFFF || total == 0xFFFF), eocd >= 20, u32(eocd - 20) == 0x07064b50 {
            let z64 = u64(eocd - 20 + 8)
            if u32(z64) == 0x06064b50 {
                total = u64(z64 + 32)
                cdOffset = u64(z64 + 48)
            }
        }
        var p = cdOffset
        for _ in 0..<total {
            guard u32(p) == 0x02014b50 else { break }
            let flags = u16(p + 8)
            let method = UInt16(u16(p + 10))
            var csize = u32(p + 20)
            var usize = u32(p + 24)
            let nameLen = u16(p + 28)
            let extraLen = u16(p + 30)
            let commentLen = u16(p + 32)
            var local = u32(p + 42)
            guard p + 46 + nameLen <= count else { throw ZipError.corrupt }
            let nameData = data.subdata(in: (data.startIndex + p + 46)..<(data.startIndex + p + 46 + nameLen))
            let name = (flags & 0x800) != 0
                ? (String(data: nameData, encoding: .utf8) ?? "")
                : (String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) ?? "")
            // ZIP64 extra field.
            if csize == 0xFFFFFFFF || usize == 0xFFFFFFFF || local == 0xFFFFFFFF {
                var e = p + 46 + nameLen
                let end = e + extraLen
                while e + 4 <= end {
                    let id = u16(e), size = u16(e + 2)
                    if id == 0x0001 {
                        var q = e + 4
                        if usize == 0xFFFFFFFF { usize = u64(q); q += 8 }
                        if csize == 0xFFFFFFFF { csize = u64(q); q += 8 }
                        if local == 0xFFFFFFFF { local = u64(q) }
                    }
                    e += 4 + size
                }
            }
            let entry = Entry(path: name, method: method, compressedSize: csize, uncompressedSize: usize, localHeaderOffset: local)
            entries[name] = entry
            orderedPaths.append(name)
            p += 46 + nameLen + extraLen + commentLen
        }
        guard !entries.isEmpty else { throw ZipError.notZip }
    }

    func contains(_ path: String) -> Bool { entry(path) != nil }

    /// Finds an entry, forgiving differences in letter case and leading slashes.
    func entry(_ path: String) -> Entry? {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if let e = entries[clean] { return e }
        let lower = clean.lowercased()
        return entries.first { $0.key.lowercased() == lower }?.value
    }

    func read(_ path: String) throws -> Data {
        guard let e = entry(path) else { throw ZipError.corrupt }
        return try read(e)
    }

    func read(_ e: Entry) throws -> Data {
        let h = e.localHeaderOffset
        guard u32(h) == 0x04034b50 else { throw ZipError.corrupt }
        let start = h + 30 + u16(h + 26) + u16(h + 28)
        guard start + e.compressedSize <= data.count else { throw ZipError.corrupt }
        let raw = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + e.compressedSize))
        switch e.method {
        case 0: return raw
        case 8: return try Self.inflate(raw, expected: e.uncompressedSize)
        default: throw ZipError.unsupported
        }
    }

    /// Raw DEFLATE (what ZIP uses) via Apple's Compression library.
    static func inflate(_ input: Data, expected: Int) throws -> Data {
        if input.isEmpty { return Data() }
        var capacity = max(expected, input.count * 4, 1024)
        for _ in 0..<4 {
            var out = Data(count: capacity)
            let written = out.withUnsafeMutableBytes { dst -> Int in
                input.withUnsafeBytes { src -> Int in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                              src.bindMemory(to: UInt8.self).baseAddress!, input.count,
                                              nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0 && (written < capacity || expected == capacity) {
                out.count = written
                return out
            }
            capacity *= 4
        }
        throw ZipError.corrupt
    }

    /// zlib-wrapped data (2-byte header), as used inside some Kindle font records.
    static func zlibInflate(_ input: Data, expected: Int) throws -> Data {
        guard input.count > 2 else { throw ZipError.corrupt }
        return try inflate(input.subdata(in: (input.startIndex + 2)..<input.endIndex), expected: expected)
    }
}
