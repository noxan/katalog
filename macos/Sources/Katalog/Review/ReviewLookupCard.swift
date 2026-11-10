import SwiftUI
import KatalogCore

/// Books with no usable title or author, each with what Open Library found
/// for it. A book is applied only when one match is chosen.
struct IdentityLookupCard: View {
    let suggestion: ReviewSuggestion
    let books: [Int64: Book]
    @ObservedObject var model: ReviewModel
    let store: LibraryStore
    let onEdit: (Book) -> Void

    /// Chosen match per book, as an index; -1 for none. Unset means the
    /// default: the match when there is exactly one, none when they differ.
    @State private var choice: [Int64: Int] = [:]
    @State private var expanded = false
    /// Ungrouped, every book gets its own buttons instead of one decision for all.
    @State private var grouped = true

    private func chosen(_ book: Book) -> Int {
        let count = model.candidates(for: book.id, in: suggestion).count
        return choice[book.id] ?? (count == 1 ? 0 : -1)
    }

    var body: some View {
        let rows = suggestion.items.filter { !model.isSkipped($0.bookId, in: suggestion) }
            .compactMap { books[$0.bookId] }
        let picks = rows.compactMap { book -> (book: Book, match: LookupCandidate)? in
            let found = model.candidates(for: book.id, in: suggestion)
            let index = chosen(book)
            return found.indices.contains(index) ? (book, found[index]) : nil
        }
        let looked = rows.filter { model.lookups[$0.id] != nil }.count
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("No title or author").font(.system(size: 15, weight: .semibold))
                    Text("\(rows.count) book\(rows.count == 1 ? "" : "s") · sets title and author from Open Library and fills empty fields"
                         + (looked < rows.count ? " · looked up \(looked) of \(rows.count)" : ""))
                        .font(.system(size: 12)).foregroundStyle(Theme.subtle)
                }
                Spacer()
                if rows.count > 1 { GroupToggle(grouped: $grouped) }
                LookupActions(suggestion: suggestion, model: model, label: "Apply \(picks.count)",
                              enabled: !picks.isEmpty) {
                    await model.apply(suggestion, picks: picks, store: store)
                }
            }
            let shown = expanded ? rows : Array(rows.prefix(4))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown, id: \.id) { book in
                    if book.id != shown.first?.id { Divider() }
                    row(book)
                }
            }
            if rows.count > shown.count {
                Button("Show All \(rows.count) Books") { withAnimation { expanded = true } }
                    .buttonStyle(.link).font(.system(size: 12))
            }
            LookupFailures(model: model, key: suggestion.key)
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
    }

    private func row(_ book: Book) -> some View {
        let found = model.candidates(for: book.id, in: suggestion)
        return HStack(alignment: .top, spacing: 12) {
            Button { onEdit(book) } label: {
                CoverImage(path: book.coverPath)
                    .frame(width: 40, height: 60)
                    .background(Theme.bg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .help("Edit this book")
            VStack(alignment: .leading, spacing: 6) {
                Text(book.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if let result = model.lookups[book.id] {
                    if result.failed {
                        note("Couldn't reach Open Library.")
                    } else if found.isEmpty {
                        HStack(spacing: 6) {
                            note("No match found.")
                            Button("Edit…") { onEdit(book) }.buttonStyle(.link).font(.system(size: 11))
                        }
                    } else {
                        if found.count > 1 { note("The searches disagree. Choose one:") }
                        ForEach(Array(found.enumerated()), id: \.element.id) { index, match in
                            Button {
                                choice[book.id] = chosen(book) == index ? -1 : index
                            } label: {
                                LookupMatchLine(match: match, selected: chosen(book) == index)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    note("Looking up…")
                }
            }
            Spacer(minLength: 0)
            if !grouped && model.progress[suggestion.key] == nil {
                let index = chosen(book)
                Button("Skip") { withAnimation { model.skip(book.id, in: suggestion) } }
                    .help("Leave this book out of the suggestion")
                Button("Apply") {
                    Task { await model.apply(suggestion, picks: [(book, found[index])], store: store) }
                }
                .disabled(!found.indices.contains(index))
            }
        }
        .controlSize(.small)
        .padding(.vertical, 8)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.subtle)
    }
}

/// One book without a cover, with the cover found for it already loaded.
struct CoverLookupCard: View {
    let suggestion: ReviewSuggestion
    let books: [Int64: Book]
    @ObservedObject var model: ReviewModel
    let store: LibraryStore
    let onEdit: (Book) -> Void

    @State private var picked = 0

    var body: some View {
        if let book = suggestion.items.first.flatMap({ books[$0.bookId] }) {
            let found = model.candidates(for: book.id, in: suggestion)
            let match = found.indices.contains(picked) ? found[picked] : found.first
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) {
                    // Each cover on offer; more than one when the searches disagree.
                    ForEach(Array(found.enumerated()), id: \.element.id) { index, option in
                        Button { picked = index } label: {
                            CoverImage(path: option.coverPath)
                                .frame(width: 84, height: 126)
                                .background(Theme.bg)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay {
                                    if found.count > 1 && option.id == match?.id {
                                        RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.accent, lineWidth: 2)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .help(option.summary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Cover")
                            .font(.system(size: 10, weight: .semibold))
                            .textCase(.uppercase)
                            .foregroundStyle(Theme.accent)
                        Text(book.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                        Text(book.authors.joined(separator: ", "))
                            .font(.system(size: 12)).foregroundStyle(Theme.subtle)
                        if let match {
                            Text("Found on Open Library as \(match.summary)")
                                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
                                .padding(.top, 6)
                            Text(match.detail).font(.system(size: 11)).foregroundStyle(Theme.subtle)
                        }
                        if found.count > 1 {
                            Text("The searches disagree. Choose a cover.")
                                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
                        }
                    }
                    Spacer(minLength: 0)
                    LookupActions(suggestion: suggestion, model: model, label: "Use Cover",
                                  enabled: match != nil) {
                        if let match { await model.apply(suggestion, picks: [(book, match)], store: store) }
                    }
                }
                LookupFailures(model: model, key: suggestion.key)
            }
            .padding(16)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius))
        }
    }
}

/// A selectable match: its cover, what it is, and which search found it.
private struct LookupMatchLine: View {
    let match: LookupCandidate
    let selected: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Theme.accent : Theme.subtle)
            CoverImage(path: match.coverPath)
                .frame(width: 28, height: 42)
                .background(Theme.bg)
                .clipShape(RoundedRectangle(cornerRadius: 3))
            VStack(alignment: .leading, spacing: 1) {
                Text(match.summary).font(.system(size: 12, weight: selected ? .medium : .regular))
                Text(match.detail).font(.system(size: 11)).foregroundStyle(Theme.subtle)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Skip and the primary button, or the progress ring while the card applies.
private struct LookupActions: View {
    let suggestion: ReviewSuggestion
    @ObservedObject var model: ReviewModel
    let label: String
    let enabled: Bool
    let apply: () async -> Void

    var body: some View {
        if let (done, total) = model.progress[suggestion.key] {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
                .progressViewStyle(.circular).controlSize(.small)
                .help("Changing book \(done + 1) of \(total)")
        } else {
            HStack(spacing: 8) {
                Button("Skip") { withAnimation { model.skip(suggestion) } }
                    .help("Don't suggest this again")
                Button(label) { Task { await apply() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!enabled)
            }
        }
    }
}

private struct LookupFailures: View {
    @ObservedObject var model: ReviewModel
    let key: String

    var body: some View {
        if let failed = model.failures[key] {
            VStack(alignment: .leading, spacing: 2) {
                Text("Couldn't change \(failed.count) book\(failed.count == 1 ? "" : "s"):")
                ForEach(failed, id: \.self) { Text($0) }
            }
            .font(.system(size: 11)).foregroundStyle(.red)
            .textSelection(.enabled)
        }
    }
}
