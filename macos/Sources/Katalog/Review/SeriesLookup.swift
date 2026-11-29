import Foundation
import KatalogCore

/// A series a Wikidata work belongs to: its names in every language, and the
/// work's number in it.
struct WikidataSeries: Codable, Equatable {
    let qid: String
    let labels: [String: String]
    let aliases: [String]
    let ordinal: Double?
}

/// A Wikidata work a search returned, with what it takes to judge it against a
/// book later without asking again.
struct WikidataWork: Codable, Equatable {
    /// Labels and aliases in every language.
    let titles: [String]
    /// The names of each author, in every language.
    let authors: [[String]]
    let series: [WikidataSeries]
}

/// Wikidata's JSON, only the fields used.
enum WikidataJSON {
    struct Entity {
        var labels: [String: String] = [:]
        var aliases: [String] = []
        var authors: [String] = []
        var series: [(qid: String, ordinal: Double?)] = []
        /// Every label, then every alias.
        var names: [String] { Array(labels.values) + aliases }
    }

    private struct Response: Decodable {
        let entities: [String: Raw]?
    }
    private struct Raw: Decodable {
        let labels: [String: Term]?
        let aliases: [String: [Term]]?
        let claims: [String: [Claim]]?
    }
    private struct Term: Decodable { let value: String }
    private struct Claim: Decodable {
        let mainsnak: Snak
        let qualifiers: [String: [Snak]]?
    }
    private struct Snak: Decodable {
        let datavalue: DataValue?
        /// The item an entity-valued snak points at, or the text of a string one.
        var id: String? { if case .id(let id)? = datavalue?.value { id } else { nil } }
        var text: String? { if case .text(let text)? = datavalue?.value { text } else { nil } }
    }
    private struct DataValue: Decodable {
        enum Value: Decodable {
            case id(String), text(String)
            struct Ref: Decodable { let id: String }
            init(from decoder: Decoder) throws {
                let one = try decoder.singleValueContainer()
                if let text = try? one.decode(String.self) { self = .text(text); return }
                self = .id(try one.decode(Ref.self).id)
            }
        }
        let value: Value?
        init(from decoder: Decoder) throws {
            value = try? decoder.container(keyedBy: Key.self).decode(Value.self, forKey: .value)
        }
        enum Key: String, CodingKey { case value }
    }

    /// The message of an API error. MediaWiki reports those, maxlag among them,
    /// with HTTP 200 and an `error` object.
    static func apiError(_ data: Data) -> String? {
        struct Failure: Decodable { struct Info: Decodable { let code: String?; let info: String? }; let error: Info? }
        guard let info = (try? JSONDecoder().decode(Failure.self, from: data))?.error else { return nil }
        return info.info ?? info.code ?? "unknown error"
    }

