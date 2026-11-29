import SwiftUI
import KatalogCore

/// One suggestion: the field it edits, the name it settles on, and a row per
/// book that would change.
struct ReviewCard: View {
    let suggestion: ReviewSuggestion
    let books: [Int64: Book]
    @ObservedObject var model: ReviewModel
    let store: LibraryStore
    let onOpen: (Book) -> Void

    /// The name the group ends up with.
    @State private var keep: String
    /// Typing a name that is not among the options.
    @State private var custom = false
    @State private var expanded = false
    /// Ungrouped, every book gets its own buttons instead of one decision for all.
    @State private var grouped: Bool

    init(suggestion: ReviewSuggestion, books: [Int64: Book], model: ReviewModel, store: LibraryStore,
         onOpen: @escaping (Book) -> Void) {
        self.suggestion = suggestion
        self.books = books
        self.model = model
        self.store = store
        self.onOpen = onOpen
        _keep = State(initialValue: suggestion.options.first ?? "")
        // A guess from the author's other books: decide book by book.
        _grouped = State(initialValue: suggestion.kind != .seriesSibling)
    }

    /// Which online match a book uses when its searches disagree; the first
    /// (found by ISBN, the most reliable) unless chosen otherwise.
    @State private var matchChoice: [Int64: Int] = [:]

    private struct Row: Identifiable {
        let book: Book
        let changes: [ReviewChange]
        /// Online matches on offer, for a book without title or author.
        var matches: [LookupCandidate] = []
        var match: LookupCandidate?
        var id: Int64 { book.id }
    }

    /// Books in the group that still exist, with what applying would change.
    private var rows: [Row] {
        suggestion.items.filter { !model.isSkipped($0.bookId, in: suggestion) }.compactMap { item in
            guard let book = books[item.bookId] else { return nil }
            guard suggestion.kind == .missingIdentity else {
                return Row(book: book, changes: suggestion.changes(for: item, book: book, keep: keep))
            }
            // The same rows as every other card, with the values coming from
            // the online match instead of from the rest of the library.
            let found = model.candidates(for: book, in: suggestion)
            let index = matchChoice[book.id] ?? 0
            let match = found.indices.contains(index) ? found[index] : found.first
            return Row(book: book, changes: match.map { Self.changes(for: book, from: $0) } ?? [],
                       matches: found, match: match)
        }
    }

    private static func changes(for book: Book, from match: LookupCandidate) -> [ReviewChange] {
        var out: [ReviewChange] = []
        if let title = match.meta.title, title != book.title {
            out.append(.init(field: "Title", from: book.title, to: title))
        }
        if !match.meta.authors.isEmpty, match.meta.authors != book.authors {
            out.append(.init(field: "Author", from: book.authors.joined(separator: ", "),
                             to: match.meta.authorLine))
        }
        return out
    }

    /// Apply the card, or just one book of it.
    private func apply(_ rows: [Row], only: Int64? = nil) {
        Task {
            guard suggestion.kind == .missingIdentity else {
                await model.apply(suggestion, keep: keep, only: only, store: store)
                return
            }
            let picks = rows.filter { only == nil || $0.id == only }.compactMap { row in
                row.match.map { (book: row.book, match: $0) }
            }
            await model.apply(suggestion, picks: picks, store: store)
        }
    }

