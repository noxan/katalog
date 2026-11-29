import SwiftUI
import AppKit
import UniformTypeIdentifiers
import KatalogCore

/// Metadata editor sheet. Text fields plus an Apple Music-style cover well: drag
/// an image file onto the cover to replace it. Returns the updated book to the
/// caller on save.
struct EditView: View {
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let book: Book
    /// Called with the saved book so the detail view can refresh in place.
    var onSaved: (Book) -> Void
    /// The book `delta` places away in the caller's order, if any (⌘[ / ⌘]).
    var neighbor: (Int) -> Book? = { _ in nil }
    /// Move the editor to another book; the caller re-keys this view.
    var onOpen: (Book) -> Void = { _ in }

    @State private var title: String
    @State private var authors: [String]
    @State private var series: String
    @State private var seriesIndex: String // series position, parsed to a number on save
    @State private var publisher: String
    @State private var isbn: String
    @State private var language: String
    @State private var descriptionText: String
    @State private var coverData: Data?     // set when a new cover is chosen/dropped/pasted
    @State private var coverImage: NSImage? // decoded once per set, so keystrokes don't re-decode
    @State private var removeCover = false  // set when the cover is removed
    @State private var dropTargeted = false
    @State private var error: String?
    @State private var saving = false       // save in flight (epub rewrite), blocks resubmit
    @State private var fetching = false     // applying a picked result (cover download)
    @State private var showingSearch = false
    @FocusState private var focus: Field?

    @State private var proposed: [Proposed] = []   // fetched fields awaiting the user's pick
    @State private var showingProposal = false
    @State private var confirmingDiscard = false
    @State private var known: [Field: [String]] = [:]   // distinct library values per field, for suggestions

    /// One field an online result would change; `apply` writes it into the form.
    struct Proposed: Identifiable {
        let id = UUID()
        let label: String
        var from = ""
        var to = ""
        var cover: Data?
        var on = true
        let apply: () -> Void
    }

    enum Field: Hashable { case author, title, series, publisher, isbn, language, description }
    private let initialFocus: Field?

