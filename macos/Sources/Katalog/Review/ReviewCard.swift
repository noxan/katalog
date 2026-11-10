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
    let onEdit: (Book) -> Void

    /// The name the group ends up with.
    @State private var keep: String
    /// Typing a name that is not among the options.
    @State private var custom = false
    @State private var expanded = false

    init(suggestion: ReviewSuggestion, books: [Int64: Book], model: ReviewModel, store: LibraryStore,
         onOpen: @escaping (Book) -> Void, onEdit: @escaping (Book) -> Void) {
        self.suggestion = suggestion
        self.books = books
        self.model = model
        self.store = store
        self.onOpen = onOpen
        self.onEdit = onEdit
        _keep = State(initialValue: suggestion.options.first ?? "")
    }

    private struct Row: Identifiable {
        let book: Book
        let changes: [ReviewChange]
        var id: Int64 { book.id }
    }

    /// Books in the group that still exist, with what applying would change.
    private var rows: [Row] {
        suggestion.items.compactMap { item in
            books[item.bookId].map { Row(book: $0, changes: suggestion.changes(for: item, book: $0, keep: keep)) }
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
                actions(changed: changed.count)
            }
            if suggestion.isMissing {
                strip(rows)
            } else {
                list(changed, total: rows.count)
            }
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
        case .seriesName, .seriesInTitle: return "Series"
        case .missingIdentity, .missingCover: return nil
        }
    }

    /// A menu when there is a choice, a text field once "Other…" is picked.
    @ViewBuilder private var name: some View {
        let font = Font.system(size: 15, weight: .semibold)
        switch suggestion.kind {
        case .missingIdentity: Text("No title or author").font(font)
        case .missingCover: Text("No cover").font(font)
        case .authorSplit: Text(keep).font(font)  // the new list is fixed
        case .authorSpelling, .seriesName, .seriesInTitle:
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
            return setsSeries
                ? "Series name in the title · sets the series and shortens the title of \(books(changed))"
                : "Series name in the title · shortens the title of \(books(changed)); the series is already set"
        case .missingIdentity, .missingCover:
            return "\(books(total)) · click a book to edit it or find its metadata"
        }
    }

    @ViewBuilder private func actions(changed: Int) -> some View {
        if let (done, total) = model.progress[suggestion.key] {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
                .progressViewStyle(.circular).controlSize(.small)
                .help("Changing book \(done + 1) of \(total)")
        } else {
            Button("Skip") { withAnimation { model.skip(suggestion) } }
                .help("Don't suggest this again")
            if !suggestion.isMissing {
                let merges = suggestion.kind == .authorSpelling || suggestion.kind == .seriesName
                Button(merges ? "Merge" : "Apply") {
                    Task { await model.apply(suggestion, keep: keep, store: store) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(changed == 0)
            }
        }
    }

    // MARK: Books

    /// One full-width row per book that changes: field, old value, new value.
    @ViewBuilder private func list(_ changed: [Row], total: Int) -> some View {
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
        if total > changed.count && suggestion.kind != .seriesInTitle {
            let rest = total - changed.count
            Text("\(rest) other book\(rest == 1 ? " already uses" : "s already use") this name.")
                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
        }
    }

    private func line(_ row: Row) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { onOpen(row.book) } label: {
                CoverImage(path: row.book.coverPath)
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
        }
        .padding(.vertical, 8)
    }

    /// What the new value replaces, or that nothing changes.
    private func note(_ change: ReviewChange) -> Text {
        if change.alreadySet {
            // An image inside Text takes the text's font, so the checkmark
            // matches the line's size and weight.
            return Text("already set ") + Text(Image(systemName: "checkmark"))
        }
        return Text(change.from == "None" ? "added" : "was \(change.from)")
    }

    /// Covers only, for books with nothing to compare: each opens its editor.
    private func strip(_ rows: [Row]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(rows) { row in
                    Button { onEdit(row.book) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            CoverImage(path: row.book.coverPath)
                                .frame(width: 84, height: 126)
                                .background(Theme.bg)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            Text(row.book.title).font(.system(size: 11, weight: .medium)).lineLimit(1)
                            Text(row.book.authors.joined(separator: ", "))
                                .font(.system(size: 10)).foregroundStyle(Theme.subtle).lineLimit(1)
                        }
                        .frame(width: 96, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help("Edit \(row.book.title)")
                }
            }
        }
    }
}
