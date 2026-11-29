import SwiftUI
import AppKit
import Observation
import UniformTypeIdentifiers
import KatalogCore

/// Editable copy of a book's metadata for the detail card's edit mode: the
/// form values, cover choice, dirty check, online-result merge, and save.
@Observable @MainActor
final class BookDraft {
    let book: Book

    var title: String
    var authors: [String]
    var series: String
    var seriesIndex: String   // series position, parsed to a number on save
    var publisher: String
    var isbn: String
    var language: String
    var descriptionText: String
    var coverData: Data?      // set when a new cover is chosen/dropped/pasted
    var coverImage: NSImage?  // decoded once per set, so keystrokes don't re-decode
    var removeCover = false   // set when the cover is removed
    var error: String?
    var saving = false        // save in flight (epub rewrite), blocks resubmit
    var fetching = false      // applying a picked result (cover download)
    var proposed: [Proposed] = []   // fetched fields awaiting the user's pick
    var known: [Field: [String]] = [:]   // distinct library values per field, for suggestions

    /// One field an online result would change; `apply` writes it into the draft.
    struct Proposed: Identifiable {
        let id = UUID()
        let label: String
        var from = ""
        var to = ""
        var cover: Data?
        var on = true
        let apply: () -> Void
    }

    enum Field: Hashable { case author, title, series, seriesIndex, publisher, isbn, language, description }

    init(book: Book, library: [Book]) {
        self.book = book
        title = book.title
        authors = book.authors.isEmpty ? [""] : book.authors
        series = book.series ?? ""
        seriesIndex = book.seriesIndex.map(Self.formatIndex) ?? ""
        publisher = book.publisher ?? ""
        isbn = book.isbn ?? ""
        language = book.language ?? ""
        descriptionText = book.description ?? ""
        known = [
            .author: library.flatMap(\.authors),
            .series: library.compactMap(\.series),
            .publisher: library.compactMap(\.publisher),
            .language: library.compactMap(\.language),
        ].mapValues { Array(Set($0.filter { !$0.isEmpty })).sorted() }
    }

    /// Non-empty, trimmed author rows.
    var parsedAuthors: [String] {
        authors.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var firstAuthor: String { parsedAuthors.first ?? "" }

    var canSave: Bool { !saving && !title.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Any field differs from the book, or the cover was changed or removed.
    var dirty: Bool {
        title != book.title || parsedAuthors != book.authors
            || Self.emptyToNil(series) != Self.emptyToNil(book.series ?? "")
            || seriesIndex.trimmingCharacters(in: .whitespaces) != (book.seriesIndex.map(Self.formatIndex) ?? "")
            || Self.emptyToNil(publisher) != Self.emptyToNil(book.publisher ?? "")
            || Self.emptyToNil(isbn) != Self.emptyToNil(book.isbn ?? "")
            || Self.emptyToNil(language) != Self.emptyToNil(book.language ?? "")
            || Self.emptyToNil(descriptionText) != Self.emptyToNil(book.description ?? "")
            || coverData != nil || removeCover
    }

    /// Up to 8 known values starting with `text` (case-insensitive), never the exact current value.
    func suggestions(_ field: Field, _ text: String) -> [String] {
        let typed = text.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return [] }
        return (known[field] ?? [])
            .filter { $0.lowercased().hasPrefix(typed.lowercased()) && $0 != typed }
            .prefix(8).map { $0 }
    }

    // MARK: Cover

    func setCover(_ data: Data) {
        coverData = data
        coverImage = NSImage(data: data)
        removeCover = false
    }

    func clearCover() {
        coverData = nil
        coverImage = nil
        removeCover = true
    }

    /// Validated image bytes from a file URL, or nil if it doesn't decode.
    func imageData(from url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url), NSImage(data: data) != nil else { return nil }
        return data
    }

