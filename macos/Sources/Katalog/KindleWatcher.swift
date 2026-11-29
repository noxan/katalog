import AppKit
import Foundation
import KatalogCore
import OSLog

/// A mounted removable reader (Kindle) exposed as a copy target.
struct Device: Identifiable, Hashable {
    let volume: URL
    var id: URL { volume }
    var name: String { volume.lastPathComponent }
    var documents: URL { volume.appendingPathComponent("documents", isDirectory: true) }
}

/// A running Kindle send/remove, shown in the status bar while in flight.
struct KindleJob: Identifiable, Equatable {
    let id = UUID()
    let bookId: Int64
    let title: String
    let deviceName: String
    enum Kind { case send, remove }
    let kind: Kind
    var verb: String { kind == .send ? "Sending" : "Removing" }
}

extension Book {
    /// Stable, unique filename this book gets on a device. Deterministic so we
    /// can both write it and detect it — the basis of duplicate detection.
    var deviceFilename: String {
        let author = authors.first ?? "Unknown"
        let base = deviceSanitize("\(title) - \(author)")
        return "\(base).mobi"  // we convert epub → MOBI before transfer
    }
}

private func deviceSanitize(_ s: String) -> String {
    let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
    let cleaned = String(s.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) })
    let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? "_" : String(trimmed.prefix(120))
}

/// Watches mounted volumes for Kindles (a volume with `documents/` and `system/` folders).
/// Detection + copy live here — inherently platform-specific, so Foundation
/// owns them; the core just hands us the validated source path.
final class KindleWatcher: NSObject, ObservableObject {
    private static let log = Logger(subsystem: "com.katalog.app", category: "KindleWatcher")
    @Published private(set) var devices: [Device] = []
    /// Match keys for every book on the connected devices (union). Built from
    /// real epub metadata where possible, else the filename — see core file_keys.
    @Published private(set) var deviceKeys: Set<String> = []
    /// True while the background key-scan of a connected device is in flight.
    @Published private(set) var scanning = false
    /// Completed and total files in the current scan. Keys are published in
    /// batches (every ~50 files or ~0.3 s), so matches appear before this
    /// reaches the total.
    @Published private(set) var scanProgress: (done: Int, total: Int) = (0, 0)
    /// A new scan invalidates callbacks from an older mount notification.
    private var scanGeneration = UUID()
    /// Keys removed from the device since the current scan began (main only).
    /// A later batch of that scan may still carry them from a stale parse.
    private var removedThisScan: Set<String> = []
    /// In-flight send/remove operations. Owned here (not by the book detail
    /// view) so they keep running — and stay visible in the status bar — after
    /// the detail page closes. This small array is the whole "job system": a
    /// desktop app with one Kindle doesn't need a queue, persistence, or retry.
    @Published private(set) var jobs: [KindleJob] = []
    /// Last failed operation, surfaced in the reader toolbar menu until dismissed.
    @Published var lastFailure: String?

    // A user-selected security-scoped URL is stronger than the removable-volume
    // entitlement on recent macOS builds, where reading a mounted Kindle works
    // but creating files in documents/ can still be denied. Reuse the grant
    // captured by the access picker rather than the unscoped mount-list URL.
    private var authorizedVolume: URL?
    private static let volumeBookmarkKey = "kindleVolumeBookmark"

