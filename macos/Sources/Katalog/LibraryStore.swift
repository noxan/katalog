import Foundation
import KatalogCore

// Book is Equatable/Hashable from the core; give it Identifiable for SwiftUI.
extension Book: Identifiable {}

/// A user-picked folder is only reachable across launches under the App Sandbox
/// via a security-scoped bookmark. Unsandboxed every call degrades to a no-op —
/// the plain path in UserDefaults is enough there — so this is safe either way.
/// ponytail: access is started once and never stopped; the library folder stays
/// open for the process lifetime, which is exactly how long we need it.
private enum Bookmark {
    static func save(_ url: URL, key: String) {
        let data = try? url.bookmarkData(options: .withSecurityScope,
                                         includingResourceValuesForKeys: nil,
                                         relativeTo: nil)
        UserDefaults.standard.set(data, forKey: key)
    }

    static func clear(key: String) { UserDefaults.standard.removeObject(forKey: key) }

    /// Resolve a saved bookmark and open access to it. Returns the folder, or
    /// nil when there is no bookmark (unsandboxed, or the default location).
    static func resolve(key: String) -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource()
        else { return nil }
        if stale { save(url, key: key) }  // volumes move; re-stamp while we can
        return url
    }

    /// Remember one more folder under `key`, for folders the library has left
    /// but whose books it still references.
    static func append(_ url: URL, key: String) {
        guard let data = try? url.bookmarkData(options: .withSecurityScope,
                                               includingResourceValuesForKeys: nil,
                                               relativeTo: nil) else { return }
        let d = UserDefaults.standard
        d.set((d.array(forKey: key) as? [Data] ?? []) + [data], forKey: key)
    }

    /// Open access to every folder remembered with `append`.
    static func resolveAll(key: String) {
        for data in UserDefaults.standard.array(forKey: key) as? [Data] ?? [] {
            var stale = false
            _ = (try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                          relativeTo: nil, bookmarkDataIsStale: &stale))?
                .startAccessingSecurityScopedResource()
        }
    }
}

/// What an import could not bring in, plus how many books it did.
struct ImportReport {
    struct Failure { let name: String; let reason: String }
    var imported = 0
    var failed: [Failure] = []
}

