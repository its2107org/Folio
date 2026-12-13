import Foundation
import UIKit
import Observation

/// Keeps your books, places and highlights the same on iPhone and iPad, through a folder in iCloud Drive.
/// Each device writes only its own small status file, so they never clash; book files are shared once.
@MainActor
@Observable
final class SyncEngine {
    static let shared = SyncEngine()

    private(set) var folderName: String?
    private(set) var lastSynced: Date?
    private(set) var status = ""
    private(set) var otherDevices: [String] = []
    var isOn: Bool { folderURL != nil }

    @ObservationIgnored private var folderURL: URL?
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var pulling = false
    @ObservationIgnored private let io = DispatchQueue(label: "folio.sync", qos: .utility)
    /// What this device last wrote, so nothing is rewritten when nothing changed.
    @ObservationIgnored private var lastPushed: Data?
    /// Tries at reading this device's own synced file after a recovery.
    @ObservationIgnored private var ownFileFailures = 0
    /// When each other device's file last changed, so unchanged ones aren't re-read.
    @ObservationIgnored private var seen: [String: Date] = [:]

    private let bookmarkKey = "syncFolderBookmark"

    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "deviceID") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "deviceID")
        return id
    }

    private init() {}

    // MARK: - Setting up

    func start() {
        guard folderURL == nil else { return }
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else {
            Store.backUpAllBooks()
            return
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else {
            status = "Can't find the sync folder. Choose it again in Settings."
            Store.backUpAllBooks()
            return
        }
        _ = url.startAccessingSecurityScopedResource()
        if stale, let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: bookmarkKey) }
        folderURL = url
        folderName = url.lastPathComponent
        Store.includeBooksFolder()
        startTimer()
        Task { await syncNow() }
    }

    func choose(folder url: URL) async {
        _ = url.startAccessingSecurityScopedResource()
        guard let bookmark = try? url.bookmarkData() else {
            status = "Couldn't use that folder. Try another one in iCloud Drive."
            return
        }
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
        // New folder: every book goes back into backups until it's safely in this one.
        Store.backUpAllBooks()
        folderURL?.stopAccessingSecurityScopedResource()
        folderURL = url
        folderName = url.lastPathComponent
        lastPushed = nil
        seen = [:]
        Store.includeBooksFolder()
        startTimer()
        await syncNow()
    }

    func turnOff() {
        folderURL?.stopAccessingSecurityScopedResource()
        folderURL = nil
        folderName = nil
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        Store.backUpAllBooks()
        timer?.invalidate()
        status = ""
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { _ in
            Task { @MainActor in
                if UIApplication.shared.applicationState == .active { await SyncEngine.shared.syncNow() }
            }
        }
    }

    // MARK: - Paths

    private var booksFolder: URL? { folderURL?.appendingPathComponent("Books", isDirectory: true) }
    private var devicesFolder: URL? { folderURL?.appendingPathComponent("Devices", isDirectory: true) }

    // MARK: - Sending

    func stateChanged() {
        guard isOn else { return }
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.push()
        }
    }

    func pushNow() async { await push() }

    @ObservationIgnored private var pushing = false
    @ObservationIgnored private var pushAgain = false

    private func push() async {
        // One write at a time, and always finish with the newest snapshot.
        if pushing { pushAgain = true; return }
        pushing = true
        defer { pushing = false }
        repeat {
            pushAgain = false
            await pushOnce()
        } while pushAgain
    }

    private func pushOnce() async {
        // Don't overwrite this device's own synced copy until we've read it back after a recovery.
        guard let devices = devicesFolder, !Library.shared.recovered else { return }
        let snapshot = Library.shared.snapshot
        guard let content = try? JSONEncoder.folio.encode(snapshot) else { return }
        let url = devices.appendingPathComponent("\(Self.deviceID).json")
        let exists = await run { FileManager.default.fileExists(atPath: url.path) }
        if content == lastPushed, exists { return }
        let file = DeviceFile(deviceID: Self.deviceID, deviceName: UIDevice.current.model, savedAt: .now, library: snapshot)
        guard let data = try? JSONEncoder.folio.encode(file) else { return }
        let ok = await run {
            try? FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
            return Coordinated.write(data, to: url)
        }
        // Remember it only once it's really written, so a failed write is tried again.
        if ok { lastPushed = content }
    }

    func uploadBooks(_ records: [BookRecord]) {
        guard let books = booksFolder else { return }
        let items = records.map { ($0, Store.originalURL($0.id, ext: $0.originalExtension)) }
        io.async {
            try? FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
            for (record, local) in items {
                let target = books.appendingPathComponent(record.syncFileName)
                guard FileManager.default.fileExists(atPath: local.path) else { continue }
                let placeholder = FileManager.default.fileExists(atPath: books.appendingPathComponent(".\(record.syncFileName).icloud").path)
                // A copy cut short (for example Folio closed mid-copy) is redone: only a full-size file counts.
                var complete = placeholder || Self.isComplete(target, record: record, local: local)
                if !complete {
                    complete = Coordinated.copyWhole(from: local, to: target) && Self.isComplete(target, record: record, local: local)
                }
                // Only once iCloud really has the whole file does the book leave this phone's backups; until then
                // it stays in, and the next sync tries the upload again.
                let uploaded = complete && (placeholder || ((try? target.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]))?.ubiquitousItemIsUploaded ?? false))
                let id = record.id
                DispatchQueue.main.async {
                    // Sync switched off meanwhile: books stay in backups.
                    guard SyncEngine.shared.isOn else { return }
                    Store.setBookBackedUp(id, !uploaded)
                }
            }
        }
    }

    /// Is the shared copy all there? (Compared with the size of the book on this device.)
    nonisolated private static func isComplete(_ target: URL, record: BookRecord, local: URL) -> Bool {
        guard let size = (try? target.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return false }
        let expected = record.fileSize > 0 ? record.fileSize
            : Int64((try? local.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1)
        return Int64(size) == expected
    }

    /// A book was deleted here: tell the other devices first, then remove the shared file,
    /// so no other device copies it back in the meantime.
    func bookDeleted(_ record: BookRecord) {
        pushTask?.cancel()
        Task {
            await push()
            removeShared(record)
        }
    }

    /// Remove a deleted book's shared file (also when the deletion came from another device,
    /// in case that device's own removal didn't happen or a copy came back).
    func removeShared(_ record: BookRecord) {
        guard let books = booksFolder else { return }
        let target = books.appendingPathComponent(record.syncFileName)
        io.async { Coordinated.delete(target) }
    }

    // MARK: - Receiving

    func syncNow() async {
        guard isOn, !pulling, let devices = devicesFolder, let books = booksFolder, let root = folderURL else { return }
        pulling = true
        defer { pulling = false }
        status = "Syncing…"

        // 1. What the other devices know.
        let me = Self.deviceID
        let known = seen
        let recovering = Library.shared.recovered
        let (files, dates, ownChecked, ownBroken): ([DeviceFile], [String: Date], Bool, Bool) = await run {
            try? FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
            // A folder we can't list says nothing about whether our own file is there.
            let listed = try? FileManager.default.contentsOfDirectory(atPath: devices.path)
            let names = listed ?? []
            var out: [DeviceFile] = []
            var dates = known
            // After a recovery, have we read our own file (or found there isn't one)?
            var ownChecked = listed != nil && !names.map(Coordinated.realName).contains("\(me).json")
            // Our own file arrived in full but can't be understood.
            var ownBroken = false
            for name in names {
                let real = Coordinated.realName(name)
                // Our own file is read only after a recovery (it may hold newer places than the backup we started from).
                guard real.hasSuffix(".json"), !real.hasPrefix(me) || recovering else { continue }
                let url = devices.appendingPathComponent(real)
                // Ask iCloud for the latest copy, and only skip a file we've read whose local copy is current.
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .ubiquitousItemDownloadingStatusKey])
                let changed = values?.contentModificationDate
                let current = values?.ubiquitousItemDownloadingStatus.map { $0 == .current } ?? true
                if current, let changed, known[real] == changed { continue }
                guard let data = Coordinated.read(url) else { continue }
                if let f = try? JSONDecoder.folio.decode(DeviceFile.self, from: data) {
                    if real.hasPrefix(me) { ownChecked = true }
                    out.append(f)
                    if let changed { dates[real] = changed }
                } else if real.hasPrefix(me) {
                    ownBroken = true
                }
            }
            return (out, dates, ownChecked, ownBroken)
        }
        seen = dates
        for f in files { Library.shared.merge(f.library) }
        if recovering {
            if ownChecked {
                // Our merged library is safely saved before pushes start again.
                await Library.shared.saveAndWait()
                Library.shared.recovered = false
                ownFileFailures = 0
            } else if ownBroken {
                ownFileFailures += 1
                // Our own synced file can't be read after several tries: set it aside and carry on,
                // rather than quietly never syncing again.
                if ownFileFailures >= 4 {
                    let own = devices.appendingPathComponent("\(me).json")
                    let aside = devices.appendingPathComponent("\(me).unreadable-\(Int(Date().timeIntervalSince1970)).txt")
                    let moved: Bool = await run {
                        guard FileManager.default.fileExists(atPath: own.path) else { return false }
                        Coordinated.move(own, to: aside)
                        return !FileManager.default.fileExists(atPath: own.path)
                    }
                    if moved {
                        await Library.shared.saveAndWait()
                        Library.shared.recovered = false
                        ownFileFailures = 0
                    } else {
                        status = "Can't read this device's synced copy. Syncing is paused."
                        return
                    }
                }
            }
        }
        // Now that deletions from other devices are in, give any book whose upload failed (or never happened)
        // another go; finished ones are skipped.
        uploadBooks(Library.shared.books.filter { Library.shared.isAvailable($0.id) })
        for f in files where f.deviceID != me && !otherDevices.contains(f.deviceName) { otherDevices.append(f.deviceName) }

        // 2. Fetch any books this device doesn't have yet.
        let missing = Library.shared.books.filter { !Library.shared.isAvailable($0.id) && !Library.shared.downloading.contains($0.id) }
        for record in missing {
            Library.shared.downloading.insert(record.id)
            status = "Getting “\(record.title)”…"
            let source = books.appendingPathComponent(record.syncFileName)
            let local: URL? = await run { Coordinated.copyToTemp(source) }
            if let local {
                let imported = await Library.shared.importFiles([local], removeSource: true)
                if imported.isEmpty { /* stays listed; will retry */ }
            }
            Library.shared.downloading.remove(record.id)
        }

        // 3. Books dropped straight into the folder (for example from a Mac).
        let dropped: [URL] = await run {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            return names.map(Coordinated.realName).filter { name in
                Importer.canImport(URL(fileURLWithPath: name))
            }.map { root.appendingPathComponent($0) }
        }
        for url in dropped {
            status = "Adding \(url.lastPathComponent)…"
            let temp: URL? = await run { Coordinated.copyToTemp(url) }
            guard let temp else { continue }
            let added = await Library.shared.importFiles([temp], removeSource: true)
            if let record = added.first {
                // Tidy it into the Books folder under its stable name.
                let target = books.appendingPathComponent(record.syncFileName)
                await run { Coordinated.move(url, to: target) }
            }
        }

        await push()
        if Library.shared.recovered {
            status = "Still checking this device's synced copy…"
        } else {
            lastSynced = .now
            status = ""
        }
    }

    private func run<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { cont in io.async { cont.resume(returning: work()) } }
    }
}

