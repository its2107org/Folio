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
    /// Something worth saying once in Settings.
    var notice: String?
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
        ownFileFailures = 0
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
        ownFileFailures = 0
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

    fileprivate var booksFolder: URL? { folderURL?.appendingPathComponent("Books", isDirectory: true) }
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
    /// Callers waiting for the push that's running (and its follow-up) to finish.
    @ObservationIgnored private var pushWaiters: [CheckedContinuation<Bool, Never>] = []

    /// Write this device's file with the newest snapshot. True once that snapshot is really in the sync folder.
    @discardableResult
    private func push() async -> Bool {
        // One write at a time, and always finish with the newest snapshot.
        if pushing {
            pushAgain = true
            return await withCheckedContinuation { pushWaiters.append($0) }
        }
        pushing = true
        var ok = false
        repeat {
            pushAgain = false
            ok = await pushOnce()
        } while pushAgain
        pushing = false
        let waiters = pushWaiters
        pushWaiters = []
        for w in waiters { w.resume(returning: ok) }
        return ok
    }

    private func pushOnce() async -> Bool {
        // Don't overwrite this device's own synced copy until we've read it back after a recovery.
        guard let devices = devicesFolder, !Library.shared.recovered else { return false }
        let snapshot = Library.shared.snapshot
        guard let content = try? JSONEncoder.folio.encode(snapshot) else { return false }
        let url = devices.appendingPathComponent("\(Self.deviceID).json")
        let exists = await run { FileManager.default.fileExists(atPath: url.path) }
        if content == lastPushed, exists { return true }
        let file = DeviceFile(deviceID: Self.deviceID, deviceName: UIDevice.current.model, savedAt: .now, library: snapshot)
        guard let data = try? JSONEncoder.folio.encode(file) else { return false }
        let ok = await run {
            try? FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
            return Coordinated.write(data, to: url)
        }
        // Remember it only once it's really written, so a failed write is tried again.
        // Only for the folder it was written to (the folder may have been changed meanwhile).
        guard devices == devicesFolder else { return false }
        if ok { lastPushed = content }
        return ok
    }

    func uploadBooks(_ records: [BookRecord]) {
        guard let books = booksFolder else { return }
        let items = records.map { ($0, Store.originalURL($0.id, ext: $0.originalExtension)) }
        let me = Self.deviceID
        io.async {
            try? FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
            Coordinated.sweepPartials(in: books, me: me)
            for (record, local) in items {
                let target = books.appendingPathComponent(record.syncFileName)
                guard FileManager.default.fileExists(atPath: local.path) else { continue }
                let placeholder = FileManager.default.fileExists(atPath: books.appendingPathComponent(".\(record.syncFileName).icloud").path)
                // A copy cut short (for example Folio closed mid-copy) is redone: only a full-size file counts.
                // nil: can't tell (for example a copy that's only in iCloud and reports no size), so it's left alone.
                var complete = Self.isComplete(target, record: record, local: local)
                // Copy only when the shared copy is surely missing or surely the wrong size.
                let absent = !placeholder && !FileManager.default.fileExists(atPath: target.path)
                if complete == false || absent {
                    _ = Coordinated.copyWhole(from: local, to: target, me: me)
                    complete = Self.isComplete(target, record: record, local: local)
                }
                // Only once iCloud really has the whole file does the book leave this phone's backups; until then
                // (or when we can't tell) it stays in, and the next sync tries again.
                // A re-add that found its old copy still there: mark it as new, so another device that hasn't heard
                // of the re-add yet doesn't clear it out as deleted.
                if complete == true, !placeholder,
                   let date = (try? target.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   date < record.addedAt {
                    Coordinated.touch(target)
                }
                let uploaded = complete == true
                    && (try? target.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]))?.ubiquitousItemIsUploaded == true
                let id = record.id
                DispatchQueue.main.async {
                    // Sync switched off (or to another folder) meanwhile: books stay in backups.
                    guard SyncEngine.shared.booksFolder == books else { return }
                    Store.setBookBackedUp(id, !uploaded)
                }
            }
        }
    }

    /// Is the shared copy all there? (Compared with the size of the book on this device.)
    /// nil when the shared copy's size can't be read.
    nonisolated private static func isComplete(_ target: URL, record: BookRecord, local: URL) -> Bool? {
        guard let size = (try? target.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        let expected = record.fileSize > 0 ? record.fileSize
            : Int64((try? local.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1)
        return Int64(size) == expected
    }

    /// A book was deleted here: tell the other devices first, then remove the shared file,
    /// so no other device copies it back in the meantime.
    /// If the deletion can't be sent yet, the shared file stays; the sweep in the next sync removes it.
    func bookDeleted(_ record: BookRecord) {
        guard let books = booksFolder else { return }
        pushTask?.cancel()
        Task {
            guard await push() else { return }
            // Added again meanwhile, or a different sync folder now: leave it.
            guard Library.shared.book(record.id) == nil, booksFolder == books else { return }
            let target = books.appendingPathComponent(record.syncFileName)
            await run { Coordinated.delete(target) }
        }
    }

    /// Shared files of books deleted on any device (and not added again since) are removed,
    /// once this device's file, which records the deletion, is safely written.
    private func sweepDeleted(in books: URL) async {
        let removed = Library.shared.removed.filter { Library.shared.book($0.key) == nil }
        guard !removed.isEmpty else { return }
        await run {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: books.path)) ?? []
            for entry in names {
                let name = Coordinated.realName(entry)
                guard !name.hasPrefix(".") else { continue }
                let id = (name as NSString).deletingPathExtension
                guard let deletedAt = removed[id] else { continue }
                let age = Date().timeIntervalSince(deletedAt)
                // Give a re-add on another device a few minutes to reach this one before judging.
                guard age > 300 else { continue }
                // The entry as it is on disk (an iCloud stub when the book isn't downloaded here).
                let onDisk = books.appendingPathComponent(entry)
                let date = (try? onDisk.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                // A copy made after the deletion belongs to a re-add that hasn't reached this device yet (copies are
                // stamped with the time they were made). A day on, nothing re-added it, so it goes whatever its date.
                let older = date.map { $0 < deletedAt.addingTimeInterval(-60) } ?? false
                // A day on: judged by the copy's own age, so a re-add days after the deletion is still kept.
                let fileOld = date.map { Date().timeIntervalSince($0) > 86_400 } ?? (age > 86_400)
                if older || fileOld {
                    Coordinated.delete(books.appendingPathComponent(name))
                    if entry != name { try? FileManager.default.removeItem(at: onDisk) }
                }
            }
        }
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
                let own = real.hasPrefix(me)
                // Is what we read the latest copy? (A folder outside iCloud Drive always has the latest.)
                var fresh = url
                fresh.removeAllCachedResourceValues()
                let now = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                let latest = now.map { $0.isUbiquitousItem != true || $0.ubiquitousItemDownloadingStatus == .current } ?? false
                if let f = try? JSONDecoder.folio.decode(DeviceFile.self, from: data) {
                    // Our own file counts as checked only once it's the latest copy (an older one could miss places,
                    // or carry old deletions), so an older copy isn't used at all.
                    if own, latest { ownChecked = true }
                    if !own || latest { out.append(f) }
                    // Our own file is never marked as seen, so it's read again until the recovery is done.
                    if let changed, !own { dates[real] = changed }
                } else if own, latest {
                    // Only a fully downloaded copy that still can't be read counts as broken.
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
                if await Library.shared.saveAndWait() {
                    Library.shared.recovered = false
                    ownFileFailures = 0
                } else {
                    status = "Couldn't save your library. This device's storage may be full."
                    return
                }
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
                        notice = "This device's synced copy was damaged, so it was set aside. Your library here is kept and synced again."
                    }
                    if moved, await Library.shared.saveAndWait() {
                        Library.shared.recovered = false
                        ownFileFailures = 0
                    } else {
                        status = "Can't read this device's synced copy. Syncing is paused."
                        return
                    }
                }
            }
        }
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
                // A film clip kept in the folder isn't a book. (Folders joined into an audiobook go straight to Books.)
                Importer.canImport(URL(fileURLWithPath: name)) && !name.lowercased().hasSuffix(".mov")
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
                await run { Coordinated.move(url, to: target); Coordinated.touch(target) }
            }
        }

        let pushed = await push()
        if pushed { await sweepDeleted(in: books) }
        // Now that deletions from other devices are in and this device's file says which books it has,
        // give any book whose upload failed (or never happened) another go; finished ones are skipped.
        uploadBooks(Library.shared.books.filter { Library.shared.isAvailable($0.id) })
        // Switched off meanwhile: nothing to report.
        guard isOn else { return }
        if Library.shared.recovered {
            status = "Still checking this device's synced copy…"
        } else if pushed {
            lastSynced = .now
            status = ""
        } else {
            status = "Couldn't update the sync folder. Trying again shortly."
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

    /// Waits until a file that may only be in iCloud is on this device.
    static func fetch(_ url: URL) {
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { _ in }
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
    static func copyWhole(from local: URL, to target: URL, me: String) -> Bool {
        let partial = target.deletingLastPathComponent().appendingPathComponent(".partial-\(me)-\(target.lastPathComponent)")
        var error: NSError?
        var copied = false
        NSFileCoordinator().coordinate(writingItemAt: partial, options: .forReplacing, error: &error) { u in
            try? FileManager.default.removeItem(at: u)
            copied = (try? FileManager.default.copyItem(at: local, to: u)) != nil
            // A copy keeps the original's date; stamp it with now, so other devices can tell it's newer than a deletion.
            if copied { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path) }
        }
        guard copied, error == nil else { delete(partial); return false }
        var ok = false
        NSFileCoordinator().coordinate(writingItemAt: partial, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &error) { a, b in
            if FileManager.default.fileExists(atPath: b.path) {
                ok = (try? FileManager.default.replaceItemAt(b, withItemAt: a)) != nil
            } else {
                ok = (try? FileManager.default.moveItem(at: a, to: b)) != nil
            }
        }
        if !ok { delete(partial) }
        return ok && error == nil
    }

    static func touch(_ url: URL) {
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .contentIndependentMetadataOnly, error: &error) { u in
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        }
    }

    /// Half-made copies left behind when Folio was closed mid-copy. This device's own go at once (uploads run one
    /// at a time, so none is in progress); another device's only when it's a plain file untouched for a day.
    static func sweepPartials(in folder: URL, me: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names {
            let real = realName(name)
            guard real.hasPrefix(".partial-") else { continue }
            let url = folder.appendingPathComponent(real)
            let onDisk = folder.appendingPathComponent(name)
            if real.hasPrefix(".partial-\(me)-") {
                delete(url)
                if name != real { try? FileManager.default.removeItem(at: onDisk) }
                continue
            }
            // The entry as it is on disk (an iCloud stub when it isn't downloaded here).
            guard let values = try? onDisk.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true, let date = values.contentModificationDate else { continue }
            if date < Date().addingTimeInterval(-86_400) {
                delete(url)
                if name != real { try? FileManager.default.removeItem(at: onDisk) }
            }
        }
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
