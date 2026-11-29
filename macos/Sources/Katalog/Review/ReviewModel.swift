import SwiftUI
import KatalogCore

/// State of Review mode: what the core suggests, what the user skipped, and
/// the card currently being applied. Detection lives in the core (`review.rs`);
/// what a card writes lives in `ReviewChanges.swift`.
@MainActor
final class ReviewModel: ObservableObject {
    @Published private(set) var suggestions: [ReviewSuggestion] = []
    /// Keys of suggestions the user declined. Persisted, so they stay gone.
    @Published private(set) var skipped: Set<String> {
        didSet { UserDefaults.standard.set(Array(skipped), forKey: Self.skippedKey) }
    }
    /// Books written so far for each card being applied, by suggestion key.
    @Published private(set) var progress: [String: (done: Int, total: Int)] = [:]
    /// Books a card could not change, by suggestion key.
    @Published private(set) var failures: [String: [String]] = [:]

    /// Online matches for the books in the Incomplete suggestions, by book id.
    /// No entry yet means the book is still waiting to be looked up.
    @Published private(set) var lookups: [Int64: LookupResult] = [:]
    private let cache = LookupCache(root: LibraryStore.appRoot)
    @Published private(set) var lookingUp = false

    /// Progress of the Wikidata series lookup while it runs, and why it stopped early.
    @Published private(set) var seriesProgress: (done: Int, total: Int)?
    @Published private(set) var seriesNote: String?
    private let series = SeriesLookup(root: LibraryStore.appRoot)
    private var seriesTask: Task<Void, Never>?

    private static let skippedKey = "reviewSkipped"

    init() {
        skipped = Set(UserDefaults.standard.stringArray(forKey: Self.skippedKey) ?? [])
    }

    var open: [ReviewSuggestion] {
        suggestions.filter { suggestion in
            !skipped.contains(suggestion.key)
                && !suggestion.items.allSatisfy { isSkipped($0.bookId, in: suggestion) }
        }
    }

    /// The matches a suggestion can use for a book: a cover suggestion needs
    /// one that actually has a cover.
    func candidates(for book: Book, in suggestion: ReviewSuggestion) -> [LookupCandidate] {
        guard let result = lookups[book.id], result.queries == ReviewLookup.queries(for: book).map(\.query) else { return [] }
        let all = result.candidates
        return suggestion.kind == .missingCover ? all.filter { $0.coverPath != nil } : all
    }

    /// `cancellable`: a cancelled caller (the view going away) drops the result.
    /// The series lookup's last refresh opts out, so Stop still shows what was found.
    func refresh(from store: LibraryStore, cancellable: Bool = true) async {
        // A card being applied settles the list itself, in one step.
        guard progress.isEmpty else { return }
        let fresh = await suggest(store)
        guard !(cancellable && Task.isCancelled), progress.isEmpty else { return }
        withAnimation(Self.settle) { suggestions = fresh }
    }

    func lookUp(in store: LibraryStore) async {
        guard !lookingUp else { return }
        lookingUp = true
        defer { lookingUp = false }
        let ids = Set(open.filter(\.isMissing).flatMap { suggestion in
            suggestion.items.map(\.bookId).filter { !isSkipped($0, in: suggestion) }
        })
        for book in store.books where ids.contains(book.id) {
            let result = await ReviewLookup.find(book, cache: cache)
            guard !Task.isCancelled else { return }
            withAnimation(Self.settle) { lookups[book.id] = result }
            if result.failed { return }
        }
    }

    /// The core's suggestions with whatever Wikidata is already known to say,
    /// read from the cache: no network.
    private func suggest(_ store: LibraryStore) async -> [ReviewSuggestion] {
        let skipped = Array(skipped)
        let base = await store.reviewSuggestions(skipped: skipped)
        let online = await series.known(seriesCandidates(base, store.books)).found
        return online.isEmpty ? base : await store.reviewSuggestions(online: online, skipped: skipped)
    }