    func chooseCover() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let data = imageData(from: url) {
            setCover(data)
        }
    }

    var clipboardHasImage: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    /// Paste an image from the clipboard — raw image data or a copied image file.
    /// Normalizes to PNG bytes so the epub manifest type is known.
    func pasteCover() {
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

    // MARK: Online lookup

    /// Fetch the picked result and fill `proposed` with each differing field.
    /// Empty or unchanged values are skipped, so nothing the user typed is lost.
    func fetchProposal(_ meta: FetchedMetadata) async {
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
        text("Title", meta.title, title) { [self] in title = $0 }
        if !meta.authors.isEmpty, meta.authors != parsedAuthors {
            let new = meta.authors
            rows.append(Proposed(label: "Authors", from: parsedAuthors.joined(separator: ", "),
                                 to: new.joined(separator: ", ")) { [self] in authors = new })
        }
        text("Publisher", meta.publisher, publisher) { [self] in publisher = $0 }
        text("ISBN", meta.isbn, isbn) { [self] in isbn = $0 }
        text("Description", newDesc, descriptionText) { [self] in descriptionText = $0 }
        if let data = newCover, data != coverData {
            rows.append(Proposed(label: "Cover", cover: data) { [self] in setCover(data) })
        }
        proposed = rows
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

    /// Write the draft to the library; returns the saved book. Sets `error` on failure.
    func save(in store: LibraryStore) async -> Book? {
        saving = true
        defer { saving = false }
        do {
            // Another process may have edited the book since this draft opened:
            // keep its values for every field the user left alone.
            let fresh = try store.book(id: book.id)
            let index = seriesIndex.trimmingCharacters(in: .whitespaces)
            let edit = BookEdit(
                title: title != book.title ? title.trimmingCharacters(in: .whitespaces) : fresh.title,
                authors: parsedAuthors != book.authors ? parsedAuthors : fresh.authors,
                series: Self.emptyToNil(series) != Self.emptyToNil(book.series ?? "") ? Self.emptyToNil(series) : fresh.series,
                seriesIndex: index != (book.seriesIndex.map(Self.formatIndex) ?? "")
                    ? Double(index).flatMap { (0...100_000).contains($0) ? $0 : nil } : fresh.seriesIndex,
                publisher: Self.emptyToNil(publisher) != Self.emptyToNil(book.publisher ?? "") ? Self.emptyToNil(publisher) : fresh.publisher,
                isbn: Self.emptyToNil(isbn) != Self.emptyToNil(book.isbn ?? "") ? Self.emptyToNil(isbn) : fresh.isbn,
                language: Self.emptyToNil(language) != Self.emptyToNil(book.language ?? "") ? Self.emptyToNil(language) : fresh.language,
                description: Self.emptyToNil(descriptionText) != Self.emptyToNil(book.description ?? "") ? Self.emptyToNil(descriptionText) : fresh.description,
                cover: coverData,
                removeCover: removeCover
            )
            return try await store.update(book, edit)
        } catch {
            NSLog("Katalog: save failed for \(book.filePath): \(error)")
            self.error = "Couldn't save: \(error.localizedDescription)"
            return nil
        }
    }

    /// Show a whole index as "3", a fractional one as "1.5" — no trailing ".0".
    nonisolated static func formatIndex(_ n: Double) -> String {
        // Int(n) traps on non-finite or huge values from existing rows.
        n.isFinite && abs(n) < 1e15 && n == n.rounded() ? String(Int(n)) : String(n)
    }

    nonisolated static func emptyToNil(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

/// Per-field preview of an online result: tick what to keep, then Apply.
struct ProposalSheet: View {
    @Bindable var draft: BookDraft
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Apply Online Result").font(.title3).fontWeight(.semibold)
            if draft.proposed.isEmpty {
                Text("Nothing new to apply.").foregroundStyle(Theme.subtle)
            }
            ForEach($draft.proposed) { $row in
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
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    draft.proposed.filter(\.on).forEach { $0.apply() }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!draft.proposed.contains(where: \.on))
            }
        }
        .padding(Theme.spacing * 1.4)
        .frame(width: 460)
    }
}
