import SwiftUI
import KatalogCore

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
            let found = model.candidates(for: book, in: suggestion)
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
                        if match == nil, let result = model.lookups[book.id] {
                            Text(result.failed ? "Lookup failed. Try searching again." : "No matching cover found.")
                                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
                        }
                        if found.count > 1 {
                            Text("The searches disagree. Choose a cover.")
                                .font(.system(size: 11)).foregroundStyle(Theme.subtle)
                        }
                    }
                    Spacer(minLength: 0)
                    if match == nil { Button("Edit…") { onEdit(book) } }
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
