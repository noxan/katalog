import SwiftUI
import KatalogCore

/// Toolbar switch between the library and Review mode. A dot marks open
/// suggestions, so the plain grid needs no other hint. It also keeps the
/// suggestions current, since it is on screen in both modes.
struct ReviewToggle: View {
    @ObservedObject var model: ReviewModel
    @ObservedObject var store: LibraryStore
    @Binding var isOn: Bool

    var body: some View {
        let open = model.open.count
        Toggle(isOn: $isOn) {   // instant, like macOS page switches
            Image(systemName: "checklist")
                .overlay(alignment: .topTrailing) {
                    if open > 0 && !isOn {
                        Circle().fill(Theme.accent).frame(width: 6, height: 6).offset(x: 3, y: -3)
                    }
                }
        }
        .help(open > 0 ? "Review \(open) suggestion\(open == 1 ? "" : "s")" : "Review library")
        // Keyed on idleness too: an import's last chunk may leave `books`
        // unchanged, and the refresh skipped mid-import must still run.
        .task(id: [AnyHashable(store.books), AnyHashable(store.activeImports == 0)]) {
            // Debounce import chunks.
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, store.activeImports == 0 else { return }
            await model.refresh(from: store)
        }
    }
}

/// Looks the library's books up on Wikidata for their series; never automatic.
private struct FindSeriesButton: View {
    @ObservedObject var model: ReviewModel
    @ObservedObject var store: LibraryStore

    var body: some View {
        if let (done, total) = model.seriesProgress {
            Text("\(done) of \(total)").font(.system(size: 11)).foregroundStyle(Theme.subtle).monospacedDigit()
            Button("Stop") { model.stopSeries() }.controlSize(.small)
        } else {
            Button("Find Series Online") { model.findSeries(in: store) }
                .controlSize(.small)
                .help("Look up the books' titles and authors on Wikidata to find the series they belong to.")
        }
    }
}

/// The library regrouped by what could be fixed. One card is one decision.
struct ReviewView: View {
    @ObservedObject var model: ReviewModel
    @ObservedObject var store: LibraryStore
    /// Open a book's detail sheet / its metadata editor.
    let onOpen: (Book) -> Void
    let onEdit: (Book) -> Void

    private static let sections: [(title: String, kinds: [ReviewKind])] = [
        ("Authors", [.authorSpelling, .authorSplit]),
        ("Series", [.seriesName, .seriesInTitle, .seriesFound, .seriesSibling, .seriesJunk]),
        ("Incomplete", [.missingIdentity, .missingCover]),
    ]

    var body: some View {
        let open = model.open
        if open.isEmpty {
            ContentUnavailableView {
                Label("All Caught Up", systemImage: "checkmark.circle")
            } description: {
                Text("Nothing in your library needs review.")
            } actions: {
                if !model.skipped.isEmpty {
                    Button("Show Skipped") { withAnimation { model.restoreSkipped() } }
                }
                HStack { FindSeriesButton(model: model, store: store) }
            }
        } else {
            let books = Dictionary(uniqueKeysWithValues: store.books.map { ($0.id, $0) })
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if open.contains(where: \.isMissing) {
                        Button(model.lookingUp ? "Searching Open Library…" : "Search Open Library for Incomplete Books") {
                            Task { await model.lookUp(in: store) }
                        }
                        .disabled(model.lookingUp)
                        .help("Search by ISBN, title, or author for the incomplete books in Review.")
                    }
                    ForEach(Self.sections, id: \.title) { section in
                        let group = open.filter { section.kinds.contains($0.kind) }
                        let series = section.title == "Series"
                        if !group.isEmpty || series {
                            HStack(spacing: 10) {
                                Text(group.isEmpty ? section.title : "\(section.title)  \(group.count)")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Theme.subtle)
                                    .textCase(.uppercase)
                                if series { FindSeriesButton(model: model, store: store) }
                            }
                            .padding(.top, 8)
                            if series, let note = model.seriesNote {
                                Text(note).font(.system(size: 11)).foregroundStyle(Theme.subtle)
                            }
                            ForEach(group) { suggestion in
                                Group {
                                    switch suggestion.kind {
                                    case .missingCover:
                                        CoverLookupCard(suggestion: suggestion, books: books, model: model,
                                                        store: store, onEdit: onEdit)
                                    default:
                                        ReviewCard(suggestion: suggestion, books: books, model: model,
                                                   store: store, onOpen: onOpen)
                                    }
                                }
                                .disabled(!model.progress.isEmpty)
                            }
                        }
                    }
                }
                .padding(Theme.spacing)
            }
        }
    }
}
