import KatalogCore

/// One field edit on one book, as shown in a review card.
struct ReviewChange: Identifiable {
    let field: String
    let from: String
    let to: String
    /// Shown for context only: the book already has this value.
    var alreadySet = false
    var id: String { field }
}

extension ReviewSuggestion: Identifiable {
    public var id: String { key }
}

/// What a suggestion means for a book. The card shows `changes`; applying it
/// saves `edit`. Both come from the same place so they cannot disagree.
extension ReviewSuggestion {
    var isMissing: Bool { kind == .missingIdentity || kind == .missingCover }

    /// The edit that brings `book` in line with `keep`, the name chosen on the
    /// card. `nil` when the book already matches or the kind has nothing to write.
    func edit(for item: ReviewItem, book: Book, keep: String) -> BookEdit? {
        let keep = keep.trimmingCharacters(in: .whitespaces)
        // Clearing needs no name.
        guard !keep.isEmpty || kind == .seriesJunk else { return nil }
        var title = book.title, authors = book.authors
        var series = book.series, index = book.seriesIndex
        switch kind {
        case .authorSpelling:
            // Replace the one spelling; a co-author list keeps its order, and
            // a book that somehow held both spellings ends up with one.
            authors = []
            for author in book.authors.map({ $0 == item.current ? keep : $0 })
            where !authors.contains(author) {
                authors.append(author)
            }
        case .authorSplit:
            authors = item.newAuthors
        case .seriesName:
            series = keep
        case .seriesInTitle:
            title = item.newTitle ?? title
            series = keep
            index = Self.index(book, into: series, item.newIndex)
        case .seriesFound:
            // Only a book still as it was: its series as recorded on the card,
            // or none/junk when the card has none.
            let now = (book.series ?? "").trimmingCharacters(in: .whitespaces)
            guard now == item.current || item.current.isEmpty && isJunkSeriesName(name: now) else { return nil }
            // A series the book already has stays as spelled; it only gains the number.
            series = item.current.isEmpty ? keep : book.series
            index = Self.index(book, into: series, item.newIndex)
        case .seriesSibling:
            // Only a book still as it was: with no series, or the junk one named.
            guard (book.series ?? "").trimmingCharacters(in: .whitespaces) == item.current else { return nil }
            series = keep
            index = Self.index(book, into: series, nil)
        case .seriesJunk:
            guard (book.series ?? "").trimmingCharacters(in: .whitespaces) == item.current else { return nil }
            series = nil
            index = nil
        case .missingIdentity, .missingCover:
            return nil
        }
        guard title != book.title || authors != book.authors
                || series != book.series || index != book.seriesIndex else { return nil }
        return BookEdit(title: title, authors: authors, series: series, seriesIndex: index,
                        publisher: book.publisher, isbn: book.isbn, language: book.language,
                        description: book.description, cover: nil, removeCover: false)
    }

    func changes(for item: ReviewItem, book: Book, keep: String) -> [ReviewChange] {
        guard let edit = edit(for: item, book: book, keep: keep) else { return [] }
        var out: [ReviewChange] = []
        if edit.title != book.title {
            out.append(.init(field: "Title", from: book.title, to: edit.title))
        }
        if edit.authors != book.authors {
            // A spelling fix names just that author, not the whole list.
            out.append(kind == .authorSpelling
                ? .init(field: "Author", from: item.current, to: keep.trimmingCharacters(in: .whitespaces))
                : .init(field: "Author", from: book.authors.joined(separator: ", "),
                        to: edit.authors.joined(separator: ", ")))
        }
        let old = Self.seriesLabel(book.series, book.seriesIndex)
        let new = Self.seriesLabel(edit.series, edit.seriesIndex)
        if old != new {
            out.append(.init(field: "Series", from: old, to: new))
        } else if kind == .seriesInTitle {
            // Say so when the series is already recorded: that is what makes
            // dropping it from the title safe.
            out.append(.init(field: "Series", from: old, to: new, alreadySet: true))
        }
        return out
    }

    /// The number the book gets in `series`: its own when the series stays,
    /// otherwise the new one: a number belongs to the series it was written for.
    /// A book without a series has no number of its own (Calibre writes 1.0).
    private static func index(_ book: Book, into series: String?, _ new: Double?) -> Double? {
        let old = (book.series ?? "").trimmingCharacters(in: .whitespaces)
        if old.isEmpty { return new }
        return old.caseInsensitiveCompare(series ?? "") == .orderedSame ? book.seriesIndex ?? new : new
    }

    private static func seriesLabel(_ name: String?, _ index: Double?) -> String {
        guard let name, !name.isEmpty else { return "None" }
        return index.map { "\(name) #\(BookDraft.formatIndex($0))" } ?? name
    }
}
