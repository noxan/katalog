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

    private static let skippedKey = "reviewSkipped"

    init() {
        skipped = Set(UserDefaults.standard.stringArray(forKey: Self.skippedKey) ?? [])
    }

    var open: [ReviewSuggestion] { suggestions.filter { !skipped.contains($0.key) } }

    func refresh(from store: LibraryStore) async {
        // A card being applied settles the list itself, in one step.
        guard progress.isEmpty else { return }
        let fresh = await store.reviewSuggestions()
        withAnimation(Self.settle) { suggestions = fresh }
    }

    private static let settle = Animation.easeInOut(duration: 0.25)

    func skip(_ suggestion: ReviewSuggestion) { skipped.insert(suggestion.key) }
    func restoreSkipped() { skipped = [] }

    /// Write the card's edits one book at a time. A book that fails is reported
    /// and the rest still apply; the card stays open with whatever is left.
    /// The library and the suggestions are republished once, together, after
    /// the last book: redrawing per book made the card shrink row by row and
    /// then blink out.
    func apply(_ suggestion: ReviewSuggestion, keep: String, store: LibraryStore) async {
        let books = Dictionary(uniqueKeysWithValues: store.books.map { ($0.id, $0) })
        let edits = suggestion.items.compactMap { item -> (Book, BookEdit)? in
            guard let book = books[item.bookId],
                  let edit = suggestion.edit(for: item, book: book, keep: keep) else { return nil }
            return (book, edit)
        }
        let key = suggestion.key
        failures[key] = nil
        var failed: [String] = []
        for (done, (book, edit)) in edits.enumerated() {
            progress[key] = (done, edits.count)
            do {
                _ = try await store.update(book, edit, refresh: false)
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