    /// The ids a `list=search` answer names, best first.
    static func searchIDs(_ data: Data) -> [String] {
        struct Search: Decodable { struct Hit: Decodable { let title: String }; let query: Q?
            struct Q: Decodable { let search: [Hit] } }
        let hits = (try? JSONDecoder().decode(Search.self, from: data))?.query?.search ?? []
        return hits.map(\.title).filter { $0.range(of: #"^Q[0-9]+$"#, options: .regularExpression) != nil }
    }

    /// The entities a `wbgetentities` answer holds.
    static func entities(_ data: Data) -> [String: Entity] {
        let raw = (try? JSONDecoder().decode(Response.self, from: data))?.entities ?? [:]
        return raw.mapValues { entity in
            Entity(labels: entity.labels?.mapValues(\.value) ?? [:],
                   aliases: entity.aliases?.values.flatMap { $0.map(\.value) } ?? [],
                   authors: (entity.claims?["P50"] ?? []).compactMap(\.mainsnak.id),
                   // The number is a qualifier of the series statement ("2", "2.5").
                   series: (entity.claims?["P179"] ?? []).compactMap { claim in
                       claim.mainsnak.id.map { ($0, claim.qualifiers?["P1545"]?.first?.text.flatMap(Double.init)) }
                   })
        }
    }
}

extension WikidataJSON {
    /// The works with their authors' and series' names filled in.
    static func works(_ works: [Entity], authors: [String: Entity], series: [String: Entity]) -> [WikidataWork] {
        works.map { work in
            WikidataWork(
                titles: work.names,
                authors: work.authors.compactMap { authors[$0]?.names },
                series: work.series.compactMap { item in
                    series[item.qid].map {
                        WikidataSeries(qid: item.qid, labels: $0.labels, aliases: $0.aliases, ordinal: item.ordinal)
                    }
                })
        }
    }
}

/// Decides whether Wikidata's answer is about a book, and what it says.
enum SeriesMatch {
    /// Letters and digits only, accents folded.
    static func key(_ text: String) -> String {
        String(text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber })
    }

    /// The title without a subtitle, series or edition part.
    private static func stripped(_ title: String) -> String {
        title.components(separatedBy: [":", "("]).first?.components(separatedBy: " - ").first ?? title
    }

    private static func authors(of book: Book) -> [String] {
        book.authors.filter { $0.caseInsensitiveCompare("Unknown") != .orderedSame && !$0.isEmpty }
    }

    /// The family name of "Frank Herbert", "Herbert, Frank" or "Martin Luther King Jr.".
    static func familyName(_ author: String) -> String {
        let name = author.components(separatedBy: ",").first ?? author
        var words = name.split(separator: " ").map(String.init)
        while words.count > 1, ["jr", "sr", "ii", "iii", "iv"].contains(key(words.last!)) { words.removeLast() }
        return (words.last ?? "").filter { $0.isLetter || $0 == "'" || $0 == "-" }
    }

    /// The searches for a book, in order: a title in any series, then the title
    /// by its author, which also tells a standalone work from one not on record.
    /// `title` is the book's title without any series part.
    static func queries(for book: Book, title: String) -> [String] {
        let title = title.map { $0 == "\"" || $0 == "\\" ? " " : $0 }
        let quoted = "\"\(String(title).trimmingCharacters(in: .whitespaces))\""
        guard !key(quoted).isEmpty, let surname = authors(of: book).first.map(familyName),
              !surname.isEmpty else { return [] }
        return ["\(quoted) haswbstatement:P179", "\(quoted) \(surname) haswbstatement:P50"]
    }

    /// The titles a work may carry to be this book: as searched, in full, or
    /// without a subtitle.
    static func wanted(_ book: Book, _ title: String) -> Set<String> {
        Set([title, book.title, stripped(book.title)].map(key).filter { !$0.isEmpty })
    }

    /// A work is the book's when its title is the book's and one of its authors
    /// is the book's: a search returns whatever mentions the words, such as an
    /// episode or a book about it.
    static func accepts(_ work: WikidataWork, book: Book, title: String) -> Bool {
        let mine = authors(of: book)
        return work.titles.contains { wanted(book, title).contains(key($0)) }
            && work.authors.contains { names in names.contains { n in mine.contains { sameAuthor($0, n) } } }
    }

    private static func sameAuthor(_ a: String, _ b: String) -> Bool { samePerson(a: a, b: b) }

    /// Wikidata language code of a book's language ("en-GB", "ger").
    static func languageCode(_ language: String?) -> String? {
        guard let tag = language?.split(whereSeparator: { "-_".contains($0) }).first?.lowercased() else { return nil }
        let three = ["eng": "en", "ger": "de", "deu": "de", "fre": "fr", "fra": "fr", "spa": "es", "ita": "it",
                     "jpn": "ja", "dut": "nl", "nld": "nl", "por": "pt", "rus": "ru", "pol": "pl", "swe": "sv",
                     "dan": "da", "nor": "no", "fin": "fi", "zho": "zh", "chi": "zh", "cze": "cs", "ces": "cs"]
        return tag.count == 2 ? tag : three[tag]
    }

    /// The series' names the card should offer: English, the book's language,
    /// then Wikidata's "mul" (many languages: often the only Latin-script label).
    static func preferred(_ series: WikidataSeries, language: String?) -> [String] {
        var seen = Set<String>()
        return ["en", language, "mul"].compactMap { $0 }.compactMap { series.labels[$0] }.filter { seen.insert($0).inserted }
    }

    /// Every name of the series, preferred ones first.
    static func names(of series: WikidataSeries, language: String?) -> [String] {
        let rest = series.labels.sorted { $0.key < $1.key }.map(\.value) + series.aliases
        var seen = Set<String>()
        return (preferred(series, language: language) + rest).filter { seen.insert($0).inserted }
    }

    enum Step: Equatable {
        /// This search has not been run.
        case need(String)
        /// Nothing known about the book, or what is.
        case done(OnlineSeries?)
    }

    /// What the searches answer for a book, or the first search still missing.
    /// `works` gives the cached answer to a search.
    static func resolve(_ book: Book, title: String, works: (String) -> [WikidataWork]?) -> Step {
        var known = false
        for query in queries(for: book, title: title) {
            guard let found = works(query) else { return .need(query) }
            let accepted = found.filter { accepts($0, book: book, title: title) }
            var seen = Set<String>()
            let series = accepted.flatMap(\.series).filter { seen.insert($0.qid).inserted }
            if !series.isEmpty {
                return .done(OnlineSeries(bookId: book.id, standalone: false, series: series.map {
                    let language = languageCode(book.language)
                    return OnlineSeriesItem(qid: $0.qid, names: names(of: $0, language: language),
                                            preferred: preferred($0, language: language), index: $0.ordinal)
                }))
            }
            known = known || !accepted.isEmpty
        }
        return .done(known ? OnlineSeries(bookId: book.id, standalone: true, series: []) : nil)
    }
}

struct SeriesLookupError: LocalizedError {
    let errorDescription: String?
}

/// Asks Wikidata which series books belong to. Sends the title and first
/// author only, one request a second, and remembers every answer on disk.
actor SeriesLookup {
    private struct Entry: Codable {
        let fetchedAt: Date
        let works: [WikidataWork]
    }

    private var entries: [String: Entry]
    private let file: URL
    private var lastRequest: ContinuousClock.Instant?
    /// Wikidata asked us to wait until then.
    private var retryAt: Date?

    init(root: URL) {
        file = root.appendingPathComponent("series-lookups.json")
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    /// An answer stays good when it found something; a miss is retried after a
    /// month, since Wikidata gains records.
    private func cached(_ query: String) -> [WikidataWork]? {
        guard let entry = entries[query],
              !entry.works.isEmpty || entry.fetchedAt > Date().addingTimeInterval(-30 * 86_400) else { return nil }
        return entry.works
    }

    /// What the cache says about each book without asking: what it found, and
    /// the books it knows nothing about yet.
    func known(_ items: [(book: Book, title: String)]) -> (found: [OnlineSeries], todo: [(book: Book, title: String)]) {
        var found: [OnlineSeries] = []
        var todo: [(book: Book, title: String)] = []
        for item in items {
            switch SeriesMatch.resolve(item.book, title: item.title, works: cached) {
            case .need: todo.append(item)
            case .done(let series?): found.append(series)
            case .done(nil): break
            }
        }
        return (found, todo)
    }

    /// Run the searches the book still needs. Throws when Wikidata cannot be
    /// reached or asks to slow down; the answers so far are kept.
    func fetch(_ book: Book, title: String) async throws {
        while case .need(let query) = SeriesMatch.resolve(book, title: title, works: cached) {
            let works = try await search(query, book: book, title: title)
            entries[query] = Entry(fetchedAt: Date(), works: works)
            try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
        }
    }

    /// The works a search finds with their authors and series. Only works with a
    /// matching title and an author are worth the follow-up requests.
    private func search(_ query: String, book: Book, title: String) async throws -> [WikidataWork] {
        let ids = WikidataJSON.searchIDs(try await get(["action": "query", "list": "search", "srsearch": query, "srlimit": "5", "srprop": ""]))
        guard !ids.isEmpty else { return [] }
        let found = try await entities(ids, props: "labels|aliases|claims")
        let wanted = SeriesMatch.wanted(book, title)
        let works = ids.compactMap { found[$0] }.filter { work in
            !work.authors.isEmpty && work.names.contains { wanted.contains(SeriesMatch.key($0)) }
        }
        guard !works.isEmpty else { return [] }
        let authors = try await entities(Array(Set(works.flatMap(\.authors))), props: "labels|aliases")
        let series = try await entities(Array(Set(works.flatMap { $0.series.map(\.qid) })), props: "labels|aliases")
        return WikidataJSON.works(works, authors: authors, series: series)
    }

    /// `wbgetentities` for any number of ids, 50 at a time.
    private func entities(_ ids: [String], props: String) async throws -> [String: WikidataJSON.Entity] {
        var merged: [String: WikidataJSON.Entity] = [:]
        for start in stride(from: 0, to: ids.count, by: 50) {
            let data = try await get(["action": "wbgetentities", "ids": ids[start..<min(start + 50, ids.count)].joined(separator: "|"),
                                      "props": props])
            merged.merge(WikidataJSON.entities(data)) { $1 }
        }
        return merged
    }

    private static let api = "https://www.wikidata.org/w/api.php"
    private static let userAgent = "Katalog/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") (https://github.com/noxan/katalog)"

    /// One request, a second after the last. Any failure (an HTTP error, or an
    /// error answer sent with status 200) stops the lookup rather than being
    /// retried into, and is never cached; a Retry-After is honored until it passes.
    private func get(_ params: [String: String]) async throws -> Data {
        if let retryAt, retryAt > Date() {
            throw SeriesLookupError(errorDescription: "Wikidata asked to wait. Try again in \(Int(retryAt.timeIntervalSinceNow.rounded(.up))) s.")
        }
        if let last = lastRequest {
            try await Task.sleep(until: last + .seconds(1))
        }
        lastRequest = .now
        var comps = URLComponents(string: Self.api)!
        comps.queryItems = params.merging(["format": "json"]) { $1 }.sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: comps.url!)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        let apiError = WikidataJSON.apiError(data)
        guard (200..<300).contains(status), apiError == nil else {
            let seconds = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            retryAt = seconds.map { Date().addingTimeInterval($0) }
            let wait = seconds.map { " Try again in \(Int($0)) s." } ?? ""
            throw SeriesLookupError(errorDescription: "Wikidata answered \(apiError ?? String(status)).\(wait)")
        }
        return data
    }
}