    init(book: Book, focus: Field? = nil, neighbor: @escaping (Int) -> Book? = { _ in nil },
         onOpen: @escaping (Book) -> Void = { _ in }, onSaved: @escaping (Book) -> Void) {
        self.book = book
        self.neighbor = neighbor
        self.onOpen = onOpen
        self.initialFocus = focus
        self.onSaved = onSaved
        _title = State(initialValue: book.title)
        _authors = State(initialValue: book.authors.isEmpty ? [""] : book.authors)
        _series = State(initialValue: book.series ?? "")
        _seriesIndex = State(initialValue: book.seriesIndex.map(Self.formatIndex) ?? "")
        _publisher = State(initialValue: book.publisher ?? "")
        _isbn = State(initialValue: book.isbn ?? "")
        _language = State(initialValue: book.language ?? "")
        _descriptionText = State(initialValue: book.description ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacing) {
            Text("Edit Metadata").font(.title2).fontWeight(.semibold)

            HStack(alignment: .top, spacing: Theme.spacing) {
                coverWell
                fields
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Button {
                    showingSearch = true
                } label: {
                    if fetching {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Search Online", systemImage: "magnifyingglass")
                    }
                }
                .disabled(fetching)
                .help("Search Open Library and pick the right match")
                Spacer()
                Button("Cancel") { if dirty { confirmingDiscard = true } else { dismiss() } }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)  // the rewrite can't be aborted midway
                if saving { ProgressView().controlSize(.small) }
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(Theme.spacing * 1.4)
        .frame(width: 540)
        .background {
            // Hidden buttons carry the shortcuts; disabled at either end of the list.
            Group {
                Button("Previous Book") { go(-1) }.keyboardShortcut("[", modifiers: .command)
                    .disabled(neighbor(-1) == nil)
                Button("Next Book") { go(1) }.keyboardShortcut("]", modifiers: .command)
                    .disabled(neighbor(1) == nil)
            }
            .opacity(0).allowsHitTesting(false)
            .disabled(saving || title.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .interactiveDismissDisabled(dirty)
        .confirmationDialog("Discard changes?", isPresented: $confirmingDiscard) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
        .onAppear {
            focus = initialFocus
            known = [
                .author: store.books.flatMap(\.authors),
                .series: store.books.compactMap(\.series),
                .publisher: store.books.compactMap(\.publisher),
                .language: store.books.compactMap(\.language),
            ].mapValues { Array(Set($0.filter { !$0.isEmpty })).sorted() }
        }
        .sheet(isPresented: $showingSearch) {
            MetadataSearchView(
                query: MetadataFetch.initialQuery(isbn: emptyToNil(isbn), title: title, author: firstAuthor)
            ) { result in
                Task { await apply(result) }
            }
        }
        .sheet(isPresented: $showingProposal) { proposalSheet }
    }

    /// Per-field preview of an online result: tick what to keep, then Apply.
    private var proposalSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Apply Online Result").font(.title3).fontWeight(.semibold)
            if proposed.isEmpty {
                Text("Nothing new to apply.").foregroundStyle(Theme.subtle)
            }
            ForEach($proposed) { $row in
                Toggle(isOn: $row.on) {
                    HStack(alignment: .top, spacing: 10) {
                        Text(row.label).foregroundStyle(Theme.subtle).frame(width: 80, alignment: .leading)
                        if let cover = row.cover, let image = NSImage(data: cover) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                                .frame(height: 60).clipShape(RoundedRectangle(cornerRadius: 4))
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                if !row.from.isEmpty {
                                    Text(row.from).foregroundStyle(Theme.subtle).strikethrough().lineLimit(2)
                                }
                                Text(row.to).lineLimit(4)
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { showingProposal = false }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    proposed.filter(\.on).forEach { $0.apply() }
                    showingProposal = false
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!proposed.contains(where: \.on))
            }
        }
        .padding(Theme.spacing * 1.4)
        .frame(width: 460)
    }

    /// Non-empty, trimmed author rows.
    private var parsedAuthors: [String] {
        authors.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Any field differs from the book, or the cover was changed or removed.
    private var dirty: Bool {
        title != book.title || parsedAuthors != book.authors
            || emptyToNil(series) != emptyToNil(book.series ?? "")
            || seriesIndex.trimmingCharacters(in: .whitespaces) != (book.seriesIndex.map(Self.formatIndex) ?? "")
            || emptyToNil(publisher) != emptyToNil(book.publisher ?? "")
            || emptyToNil(isbn) != emptyToNil(book.isbn ?? "")
            || emptyToNil(language) != emptyToNil(book.language ?? "")
            || emptyToNil(descriptionText) != emptyToNil(book.description ?? "")
            || coverData != nil || removeCover
    }

    private var firstAuthor: String { parsedAuthors.first ?? "" }

    // MARK: Cover well — drop an image to replace it (Apple Music style)

    private var coverWell: some View {
        ZStack {
            if let coverImage {
                Image(nsImage: coverImage).resizable().aspectRatio(contentMode: .fill)
            } else {
                // removeCover forces the placeholder by hiding the current cover.
                CoverImage(path: removeCover ? nil : book.coverPath, title: book.title,
                           authors: book.authors.joined(separator: ", "))
            }
        }
        .frame(width: Theme.coverWidth, height: Theme.coverHeight)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radius)
                .strokeBorder(dropTargeted ? Theme.accent : .clear, lineWidth: 3)
        )
        .overlay(alignment: .bottom) {
            Text("Click, drop, or paste")
                .font(.caption2).foregroundStyle(Theme.subtle)
                .padding(4)
                .opacity(dropTargeted ? 1 : 0.55)
        }
        .contentShape(Rectangle())
        .onTapGesture { chooseCover() }
        .focusable()
        .focusEffectDisabled()   // our accent drop border is the focus cue; hide the square system ring
        .onPasteCommand(of: [.image, .fileURL]) { _ in pasteCover() }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, let data = imageData(from: url) else { return false }
            setCover(data)
            return true
        } isTargeted: { dropTargeted = $0 }
        .contextMenu {
            Button { pasteCover() } label: {
                Label("Paste", systemImage: "doc.on.clipboard")
            }
            .keyboardShortcut("v", modifiers: .command)
            .disabled(!clipboardHasImage)
            Button(role: .destructive) { clearCover() } label: {
                Label("Remove", systemImage: "trash")
            }
            .keyboardShortcut(.delete, modifiers: .command)
                .disabled(removeCover || (book.coverPath == nil && coverData == nil))
        }
        .help("Click to choose, drag an image here, or paste to replace the cover")
    }