struct DeviceFile: Codable {
    var deviceID: String
    var deviceName: String
    var savedAt: Date
    var library: Library.Saved
}

/// File access that plays nicely with iCloud Drive (waits for downloads, avoids clashing writes).
enum Coordinated {
    /// iCloud sometimes shows files that haven't downloaded as ".name.icloud".
    static func realName(_ name: String) -> String {
        if name.hasPrefix("."), name.hasSuffix(".icloud") { return String(name.dropFirst().dropLast(7)) }
        return name
    }

    static func read(_ url: URL) -> Data? {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        var result: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { u in
            result = try? Data(contentsOf: u)
        }
        return result
    }

    @discardableResult
    static func write(_ data: Data, to url: URL) -> Bool {
        var error: NSError?
        var ok = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { u in
            ok = (try? data.write(to: u, options: .atomic)) != nil
        }
        return ok && error == nil
    }

    static func copy(from local: URL, to target: URL) -> Bool {
        var error: NSError?
        var ok = false
        NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &error) { u in
            ok = (try? FileManager.default.copyItem(at: local, to: u)) != nil
        }
        return ok && error == nil
    }

    /// Copy under a temporary name in the same folder, then rename, so a copy that's cut short never
    /// sits under the real name.
    static func copyWhole(from local: URL, to target: URL) -> Bool {
        let partial = target.deletingLastPathComponent().appendingPathComponent(".partial-\(UUID().uuidString)-\(target.lastPathComponent)")
        guard (try? FileManager.default.copyItem(at: local, to: partial)) != nil else {
            try? FileManager.default.removeItem(at: partial)
            return false
        }
        var error: NSError?
        var ok = false
        NSFileCoordinator().coordinate(writingItemAt: partial, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &error) { a, b in
            ok = (try? FileManager.default.replaceItemAt(b, withItemAt: a)) != nil
        }
        if !ok { try? FileManager.default.removeItem(at: partial) }
        return ok && error == nil
    }

    static func copyToTemp(_ url: URL) -> URL? {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        var ok = false
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { u in
            ok = (try? FileManager.default.copyItem(at: u, to: dest)) != nil
        }
        return ok ? dest : nil
    }

    static func move(_ from: URL, to: URL) {
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: from, options: .forMoving, writingItemAt: to, options: .forReplacing, error: &error) { a, b in
            if FileManager.default.fileExists(atPath: b.path) { try? FileManager.default.removeItem(at: a) }
            else { try? FileManager.default.moveItem(at: a, to: b) }
        }
    }

    static func delete(_ url: URL) {
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { u in
            try? FileManager.default.removeItem(at: u)
        }
    }
}
