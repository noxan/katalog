import Foundation
import KatalogCore

/// One online match for a book, and which of the book's details found it.
struct LookupCandidate: Identifiable {
    let meta: FetchedMetadata
    /// What was searched to find it: "ISBN", "title and author". Two when
    /// different searches agree on the same work.
    var via: [String]
    /// The match's full-size cover, already downloaded. `nil` when it has none.
    let coverPath: String?

    var id: UUID { meta.id }
    var summary: String {
        [meta.title ?? "Untitled", meta.authorLine].filter { !$0.isEmpty }.joined(separator: " — ")
    }
    var detail: String {
        ([meta.year, meta.publisher].compactMap { $0 } + ["matched by \(via.joined(separator: " and "))"])
            .joined(separator: " · ")
    }
}

/// What looking a book up online found.
struct LookupResult {
    /// The searches this answers. A book whose details change is looked up again.
    let queries: [String]
    /// Distinct matches, best first. Several mean the searches disagree.
    var candidates: [LookupCandidate] = []
    /// Open Library could not be reached; worth trying again later.
    var failed = false
}

/// Finds metadata online for books that lack it, from whatever they do have.
enum ReviewLookup {
    /// The searches worth running for a book, most reliable first.
    static func queries(for book: Book) -> [(via: String, query: String)] {
        var out: [(String, String)] = []
        // Files exported without metadata often carry the ISBN as their title.
        let titleISBN = MetadataFetch.validISBN(book.title)
        if let isbn = book.isbn.flatMap(MetadataFetch.validISBN) ?? titleISBN {
            out.append(("ISBN", "isbn:\(isbn)"))
        }
        // A subtitle or series suffix only makes the title harder to match.
        let title = words(book.title.components(separatedBy: [":", "("]).first?
            .components(separatedBy: " - ").first ?? "")
        if titleISBN == nil, !title.isEmpty {
            let author = book.authors.first { $0.caseInsensitiveCompare("Unknown") != .orderedSame }
                .map(words) ?? ""
            out.append(author.isEmpty ? ("title", "title:(\(title))")
                                      : ("title and author", "title:(\(title)) author:(\(author))"))
        }
        return out
    }

    /// Letters, digits and apostrophes only, so a title cannot alter the query syntax.
    private static func words(_ text: String) -> String {
        String(text.map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " })
            .split(separator: " ").joined(separator: " ")
    }

    /// Whether a search result can be this book. An ISBN identifies it; a
    /// title search returns the nearest thing it has, which may be a book
    /// about the one asked for, so its title must agree.
    private static func accepts(_ meta: FetchedMetadata, via: String, for book: Book) -> Bool {
        guard via != "ISBN" else { return true }
        func key(_ text: String) -> String {
            String((text.components(separatedBy: [":", "("]).first ?? "").lowercased()
                .filter { $0.isLetter || $0.isNumber })
        }
        let (mine, theirs) = (key(book.title), key(meta.title ?? ""))
        return !theirs.isEmpty && (mine.contains(theirs) || theirs.contains(mine))
    }

    /// Run the book's searches (cached) and collect the distinct top matches.
    static func find(_ book: Book, cache: LookupCache) async -> LookupResult {
        let queries = queries(for: book)
        var result = LookupResult(queries: queries.map(\.query))
        for (via, query) in queries {
            guard let found = await cache.results(for: query) else {
                result.failed = true
                return result
            }
            let usable = found.filter { accepts($0, via: via, for: book) }
            // Among equals, one with a cover is the more useful match.
            guard let meta = usable.first(where: { $0.coverID != nil }) ?? usable.first else { continue }
            // Two searches landing on the same work are one match.
            if let key = meta.workKey,
               let same = result.candidates.firstIndex(where: { $0.meta.workKey == key }) {
                result.candidates[same].via.append(via)
            } else {
                result.candidates.append(.init(meta: meta, via: [via], coverPath: await cache.cover(for: meta)))
            }
        }
        return result
    }

    /// The edit that applies a match. A coverless book gets only the cover. A
    /// book without identity gets title and author, and its empty fields filled;
    /// nothing it already has is replaced.
    static func edit(for book: Book, from match: LookupCandidate, kind: ReviewKind) async -> BookEdit {
        func filled(_ text: String?) -> String? { text.flatMap { $0.isEmpty ? nil : $0 } }
        let meta = match.meta
        let identity = kind == .missingIdentity
        var description = filled(book.description)
        if identity, description == nil, let key = meta.workKey {
            description = await MetadataFetch.description(forWork: key)
        }
        return BookEdit(
            title: identity ? meta.title ?? book.title : book.title,
            authors: identity && !meta.authors.isEmpty ? meta.authors : book.authors,
            series: book.series,
            seriesIndex: book.seriesIndex,
            publisher: filled(book.publisher) ?? (identity ? meta.publisher : nil),
            // The ISBN the book was found by beats whichever edition the match lists.
            isbn: filled(book.isbn) ?? (identity ? MetadataFetch.validISBN(book.title) ?? meta.isbn : nil),
            language: book.language,
            description: description,
            cover: book.coverPath == nil ? match.coverPath.flatMap { FileManager.default.contents(atPath: $0) } : nil,
            removeCover: false)
    }
}

/// Remembers what Open Library answered, on disk, so a book is looked up once
/// and not on every launch. Also keeps the covers of the matches it found.
actor LookupCache {
    private struct Entry: Codable {
        let fetchedAt: Date
        let results: [FetchedMetadata]
    }

    private var entries: [String: Entry]
    private let file: URL
    private let covers: URL

    init(root: URL) {
        file = root.appendingPathComponent("metadata-lookups.json")
        covers = root.appendingPathComponent("LookupCovers", isDirectory: true)
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    /// The top results of a search, or `nil` when Open Library could not be
    /// reached. An empty answer is remembered for a week, since Open Library
    /// gains records; a failed request is not remembered at all.
    func results(for query: String) async -> [FetchedMetadata]? {
        if let entry = entries[query],
           !entry.results.isEmpty || entry.fetchedAt > Date().addingTimeInterval(-7 * 86_400) {
            return entry.results
        }
        guard let found = try? await MetadataFetch.search(query: query, limit: 5) else { return nil }
        await pause()
        entries[query] = Entry(fetchedAt: Date(), results: found)
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
        return found
    }

    /// Path of the match's cover, downloading it on first use.
    func cover(for meta: FetchedMetadata) async -> String? {
        guard let id = meta.coverID, let url = meta.coverURL else { return nil }
        let path = covers.appendingPathComponent("\(id).jpg")
        if FileManager.default.fileExists(atPath: path.path) { return path.path }
        guard let data = try? await MetadataFetch.coverData(from: url) else { return nil }
        await pause()
        try? FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        return (try? data.write(to: path, options: .atomic)) != nil ? path.path : nil
    }

    /// Open Library asks unidentified clients to stay near one request a second.
    private func pause() async {
        try? await Task.sleep(for: .seconds(1))
    }
}