    /// Whether a send or remove for this book is currently running.
    func busy(_ book: Book) -> Bool { jobs.contains { $0.bookId == book.id } }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.volumeBookmarkKey) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                  relativeTo: nil, bookmarkDataIsStale: &stale),
               url.startAccessingSecurityScopedResource() {
                authorizedVolume = url
                if stale, let refreshed = try? url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    UserDefaults.standard.set(refreshed, forKey: Self.volumeBookmarkKey)
                }
            }
        }
        rescan()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(volumesChanged),
                       name: NSWorkspace.didMountNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumesChanged),
                       name: NSWorkspace.didUnmountNotification, object: nil)
    }

    @objc private func volumesChanged() {
        Self.log.info("volume notification")
        rescan()
    }

    /// Detecting a device is cheap (volume list + a stat), so do it synchronously
    /// — the reader shows as mounted immediately. Reading every MOBI/AZW file for
    /// its match keys is the slow part, so scan contents in the background (else
    /// init() and the mount notifications would stall the window / freeze the UI)
    /// and flag `scanning` so the UI can show a spinner until keys are ready.
    func rescan() {
        let fm = FileManager.default
        let vols = fm.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsLocalKey], options: [.skipHiddenVolumes]
        ) ?? []
        // Bookmarks resolved before a reconnect can still reference the previous
        // mount instance. Always discover and scan through the fresh mount URL.
        // Stat only local volumes: a hung network mount would block the main thread.
        devices = vols.filter {
            (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true && isKindle($0)
        }.map(Device.init(volume:))
        scanGeneration = UUID()
        removedThisScan = []
        let generation = scanGeneration
        Self.log.info("rescan: mounted=\(vols.count) kindles=\(self.devices.count)")
        guard !devices.isEmpty else {
            Self.log.info("rescan: no Kindle")
            deviceKeys = []; scanProgress = (0, 0); scanning = false; return
        }

        // Clear old keys because they may belong to a Kindle that was just
        // unplugged. Enumerating documents/ walks the device over USB, so it
        // happens in the background; the total is published once it is known.
        deviceKeys = []
        scanProgress = (0, 0)
        scanning = true
        let devices = self.devices

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            for device in devices { self.removeOrphanParts(in: device.documents) }
            let scans = devices.map { ($0, self.bookFiles(in: $0.documents)) }
            let total = scans.reduce(0) { $0 + $1.1.count }
            Self.log.info("rescan: ebook files=\(total)")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanGeneration == generation else { return }
                self.scanProgress = (0, total)
                self.scanning = total > 0
                if total == 0 { Self.log.error("rescan: no ebook files visible") }
            }
            guard total > 0 else { return }
            var done = 0
            var pending = Set<String>()
            var sinceFlush = 0
            var lastFlush = Date()
            // Coalesce main-queue hops: one per ~50 files or ~0.3 s, plus a final flush.
            func flush() {
                let batch = pending, currentDone = done
                pending = []; sinceFlush = 0; lastFlush = Date()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.scanGeneration == generation else {
                        Self.log.info("scan result ignored as stale")
                        return
                    }
                    self.deviceKeys.formUnion(batch.subtracting(self.removedThisScan))
                    self.scanProgress = (currentDone, total)
                    if currentDone == total {
                        self.scanning = false
                        Self.log.info("scan complete: files=\(total) unique keys=\(self.deviceKeys.count)")
                    }
                }
            }
            for (device, files) in scans {
                self.scanKeys(device, files: files) { keys in
                    done += 1
                    sinceFlush += 1
                    pending.formUnion(keys)
                    if sinceFlush >= 50 || done == total
                        || Date().timeIntervalSince(lastFlush) >= 0.3 { flush() }
                }
            }
        }
    }

    // MARK: - On-device key cache
    //
    // Reading every book's metadata on each connect is the slow part (see
    // rescan). We cache each file's match keys in a hidden index at the device
    // root — same idea as Calibre's metadata.calibre, but keyed on size *and*
    // mtime (Calibre uses size alone, so a same-size edit slips through) and
    // covering every book including native Amazon content Calibre's own cache
    // ignores. A reconnect then re-parses only files that are new or changed.

    private struct CacheEntry: Codable { let size: Int64; let mtime: Int64; let keys: [String] }

    private func indexURL(_ dev: Device) -> URL {
        dev.volume.appendingPathComponent(".katalog-index.json")
    }

    /// A file's device-relative path — the index key. Relative so the cache
    /// survives the mount moving (e.g. /Volumes/Kindle → /Volumes/Kindle 1).
    private func lpath(_ file: URL, on dev: Device) -> String {
        let prefix = dev.volume.path.hasSuffix("/") ? dev.volume.path : dev.volume.path + "/"
        return file.path.hasPrefix(prefix) ? String(file.path.dropFirst(prefix.count)) : file.path
    }

    /// Serializes every read-modify-write of the on-device index: sends, removes
    /// and the background scan all touch it from different threads. Never held
    /// across main-queue hops or file parsing.
    private let indexLock = NSLock()

    private func loadIndex(_ dev: Device) -> [String: CacheEntry] {
        // A hostile or corrupt device index must not exhaust memory.
        // Regular files only: a symlink (to /dev/zero, a huge file) or FIFO
        // would dodge the size check or block the read.
        let vals = try? indexURL(dev).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard vals?.isRegularFile == true, (vals?.fileSize ?? 0) <= 32 * 1024 * 1024 else { return [:] }
        return (try? JSONDecoder().decode(
            [String: CacheEntry].self, from: Data(contentsOf: indexURL(dev)))) ?? [:]
    }

    /// Match keys for every book on a device, re-parsing only files whose size
    /// or mtime changed since the last connect. Rewrites the on-device index
    /// when anything was added, changed, or removed. Index keys are paths
    /// relative to the volume, so the cache survives the mount moving (e.g.
    /// /Volumes/Kindle → /Volumes/Kindle 1).
    private func scanKeys(_ dev: Device, files: [URL], publish: (Set<String>) -> Void) {
        let old = loadIndex(dev)
        Self.log.info("key scan started: files=\(files.count) cached=\(old.count)")
        var fresh: [String: CacheEntry] = [:]
        var dirty = false
        var changesSinceSave = 0
        var lastSave = Date()
        var cacheHits = 0
        var parsed = 0
        var failures = 0

        let scanned = Set(files.map { lpath($0, on: dev) })

        func save() {
            // Merge under the lock: keep entries a concurrent send recorded for
            // files this scan never listed (still present on disk), else the
            // rewrite from `fresh` would drop them.
            indexLock.lock(); defer { indexLock.unlock() }
            // Scanned files not yet processed keep their old entry, so an
            // interrupted scan doesn't discard the cache for the rest.
            var merged = fresh
            for (key, entry) in old where merged[key] == nil && scanned.contains(key) {
                merged[key] = entry
            }
            for (key, entry) in loadIndex(dev)
            where merged[key] == nil && !scanned.contains(key)
                && FileManager.default.fileExists(
                    atPath: dev.volume.appendingPathComponent(key).path) {
                merged[key] = entry
            }
            guard let data = try? JSONEncoder().encode(merged) else { return }
            // Atomic replacement avoids leaving a truncated index if the Kindle
            // is unplugged during a long first scan.
            try? data.write(to: indexURL(dev), options: .atomic)
        }

        for file in files {
            let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let mtime = Int64(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            let key = lpath(file, on: dev)
            let entry: CacheEntry
            if let hit = old[key], hit.size == size, hit.mtime == mtime {
                entry = hit
                cacheHits += 1
            } else {
                do {
                    entry = CacheEntry(size: size, mtime: mtime,
                                       keys: try fileKeys(path: file.path))
                    parsed += 1
                } catch {
                    entry = CacheEntry(size: size, mtime: mtime, keys: [])
                    failures += 1
                }
                dirty = true
                changesSinceSave += 1
            }
            fresh[key] = entry
            publish(Set(entry.keys))

            // Preserve useful work during a first scan, but each save rewrites
            // the whole index over USB, so checkpoint sparingly.
            if changesSinceSave >= 200
                || (changesSinceSave > 0 && Date().timeIntervalSince(lastSave) >= 10) {
                save()
                changesSinceSave = 0
                lastSave = Date()
            }
        }
        if dirty || fresh.count != old.count { save() }
        Self.log.info("key scan finished: cache hits=\(cacheHits) parsed=\(parsed) failures=\(failures)")
    }

    /// Delete `.<uuid>.mobi.part` files an unplug mid-send left behind; only
    /// those, never other hidden files.
    private func removeOrphanParts(in root: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(".") && name.hasSuffix(".mobi.part") {
            let url = root.appendingPathComponent(name)
            // A rescan can run mid-send; leave recent parts to their copy.
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let mtime, mtime < Date().addingTimeInterval(-3600) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static let ebookExts: Set<String> = ["epub", "mobi", "azw", "azw3", "prc", "kfx"]

    /// Recursively find ebook files under a device — Kindles organize books in
    /// Author/ subfolders. Skips hidden/AppleDouble files and .sdr sidecars.
    private func bookFiles(in root: URL) -> [URL] {
        guard let en = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else {
            Self.log.error("cannot enumerate Kindle documents directory")
            return []
        }
        var files: [URL] = []
        for case let url as URL in en {
            if url.pathComponents.contains(where: { $0.hasSuffix(".sdr") }) { continue }
            if Self.ebookExts.contains(url.pathExtension.lowercased()) { files.append(url) }
        }
        return files
    }

    /// Match keys per book, memoized on title+isbn. `onDevice` is called for
    /// every visible tile on every render; without this each one crossed the FFI
    /// boundary into Rust just to rebuild the same key set.
    private var keyCache: [String: Set<String>] = [:]

    /// Whether this book is on a connected device — same match-key primitive the
    /// core uses for duplicate detection, so import dedup and this agree.
    func onDevice(_ book: Book) -> Bool {
        guard !deviceKeys.isEmpty else { return false }  // no reader: nothing to match
        let cacheKey = "\(book.title)\u{1}\(book.isbn ?? "")"
        let keys = keyCache[cacheKey] ?? {
            let keys = Set(bookKeys(title: book.title, isbn: book.isbn))
            keyCache[cacheKey] = keys
            return keys
        }()
        return !keys.isDisjoint(with: deviceKeys)
    }

    private func isKindle(_ vol: URL) -> Bool {
        // Structural, not by name: a renamed Kindle still has both folders.
        let fm = FileManager.default
        func isDir(_ name: String) -> Bool {
            var d: ObjCBool = false
            return fm.fileExists(atPath: vol.appendingPathComponent(name).path, isDirectory: &d) && d.boolValue
        }
        return isDir("documents") && isDir("system")
    }

    @MainActor private func requestAccess(to device: Device) -> Device? {
        let panel = NSOpenPanel()
        panel.message = "Choose your Kindle to let Katalog send and remove books."
        panel.prompt = "Allow Access"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = device.volume
        guard panel.runModal() == .OK, let url = panel.url,
              let bookmark = try? url.bookmarkData(options: .withSecurityScope,
                                                   includingResourceValuesForKeys: nil,
                                                   relativeTo: nil) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        UserDefaults.standard.set(bookmark, forKey: Self.volumeBookmarkKey)
        authorizedVolume = url
        rescan()
        return Device(volume: url)
    }

    private func withAccess(to device: Device, _ operation: (Device) throws -> Void) async throws {
        do { try operation(device) }
        catch {
            let e = error as NSError
            let denied = (e.domain == NSCocoaErrorDomain &&
                          [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(e.code)) ||
                         (e.domain == NSPOSIXErrorDomain && [EACCES, EPERM].contains(Int32(e.code)))
            guard denied, let authorized = await requestAccess(to: device) else { throw error }
            try operation(authorized)
        }
    }

    // MARK: - Owned operations
    //
    // These run the work in a watcher-owned task and track it in `jobs`, so it
    // survives the book detail page closing and shows in the status bar. The
    // view kicks one off and forgets it.

    /// Convert `epubPath` to MOBI and copy it to the reader, in the background.
    func send(_ book: Book, epubPath: String, to device: Device) {
        let job = KindleJob(bookId: book.id, title: book.title, deviceName: device.name, kind: .send)
        lastFailure = nil
        jobs.append(job)
        Task.detached { [weak self] in
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("mobi")
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                try convertEpubToMobi(epubPath: epubPath, outPath: tmp.path)
                try await self?.withAccess(to: device) {
                    try self?.performTransfer(book, from: tmp.path, to: $0)
                }
                await self?.finish(job, error: nil)
            } catch { await self?.finish(job, error: error.localizedDescription) }
        }
    }

    /// Delete this book's copies from the reader, in the background.
    func remove(_ book: Book, from device: Device) {
        let job = KindleJob(bookId: book.id, title: book.title, deviceName: device.name, kind: .remove)
        lastFailure = nil
        jobs.append(job)
        Task.detached { [weak self] in
            do {
                try await self?.withAccess(to: device) { try self?.performRemove(book, from: $0) }
                await self?.finish(job, error: nil)
            }
            catch { await self?.finish(job, error: error.localizedDescription) }
        }
    }

    /// Drop a finished job and surface any failure. Hops to main for @Published.
    @MainActor private func finish(_ job: KindleJob, error: String?) {
        jobs.removeAll { $0.id == job.id }
        if let error { lastFailure = "\(job.verb) \(job.title): \(error)" }
    }

    /// Copy the epub at `srcPath` into the device's documents folder under the
    /// book's stable `deviceFilename`. Overwrites an existing copy of the same
    /// book; refresh the scan so the "on device" state updates.
    private func performTransfer(_ book: Book, from srcPath: String, to device: Device) throws {
        let fm = FileManager.default
        let src = URL(fileURLWithPath: srcPath)
        let dest = device.documents.appendingPathComponent(book.deviceFilename)
        // Copy to a hidden temp name first (the scanner skips dotfiles), then swap
        // it in, so an unplug or full disk mid-copy never costs the existing copy.
        let part = device.documents.appendingPathComponent(".\(UUID().uuidString).mobi.part")
        do {
            try fm.copyItem(at: src, to: part)
            // rename(2) overwrites atomically on the Kindle's FAT volume;
            // replaceItemAt needs a replacement directory FAT may not offer.
            guard rename(part.path, dest.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            try? fm.removeItem(at: part)
            let e = error as NSError
            if e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC)
                || (e.userInfo[NSUnderlyingErrorKey] as? NSError).map({
                    $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC) }) == true {
                throw NSError(domain: "Katalog", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "Not enough space on the Kindle to replace this book; free up space or remove it first."])
            }
            throw error
        }
        // Record the file we just wrote in the on-device index so the next
        // reconnect reuses its keys instead of re-parsing it. Keys come from
        // fileKeys (the same primitive scanKeys uses), so this entry is
        // indistinguishable from one a full scan would produce.
        let vals = try? dest.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let entry = CacheEntry(
            size: Int64(vals?.fileSize ?? 0),
            mtime: Int64(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0),
            keys: (try? fileKeys(path: dest.path)) ?? [])
        indexLock.lock()
        var index = loadIndex(device)
        index[lpath(dest, on: device)] = entry
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: indexURL(device), options: .atomic)
        }
        indexLock.unlock()
        // Update the "on device" state directly rather than kicking off a full
        // background rescan (which lands late and briefly flips the button back
        // to its pre-send state). Callers run this off-main, so hop back to
        // touch the @Published set.
        let added = bookKeys(title: book.title, isbn: book.isbn)
        DispatchQueue.main.async { self.deviceKeys.formUnion(added) }
    }

    /// Delete this book's copies from the device. A file goes only if it shares
    /// an ISBN, is the file Katalog wrote (`deviceFilename`), or matches by title
    /// and its author is confirmed to match — a different book with the same
    /// title must survive. Also clears the `.sdr` sidecar folder Kindle keeps.
    private func performRemove(_ book: Book, from device: Device) throws {
        let fm = FileManager.default
        let keys = Set(bookKeys(title: book.title, isbn: book.isbn))
        let bookAuthors = book.authors.flatMap(Self.authorForms)
        indexLock.lock()
        let index = loadIndex(device)
        indexLock.unlock()
        var removedKeys: [String] = []
        var skipped = false
        for file in bookFiles(in: device.documents) {
            let key = lpath(file, on: device)
            // The cache only nominates candidates (parsing every file made remove
            // slow). A stale or forged entry must not delete a different book, so
            // re-derive keys from the live file and apply the match rule to those.
            // Trust the entry only while size and mtime still match the file.
            let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let mtime = Int64(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            let fresh = index[key].flatMap { $0.size == size && $0.mtime == mtime ? $0 : nil }
            let cached = Set(fresh?.keys ?? [])
            guard cached.isEmpty ? true : !cached.isDisjoint(with: keys) else { continue }
            guard let live = try? fileKeys(path: file.path) else { continue }
            let fileK = Set(live)
            guard !fileK.isDisjoint(with: keys) else { continue }
            let sharesISBN = fileK.intersection(keys).contains { $0.hasPrefix("isbn:") }
            if !sharesISBN && file.lastPathComponent != book.deviceFilename {
                let deviceAuthors = fileAuthors(path: file.path).flatMap(Self.authorForms)
                if deviceAuthors.isEmpty || Set(deviceAuthors).isDisjoint(with: bookAuthors) {
                    skipped = true
                    continue
                }
            }
            try fm.removeItem(at: file)
            removedKeys.append(key)
            let sidecar = file.deletingPathExtension().appendingPathExtension("sdr")
            if fm.fileExists(atPath: sidecar.path) { try? fm.removeItem(at: sidecar) }
        }
        // Drop the deleted files from the on-device index now, so it doesn't
        // carry dead entries until the next reconnect rebuilds it.
        if !removedKeys.isEmpty {
            indexLock.lock()
            var current = loadIndex(device)
            for key in removedKeys { current.removeValue(forKey: key) }
            if let data = try? JSONEncoder().encode(current) {
                try? data.write(to: indexURL(device), options: .atomic)
            }
            indexLock.unlock()
        }
        // ponytail: subtract the removed book's keys directly — correct for the
        // usual single connected Kindle. A book shared across two mounted devices
        // would need per-device key sets; mount/unmount rescan rebuilds the union.
        // Callers run this off the main thread (the scan is slow I/O), so hop back
        // to update the @Published set.
        if !removedKeys.isEmpty {
            DispatchQueue.main.async {
                self.removedThisScan.formUnion(keys)
                self.deviceKeys.subtract(keys)
            }
        }
        else if skipped {
            throw NSError(domain: "Katalog", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Found a book with this title on the device, but couldn't confirm it is the same book. Remove it in Finder."])
        }
    }

    /// Normalized author names: a MOBI author string may join several with ";"
    /// or "&". Each becomes a sorted token set, so "Le Guin, Ursula K." equals
    /// "Ursula K. Le Guin".
    private static func authorForms(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == ";" || $0 == "&" }).compactMap { part in
            let tokens = part.lowercased()
                .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
                .map(String.init).sorted()
            return tokens.isEmpty ? nil : tokens.joined(separator: " ")
        }
    }
}
