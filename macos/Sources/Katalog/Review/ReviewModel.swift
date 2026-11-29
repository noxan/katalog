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

    func refresh(from store: LibraryStore) async {
        // A card being applied settles the list itself, in one step.
        guard progress.isEmpty else { return }
        let fresh = await store.reviewSuggestions()
        guard !Task.isCancelled, progress.isEmpty else { return }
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
        let fresh = await store.reviewSuggestions()
        withAnimation(Self.settle) {
            progress[key] = nil
            if !failed.isEmpty { failures[key] = failed }
            suggestions = fresh
            store.refresh()
        }
    }
}