/// Observable wrapper around the Rust core `Library`, plus persisted settings.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var books: [Book] = []
    @Published var bookToReveal: Int64?
    /// Set by the detail view to filter the grid; ContentView copies it into the search field.
    @Published var filterRequest: String?

    /// Where imported epubs are stored. Changing it re-opens the library. Set it
    /// through `changeBooksDir` so the bookmark stays in step.
    @Published private(set) var booksDir: String {
        didSet {
            UserDefaults.standard.set(booksDir, forKey: "booksDir")
            reopen()
        }
    }
    /// Copy files into the library on import (vs. reference in place).
    @Published var copyOnImport: Bool {
        didSet { UserDefaults.standard.set(copyOnImport, forKey: "copyOnImport") }
    }
    /// Sort copied files into Author/Title folders.
    @Published var keepOrganized: Bool {
        didSet { UserDefaults.standard.set(keepOrganized, forKey: "keepOrganized") }
    }

    /// Set when the chosen books folder couldn't be opened and the default one
    /// is used for this session instead. The saved preference is left alone.
    @Published var openError: String?

    private var lib: Library

    /// Library root (Application Support/Katalog). The db lives here always;
    /// only the books folder is user-configurable.
    static let appRoot: URL = {
        let fm = FileManager.default
        return try! fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                           appropriateFor: nil, create: true)
            .appendingPathComponent("Katalog", isDirectory: true)
    }()

    static var defaultBooksDir: String {
        appRoot.appendingPathComponent("Books", isDirectory: true).path
    }

    private static var dbPath: String {
        appRoot.appendingPathComponent("library.db").path
    }

    private static let bookmarkKey = "booksDirBookmark"
    /// Earlier library folders that still hold books left in place.
    private static let formerDirsKey = "formerBooksDirBookmarks"

    /// Open the library, falling back to the default books folder when the
    /// chosen one is unreachable (unplugged drive, stale bookmark). Returns
    /// the failed path as the second value.
    private static func open(booksDir: String) -> (Library, String?) {
        do {
            return (try Library.open(dbPath: dbPath, booksDir: booksDir), nil)
        } catch {
            return (try! Library.open(dbPath: dbPath, booksDir: defaultBooksDir), booksDir)
        }
    }

    convenience init() {
        let d = UserDefaults.standard
        // A resolved bookmark wins over the stored path: it follows the folder
        // if the user moved or renamed it, and it opens sandbox access.
        let dir = Bookmark.resolve(key: Self.bookmarkKey)?.path
            ?? d.string(forKey: "booksDir") ?? Self.defaultBooksDir
        Bookmark.resolveAll(key: Self.formerDirsKey)
        let (library, error) = Self.open(booksDir: dir)
        self.init(library: library, booksDir: dir,
                  copyOnImport: d.object(forKey: "copyOnImport") as? Bool ?? true,
                  keepOrganized: d.object(forKey: "keepOrganized") as? Bool ?? true)
        openError = error
    }

    /// Another process (katalog-mcp) posts this after editing the library. The
    /// C callback can't capture, so it re-posts locally for the store to observe.
    /// ponytail: neither observer is ever removed; the store lives as long as
    /// the process.
    private static let externalChange: Notification.Name = {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: LibraryStore.externalChange, object: nil)
                }
            },
            "org.stromer.katalog.library-changed" as CFString, nil, .deliverImmediately)
        return Notification.Name("org.stromer.katalog.library-changed.local")
    }()

    init(library: Library, booksDir: String, copyOnImport: Bool, keepOrganized: Bool) {
        self.lib = library
        self.booksDir = booksDir
        self.copyOnImport = copyOnImport
        self.keepOrganized = keepOrganized
        NotificationCenter.default.addObserver(forName: Self.externalChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
        // One-time fill of fields older imports never read from their files.
        Task { [lib] in
            let n = await Task.detached(priority: .utility) {
                (try? lib.backfillFromFiles()) ?? 0
            }.value
            if n > 0 { refresh() }
        }
    }

    /// Point the library at another folder; nil means the default location.
    /// With `moveBooks` the managed files move there first. Books that stay
    /// behind (by choice, or because a move failed) remain in the library and
    /// reachable, but are no longer managed. Returns one message per book that
    /// could not be moved. Call while the open panel's grant is still live: the
    /// bookmark has to be taken then.
    func changeBooksDir(to url: URL?, moveBooks: Bool) async -> [String] {
        let old = booksDir
        let target = url?.path ?? Self.defaultBooksDir
        var failed: [String] = []
        if moveBooks {
            activeImports += 1  // keeps the restored-books scan out of the way
            defer { activeImports -= 1 }
            let lib = self.lib
            failed = await Task.detached(priority: .userInitiated) {
                do { return try lib.moveBooks(newDir: target) }
                catch { return [error.localizedDescription] }
            }.value
        }
        if (!moveBooks || !failed.isEmpty) && old != Self.defaultBooksDir {
            Bookmark.append(URL(fileURLWithPath: old, isDirectory: true), key: Self.formerDirsKey)
        }
        if let url { Bookmark.save(url, key: Self.bookmarkKey) }
        else { Bookmark.clear(key: Self.bookmarkKey) }
        booksDir = target
        return failed
    }

    private func reopen() {
        (lib, openError) = Self.open(booksDir: booksDir)
        refresh()
    }

    func refresh() {
        // Keep the last good list: a transient DB error must not blank the UI.
        do { books = try lib.list() } catch { NSLog("Katalog: refresh failed: \(error)") }
    }

    /// User imports currently running; drives the toolbar spinner. `books` only
    /// catches up when a batch finishes, so `importRestoredBooks` must not scan
    /// meanwhile: it would index files already copied but not yet listed.
    @Published private(set) var activeImports = 0 {
        didSet { if activeImports == 0 { importProgress = (0, 0); cancelRequested = false } }
    }
    private var restoring = false

    /// Files finished and files queued across the running batch imports.
    @Published private(set) var importProgress: (done: Int, total: Int) = (0, 0)
    private var cancelRequested = false

    /// Stop after the chunk in flight; books already imported stay.
    func cancelImports() { cancelRequested = true }

    /// ponytail: progress and cancel work per chunk, with no callback from the
    /// core. Each chunk costs one extra library listing; add a per-file callback
    /// if 20-book steps ever feel coarse.
    private static let importChunk = 20

    /// Files the last import(s) could not bring in, shown once as an alert.
    /// Stays nil when everything imported, so a clean import is silent.
    @Published var importReport: ImportReport?

    private func report(imported: Int, failed: [ImportReport.Failure]) {
        guard !failed.isEmpty || importReport != nil else { return }
        var r = importReport ?? ImportReport()
        r.imported += imported
        r.failed += failed
        importReport = r
    }

    /// Import files whose duplicate prompt the user already resolved. Parsing +
    /// copying is seconds of work per book, so it runs off the main thread.
    /// ponytail: `Library` is Sendable (the Rust side is mutex-guarded), so the
    /// detached task can hold it directly.
    func importAll(_ urls: [URL]) async {
        activeImports += 1
        defer { activeImports -= 1 }
        let (lib, copy, organize) = (self.lib, copyOnImport, keepOrganized)
        let (lastID, failed) = await Task.detached(priority: .userInitiated) {
            var lastID: Int64?
            var failed: [ImportReport.Failure] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    lastID = try lib.import(epubPath: url.path, copy: copy, organize: organize).id
                } catch {
                    failed.append(.init(name: url.lastPathComponent, reason: error.localizedDescription))
                }
            }
            return (lastID, failed)
        }.value
        refresh()  // one list() for the whole batch, not one per book
        if let lastID { bookToReveal = lastID }
        report(imported: urls.count - failed.count, failed: failed)
    }

    /// Flatten a drop/pick selection into epub files, recursively walking every
    /// selected folder. NSOpenPanel returns security-scoped URLs in a sandbox;
    /// access must begin before enumeration or FileManager can see the selected
    /// directory but silently omit protected descendants.
    nonisolated func epubURLs(from urls: [URL]) -> [URL] {
        let fm = FileManager.default
        return urls.flatMap { url -> [URL] in
            // Keep parent access for the process lifetime: importBatch runs
            // asynchronously after this method returns and needs the same grant
            // to open the descendant URLs discovered here.
            _ = url.startAccessingSecurityScopedResource()

            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
            guard isDir.boolValue else {
                return url.pathExtension.lowercased() == "epub" ? [url] : []
            }

            guard let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var epubs: [URL] = []
            for case let child as URL in enumerator {
                if child.pathExtension.lowercased() == "epub" { epubs.append(child) }
            }
            return epubs
        }
    }

    /// Import a batch: files with no match are imported immediately; files that
    /// match an existing book come back as prompts for the user to resolve.
    /// One core call for the whole batch — it parses each epub once and builds
    /// the match index once, instead of a parse-and-scan per file per phase.
    func importBatch(_ urls: [URL]) async -> [DuplicatePrompt] {
        activeImports += 1
        defer { activeImports -= 1 }
        let (lib, copy, organize) = (self.lib, copyOnImport, keepOrganized)
        importProgress.total += urls.count
        // Chunks keep duplicate detection intact: earlier chunks are already in
        // the library when the next one is matched against it.
        var outcomes: [ImportOutcome] = []
        var start = 0
        while start < urls.count, !cancelRequested {
            let chunk = Array(urls[start..<min(start + Self.importChunk, urls.count)])
            outcomes += await Task.detached(priority: .userInitiated) { () -> [ImportOutcome] in
                let scoped = chunk.filter { $0.startAccessingSecurityScopedResource() }
                defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
                do {
                    return try lib.importBatch(epubPaths: chunk.map(\.path), copy: copy, organize: organize)
                } catch {
                    // The library itself couldn't be read: nothing was imported.
                    return chunk.map { _ in .failed(reason: error.localizedDescription) }
                }
            }.value
            start += chunk.count
            importProgress.done += chunk.count
            refresh()  // books appear as each chunk lands
        }

        var prompts: [DuplicatePrompt] = []
        var failed: [ImportReport.Failure] = []
        var imported = 0
        var lastID: Int64?
        for (url, outcome) in zip(urls, outcomes) {
            switch outcome {
            case .imported(let id):
                imported += 1
                lastID = id
            case .duplicate(let hit): prompts.append(DuplicatePrompt(url: url, hit: hit))
            case .failed(let reason): failed.append(.init(name: url.lastPathComponent, reason: reason))
            }
        }
        if let lastID { bookToReveal = lastID }
        report(imported: imported, failed: failed)
        return prompts
    }

    /// True when the book's file lives inside the managed library folder.
    /// Referenced (in-place) files are never touched, like the Rust core.
    func isManaged(_ book: Book) -> Bool {
        let root = URL(fileURLWithPath: booksDir, isDirectory: true).standardizedFileURL.path
        let path = URL(fileURLWithPath: book.filePath).standardizedFileURL.path
        return path.hasPrefix(root + "/")
    }

    /// Move the ebook to the system Trash before removing its database row.
    /// Finder records the original path, so its Put Back action restores the
    /// file to the managed library folder instead of losing it permanently.
    func remove(_ stale: Book) {
        // The caller's copy may predate an external edit that moved the file.
        guard let book = (try? lib.get(id: stale.id)) ?? nil else { refresh(); return }
        let url = URL(fileURLWithPath: book.filePath)
        if isManaged(book), FileManager.default.fileExists(atPath: url.path),
           (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) == nil {
            return // Never drop the index when moving the file failed.
        }
        // Off main: the core's write lock may be held by an import in progress.
        let lib = self.lib
        Task {
            await Task.detached(priority: .userInitiated) { try? lib.remove(id: book.id) }.value
            refresh()
        }
    }

    /// Finder does not publish a dedicated "Put Back" notification. When the
    /// app becomes active after a Trash/Finder operation, find EPUBs restored
    /// inside the managed folder that have no database row and index them in
    /// place. This also recovers files copied into the managed folder manually.
    func importRestoredBooks() async {
        guard activeImports == 0, !restoring else { return }
        restoring = true
        defer { restoring = false }
        let root = URL(fileURLWithPath: booksDir, isDirectory: true)
        let known = Set(books.map { URL(fileURLWithPath: $0.filePath).standardizedFileURL.path })
        let lib = self.lib
        // Walking the whole library is slow, so enumerate + filter off the main thread.
        let imported = await Task.detached(priority: .utility) { [self] () -> Bool in
            let candidates = epubURLs(from: [root]).filter {
                !known.contains($0.standardizedFileURL.path)
            }
            for url in candidates {
                // The file is already in the managed folder. Copying it would
                // select the same organized destination as its source.
                _ = try? lib.import(epubPath: url.path, copy: false, organize: false)
            }
            return !candidates.isEmpty
        }.value
        if imported { refresh() }
    }

    func book(id: Int64) throws -> Book {
        guard let book = try lib.get(id: id) else { throw CocoaError(.fileNoSuchFile) }
        return book
    }

    /// Apply edited metadata (index + epub file + optional cover). Throws the
    /// core's error so the caller can show why it failed.
    /// A caller saving several books passes `refresh: false` and calls
    /// `refresh()` once at the end, so the library redraws once, not per book.
    func update(_ book: Book, _ edit: BookEdit, refresh: Bool = true) async throws -> Book {
        let lib = self.lib
        let updated = try await Task.detached(priority: .userInitiated) {
            try lib.update(id: book.id, edit: edit)
        }.value
        if refresh { self.refresh() }
        return updated
    }

    func cachePageCount(_ book: Book) async throws -> Book {
        let lib = self.lib
        let updated = try await Task.detached(priority: .utility) {
            try lib.cachePageCount(id: book.id)
        }.value
        if let i = books.firstIndex(where: { $0.id == book.id }) { books[i] = updated }
        return updated
    }

    /// Suggestions for Review mode. Scans the whole catalog, so off the main thread.
    func reviewSuggestions(online: [OnlineSeries] = [], skipped: [String] = []) async -> [ReviewSuggestion] {
        let lib = self.lib
        return await Task.detached(priority: .utility) {
            (try? lib.reviewSuggestions(online: online, skipped: skipped)) ?? []
        }.value
    }

    /// Absolute path of the managed epub, validated for transfer.
    func transferPath(_ book: Book) throws -> String {
        try lib.prepareTransfer(id: book.id)
    }
}