    /// Books that could gain a series: without one (or with a junk one), or
    /// without a number. Each with its title minus any series part, which is
    /// what a search should use.
    private func seriesCandidates(_ base: [ReviewSuggestion], _ books: [Book]) -> [(book: Book, title: String)] {
        let junk = Set(base.filter { $0.kind == .seriesJunk }.flatMap { $0.items.map(\.bookId) })
        let titles = Dictionary(base.filter { $0.kind == .seriesInTitle }.flatMap(\.items).compactMap { item in
            item.newTitle.map { (item.bookId, $0) }
        }, uniquingKeysWith: { first, _ in first })
        return books.filter { ($0.series ?? "").isEmpty || $0.seriesIndex == nil || junk.contains($0.id) }
            .map { ($0, titles[$0.id] ?? $0.title) }
    }

    /// Ask Wikidata about the books not yet asked about, in the background.
    /// Cards are rebuilt every 25 books and at the end, not per book.
    func findSeries(in store: LibraryStore) {
        guard seriesTask == nil else { return }
        seriesNote = nil
        seriesTask = Task {
            let todo = await series.known(seriesCandidates(await store.reviewSuggestions(), store.books)).todo
            for (n, item) in todo.enumerated() {
                if Task.isCancelled { break }
                seriesProgress = (n + 1, todo.count)
                do {
                    try await series.fetch(item.book, title: item.title)
                } catch {
                    if !Task.isCancelled { seriesNote = "Stopped. \(error.localizedDescription)" }
                    break
                }
                if (n + 1) % 25 == 0 { await refresh(from: store) }
            }
            seriesProgress = nil
            seriesTask = nil
            await refresh(from: store, cancellable: false)
        }
    }

    func stopSeries() { seriesTask?.cancel() }

    private static let settle = Animation.easeInOut(duration: 0.25)

    func skip(_ suggestion: ReviewSuggestion) { skipped.insert(suggestion.key) }

    /// Skipping one book of a group leaves the rest of the group on offer.
    func skip(_ bookID: Int64, in suggestion: ReviewSuggestion) {
        skipped.insert("\(suggestion.key)#\(bookID)")
    }
    func isSkipped(_ bookID: Int64, in suggestion: ReviewSuggestion) -> Bool {
        skipped.contains("\(suggestion.key)#\(bookID)")
    }
    func restoreSkipped() { skipped = [] }

    /// Write the card's edits one book at a time. A book that fails is reported
    /// and the rest still apply; the card stays open with whatever is left.
    /// The library and the suggestions are republished once, together, after
    /// the last book: redrawing per book made the card shrink row by row and
    /// then blink out.
    /// `only` limits it to one book of the group.
    func apply(_ suggestion: ReviewSuggestion, keep: String, only: Int64? = nil,
               store: LibraryStore) async {
        let jobs = suggestion.items.filter { item in
            (only == nil || only == item.bookId) && !isSkipped(item.bookId, in: suggestion)
        }.map { item in
            (item.bookId, { (book: Book) async -> BookEdit? in suggestion.edit(for: item, book: book, keep: keep) })
        }
        await save(suggestion.key, jobs, store: store)
    }

    func apply(_ suggestion: ReviewSuggestion, picks: [(book: Book, match: LookupCandidate)],
               store: LibraryStore) async {
        await save(suggestion.key, picks.map { pick in
            (pick.book.id, { book in
                guard ReviewLookup.queries(for: book).map(\.query) == self.lookups[book.id]?.queries else { return nil }
                return await ReviewLookup.edit(for: book, from: pick.match, kind: suggestion.kind)
            })
        }, store: store)
    }

    private func save(_ key: String, _ jobs: [(Int64, (Book) async -> BookEdit?)],
                      store: LibraryStore) async {
        guard progress.isEmpty, !jobs.isEmpty else { return }
        progress[key] = (0, jobs.count)
        failures[key] = nil
        var failed: [String] = []
        for (done, job) in jobs.enumerated() {
            let (id, makeEdit) = job
            progress[key] = (done, jobs.count)
            do {
                let book = try store.book(id: id)
                if let edit = await makeEdit(book) {
                    _ = try await store.update(book, edit, refresh: false)
                }
            } catch {
                let title = store.books.first { $0.id == id }?.title ?? "Book #\(id)"
                failed.append("\(title): \(error.localizedDescription)")
            }
        }
        let fresh = await suggest(store)
        withAnimation(Self.settle) {
            progress[key] = nil
            if !failed.isEmpty { failures[key] = failed }
            suggestions = fresh
            store.refresh()
        }
    }
}