    // MARK: Cover actions

    private func setCover(_ data: Data) {
        coverData = data
        coverImage = NSImage(data: data)
        removeCover = false
    }

    private func clearCover() {
        coverData = nil
        coverImage = nil
        removeCover = true
    }

    /// Validated image bytes from a file URL, or nil if it doesn't decode.
    private func imageData(from url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url), NSImage(data: data) != nil else { return nil }
        return data
    }

    private func chooseCover() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let data = imageData(from: url) {
            setCover(data)
        }
    }

    private var clipboardHasImage: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    /// Paste an image from the clipboard — either raw image data or a copied
    /// image file. Normalizes to PNG bytes so the epub manifest type is known.
    private func pasteCover() {
        let pb = NSPasteboard.general
        if let img = NSImage(pasteboard: pb), let png = pngData(img) {
            setCover(png)
        } else if let url = pb.readObjects(forClasses: [NSURL.self], options: nil)?.first as? URL,
                  let data = imageData(from: url) {
            setCover(data)
        }
    }

    private func pngData(_ img: NSImage) -> Data? {
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: Text fields

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10) {
            field("Title", $title, focus: .title)
            VStack(alignment: .leading, spacing: 4) {
                Text("Authors").font(.caption).foregroundStyle(Theme.subtle)
                ForEach(authors.indices, id: \.self) { index in
                    HStack(spacing: 6) {
                        TextField("Author", text: $authors[index])
                            .textFieldStyle(.roundedBorder)
                            .textInputSuggestions { suggestionList(.author, authors[index]) }
                        if authors.count > 1 {
                            Button { authors.remove(at: index) } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.subtle)
                            .accessibilityLabel("Remove author")
                        }
                    }
                }
                Button { authors.append("") } label: {
                    Label("Add Author", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .font(.caption)
            }
            HStack(alignment: .bottom, spacing: 10) {
                field("Series", $series, focus: .series)
                field("Book #", $seriesIndex, prompt: "e.g. 3").frame(width: 90)
            }
            field("Publisher", $publisher, focus: .publisher)
            field("ISBN", $isbn, focus: .isbn)
            field("Language", $language, focus: .language)
            VStack(alignment: .leading, spacing: 4) {
                Text("Description").font(.caption).foregroundStyle(Theme.subtle)
                // ponytail: description edits are plain text; renderedDescription handles non-HTML.
                TextEditor(text: $descriptionText)
                    .font(.callout)
                    .focused($focus, equals: .description)
                    .frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.subtle.opacity(0.3)))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func field(_ label: String, _ text: Binding<String>, prompt: String = "", focus field: Field? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(Theme.subtle)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: field)
                .textInputSuggestions { suggestionList(field, text.wrappedValue) }
        }
    }

    /// Up to 8 known values starting with `text` (case-insensitive), never the exact current value.
    @ViewBuilder private func suggestionList(_ field: Field?, _ text: String) -> some View {
        let typed = text.trimmingCharacters(in: .whitespaces)
        let matches = typed.isEmpty ? [] : (field.flatMap { known[$0] } ?? [])
            .filter { $0.lowercased().hasPrefix(typed.lowercased()) && $0 != typed }
        ForEach(matches.prefix(8), id: \.self) { Text($0).textInputCompletion($0) }
    }

    // MARK: Online lookup

    /// Fetch the picked result, then offer each differing field in a preview.
    /// Empty or unchanged values are skipped, so nothing the user typed is lost.
    private func apply(_ meta: FetchedMetadata) async {
        fetching = true
        defer { fetching = false }

        // Description (from the work record) and cover live at different
        // endpoints — fetch them concurrently.
        async let desc = resolvedDescription(meta)
        async let cover = coverBytes(meta)
        let newDesc = await desc
        var newCover: Data?
        do { newCover = try await cover } catch {
            self.error = "Couldn't download cover: \(error.localizedDescription)"
        }

        var rows: [Proposed] = []
        func text(_ label: String, _ new: String?, _ current: String, _ set: @escaping (String) -> Void) {
            guard let new, !new.isEmpty, new != current else { return }
            rows.append(Proposed(label: label, from: current, to: new) { set(new) })
        }
        text("Title", meta.title, title) { title = $0 }
        if !meta.authors.isEmpty, meta.authors != parsedAuthors {
            let authors = meta.authors
            rows.append(Proposed(label: "Authors", from: parsedAuthors.joined(separator: ", "),
                                 to: authors.joined(separator: ", ")) { self.authors = authors })
        }
        text("Publisher", meta.publisher, publisher) { publisher = $0 }
        text("ISBN", meta.isbn, isbn) { isbn = $0 }
        text("Description", newDesc, descriptionText) { descriptionText = $0 }
        if let data = newCover, data != coverData {
            rows.append(Proposed(label: "Cover", cover: data) { setCover(data) })
        }
        proposed = rows
        showingProposal = true
    }

    /// The description isn't in search results — fetch the work record on pick.
    private func resolvedDescription(_ meta: FetchedMetadata) async -> String? {
        if let d = meta.description { return d }
        guard let key = meta.workKey else { return nil }
        return await MetadataFetch.description(forWork: key)
    }

    private func coverBytes(_ meta: FetchedMetadata) async throws -> Data? {
        guard let url = meta.coverURL else { return nil }
        return try await MetadataFetch.coverData(from: url)
    }

    // MARK: Save

    /// Save pending edits, then switch the editor to `next`.
    private func go(_ delta: Int) {
        guard let next = neighbor(delta) else { return }
        if dirty { save(then: next) } else { onOpen(next) }
    }

    /// Saves and closes, or, with `next`, moves the editor on to that book instead.
    private func save(then next: Book? = nil) {
        let edit = BookEdit(
            title: title.trimmingCharacters(in: .whitespaces),
            authors: parsedAuthors,
            series: emptyToNil(series),
            seriesIndex: Double(seriesIndex.trimmingCharacters(in: .whitespaces)).flatMap { (0...100_000).contains($0) ? $0 : nil },
            publisher: emptyToNil(publisher),
            isbn: emptyToNil(isbn),
            language: emptyToNil(language),
            description: emptyToNil(descriptionText),
            cover: coverData,
            removeCover: removeCover
        )
        saving = true
        Task {
            defer { saving = false }
            do {
                let saved = try await store.update(book, edit)
                onSaved(saved)
                if let next { onOpen(next) } else { dismiss() }
            } catch {
                NSLog("Katalog: save failed for \(book.filePath): \(error)")
                self.error = "Couldn't save: \(error.localizedDescription)"
            }
        }
    }

    /// Show a whole index as "3", a fractional one as "1.5" — no trailing ".0".
    static func formatIndex(_ n: Double) -> String {
        // Int(n) traps on non-finite or huge values from existing rows.
        n.isFinite && abs(n) < 1e15 && n == n.rounded() ? String(Int(n)) : String(n)
    }

    private func emptyToNil(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
