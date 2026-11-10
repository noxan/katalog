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
    private var lookupTask: Task<Void, Never>?

    private static let skippedKey = "reviewSkipped"

    init() {
        skipped = Set(UserDefaults.standard.stringArray(forKey: Self.skippedKey) ?? [])
    }

    /// Suggestions worth showing: not skipped, and a coverless book only once
    /// a cover was found for it — a card with nothing to offer is noise.
    var open: [ReviewSuggestion] {
        suggestions.filter { suggestion in
            !skipped.contains(suggestion.key)
                && !suggestion.items.allSatisfy { isSkipped($0.bookId, in: suggestion) }
                && (suggestion.kind != .missingCover
                    || suggestion.items.contains { !candidates(for: $0.bookId, in: suggestion).isEmpty })
        }
    }

    /// The matches a suggestion can use for a book: a cover suggestion needs
    /// one that actually has a cover.
    func candidates(for bookID: Int64, in suggestion: ReviewSuggestion) -> [LookupCandidate] {
        let all = lookups[bookID]?.candidates ?? []
        return suggestion.kind == .missingCover ? all.filter { $0.coverPath != nil } : all
    }

    func refresh(from store: LibraryStore) async {
        // A card being applied settles the list itself, in one step.
        guard progress.isEmpty else { return }
        let fresh = await store.reviewSuggestions()
        withAnimation(Self.settle) { suggestions = fresh }
        lookUp(in: store)
    }

    /// Look up the incomplete books online, one at a time, in the background.
    /// Restarted whenever the library changes; answers already cached cost nothing.
    private func lookUp(in store: LibraryStore) {
        let ids = Set(suggestions.filter { $0.isMissing && !skipped.contains($0.key) }
            .flatMap { $0.items.map(\.bookId) })
        let books = store.books.filter { ids.contains($0.id) }
        let cache = self.cache
        lookupTask?.cancel()
        lookupTask = Task { [weak self] in
            for book in books {
                guard let self, !Task.isCancelled else { return }
                let queries = ReviewLookup.queries(for: book).map(\.query)
                if let have = self.lookups[book.id], have.queries == queries, !have.failed { continue }
                let result = await ReviewLookup.find(book, cache: cache)
                guard !Task.isCancelled else { return }
                withAnimation(Self.settle) { self.lookups[book.id] = result }
                if result.failed { return }  // offline: stop, try again on the next refresh
            }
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
        let books = Dictionary(uniqueKeysWithValues: store.books.map { ($0.id, $0) })
        let edits = suggestion.items.compactMap { item -> (Book, BookEdit)? in
            guard only == nil || only == item.bookId, !isSkipped(item.bookId, in: suggestion),
                  let book = books[item.bookId],
                  let edit = suggestion.edit(for: item, book: book, keep: keep) else { return nil }
            return (book, edit)
        }
        await save(suggestion.key, edits.map { pair in (pair.0, { pair.1 }) }, store: store)
    }

    /// Apply the chosen online matches of an Incomplete card.
    func apply(_ suggestion: ReviewSuggestion, picks: [(book: Book, match: LookupCandidate)],
               store: LibraryStore) async {
        let kind = suggestion.kind
        await save(suggestion.key, picks.map { pick in
            (pick.book, { await ReviewLookup.edit(for: pick.book, from: pick.match, kind: kind) })
        }, store: store)
    }

    private func save(_ key: String, _ jobs: [(book: Book, edit: () async -> BookEdit)],
                      store: LibraryStore) async {
        failures[key] = nil
        var failed: [String] = []
        for (done, (book, edit)) in jobs.enumerated() {
            progress[key] = (done, jobs.count)
            do {
                _ = try await store.update(book, await edit(), refresh: false)
            } catch {
                NSLog("Katalog: review edit failed for \(book.filePath): \(error)")
                failed.append("\(book.title): \(error.localizedDescription)")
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