    var body: some View {
        let rows = rows
        let changed = rows.filter { !$0.changes.isEmpty }
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    // Names the field being edited, so a series is never read as a title.
                    if let field {
                        Text(field)
                            .font(.system(size: 10, weight: .semibold))
                            .textCase(.uppercase)
                            .foregroundStyle(Theme.accent)
                    }
                    name
                    Text(subtitle(changed: changed.count, total: rows.count,
                                  setsSeries: changed.contains { $0.changes.contains { $0.field == "Series" && !$0.alreadySet } }))
                        .font(.system(size: 12)).foregroundStyle(Theme.subtle)
                }
                Spacer()
                actions(changed)
            }
            list(changed, all: rows)
            if let failed = model.failures[suggestion.key] {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Couldn't change \(failed.count) book\(failed.count == 1 ? "" : "s"):")
                    ForEach(failed, id: \.self) { Text($0) }
                }
                .font(.system(size: 11)).foregroundStyle(.red)
                .textSelection(.enabled)
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
    }

    // MARK: Header

    private var field: String? {
        switch suggestion.kind {
        case .authorSpelling, .authorSplit: return "Author"
        case .seriesName, .seriesInTitle, .seriesFound, .seriesSibling, .seriesJunk: return "Series"
        case .missingIdentity, .missingCover: return nil
        }
    }

    /// A menu when there is a choice, a text field once "Other…" is picked.
    @ViewBuilder private var name: some View {
        let font = Font.system(size: 15, weight: .semibold)
        switch suggestion.kind {
        case .missingIdentity, .missingCover:
            Text("No title or author").font(font)
        case .authorSplit, .seriesJunk:
            Text(keep).font(font)  // nothing to choose
        case .authorSpelling, .seriesName, .seriesInTitle, .seriesFound, .seriesSibling:
            if custom {
                TextField("Name", text: $keep)
                    .textFieldStyle(.roundedBorder).font(font).frame(maxWidth: 280)
            } else {
                Menu {
                    ForEach(suggestion.options, id: \.self) { option in
                        Button(option) { keep = option }
                    }
                    Divider()
                    Button("Other…") { custom = true }
                } label: {
                    HStack(spacing: 4) {
                        Text(keep).font(font)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                    }
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("Choose the name to keep")
            }
        }
    }

    private var author: String {
        suggestion.items.lazy.compactMap { books[$0.bookId]?.authors.first }.first ?? "this author"
    }

    private func subtitle(changed: Int, total: Int, setsSeries: Bool) -> String {
        func books(_ n: Int) -> String { "\(n) book\(n == 1 ? "" : "s")" }
        switch suggestion.kind {
        case .authorSpelling:
            return "\(suggestion.options.count) spellings · changes the author of \(changed) of \(books(total))"
        case .authorSplit:
            let one = (suggestion.items.first?.newAuthors.count ?? 0) > 1
            return "\(one ? "Several authors stored as one" : "One name stored as several authors") · changes \(books(changed))"
        case .seriesName:
            return "\(suggestion.options.count) names · changes the series of \(changed) of \(books(total))"
        case .seriesInTitle:
            if suggestion.items.allSatisfy({ $0.newTitle == nil }) {
                return "Series number in the title · sets the series of \(books(changed))"
            }
            return setsSeries
                ? "Series name in the title · sets the series and shortens the title of \(books(changed))"
                : "Series name in the title · shortens the title of \(books(changed)); the series is already set"
        case .seriesFound:
            return "Found on Wikidata · sets the series of \(books(changed))"
        case .seriesSibling:
            return "Other books by \(author) are in this series"
        case .seriesJunk:
            return "Not a series · clears it from \(books(changed))"
        case .missingIdentity, .missingCover:
            if changed == 0 { return "Find a title or author on Open Library." }
            return "Found on Open Library · sets title and author of \(changed) of \(books(total)) and fills empty fields"
        }
    }

    @ViewBuilder private func actions(_ rows: [Row]) -> some View {
        let changed = rows.count
        if let (done, total) = model.progress[suggestion.key] {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
                .progressViewStyle(.circular).controlSize(.small)
                .help("Changing book \(done + 1) of \(total)")
        } else {
            if changed > 1 { GroupToggle(grouped: $grouped) }
            Button("Skip") { withAnimation { model.skip(suggestion) } }
                .help("Don't suggest this again")
            let merges = suggestion.kind == .authorSpelling || suggestion.kind == .seriesName
            Button(merges ? "Merge" : suggestion.kind == .seriesJunk ? "Clear" : "Apply") { apply(rows) }
            .buttonStyle(.borderedProminent)
            .disabled(changed == 0)
        }
    }

    // MARK: Books

    /// One full-width row per book that changes: field, old value, new value.
    @ViewBuilder private func list(_ changed: [Row], all: [Row]) -> some View {
        let total = all.count
        let shown = expanded ? changed : Array(changed.prefix(4))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { row in
                if row.id != shown.first?.id { Divider() }
                line(row)
            }
        }
        if changed.count > shown.count {
            Button("Show All \(changed.count) Books") { withAnimation { expanded = true } }
                .buttonStyle(.link).font(.system(size: 12))
        }
        if total > changed.count && ![.seriesInTitle, .seriesFound, .seriesSibling, .seriesJunk].contains(suggestion.kind) {
            let rest = total - changed.count
            let waiting = all.filter { model.lookups[$0.id] == nil }.count
            Text(suggestion.kind != .missingIdentity
                 ? "\(rest) other book\(rest == 1 ? " already uses" : "s already use") this name."
                 : waiting > 0 ? "\(waiting) awaiting lookup."
                 : "\(rest) other book\(rest == 1 ? " has" : "s have") no match on Open Library.")
                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
        }
    }

    private func line(_ row: Row) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { onOpen(row.book) } label: {
                // A book without a cover shows the one its match would bring.
                CoverImage(path: row.book.coverPath ?? row.match?.coverPath)
                    .frame(width: 40, height: 60)
                    .background(Theme.bg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 4) {
                // The title change already shows the title; don't repeat it.
                if !row.changes.contains(where: { $0.field == "Title" }) {
                    Text(row.book.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
                // Label, new value, then what it replaces. The new values share
                // one left edge, so a card reads down a single column.
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(row.changes) { change in
                        GridRow {
                            Text(change.field)
                                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
                            Text(change.to)
                                .font(.system(size: 12, weight: change.alreadySet ? .regular : .medium))
                                .foregroundStyle(change.alreadySet ? Theme.subtle : Theme.text)
                                .fixedSize(horizontal: false, vertical: true)
                            note(change)
                                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if row.matches.count > 1 {
                // The searches found different books: let this one be switched.
                Menu(row.match.map { "Matched by \($0.via.joined(separator: " and "))" } ?? "Match") {
                    ForEach(Array(row.matches.enumerated()), id: \.element.id) { index, option in
                        Button("\(option.summary) · by \(option.via.joined(separator: " and "))") {
                            matchChoice[row.book.id] = index
                        }
                    }
                }
                .fixedSize()
                .help("The searches disagree. Choose which match to use.")
            }
            if !grouped && model.progress[suggestion.key] == nil {
                Button("Skip") { withAnimation { model.skip(row.book.id, in: suggestion) } }
                    .help("Leave this book out of the suggestion")
                Button("Apply") { apply([row], only: row.book.id) }
            }
        }
        .controlSize(.small)
        .padding(.vertical, 8)
    }

    /// What the new value replaces, or that nothing changes.
    private func note(_ change: ReviewChange) -> Text {
        if change.alreadySet {
            // An image inside Text takes the text's font, so the checkmark
            // matches the line's size and weight.
            return Text("already set \(Image(systemName: "checkmark"))")
        }
        return Text(change.from == "None" ? "added" : "was \(change.from)")
    }
}

/// Switches a card between one decision for the group and one per book.
struct GroupToggle: View {
    @Binding var grouped: Bool

    var body: some View {
        Button { withAnimation { grouped.toggle() } } label: {
            Image(systemName: grouped ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
        }
        .buttonStyle(.borderless)
        .help(grouped ? "Ungroup: decide book by book" : "Group: decide for all books at once")
    }
}
