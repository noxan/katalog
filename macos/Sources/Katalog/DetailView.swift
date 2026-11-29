import SwiftUI
import AppKit
import KatalogCore

struct DetailView: View {
    @State private var book: Book
    @EnvironmentObject var store: LibraryStore

    /// The library in display order, owned by ContentView so it is sorted once, not per render.
    let ordered: [Book]

    init(book: Book, ordered: [Book], onClose: @escaping () -> Void) {
        _book = State(initialValue: book)
        self.ordered = ordered
        self.onClose = onClose
    }
    @EnvironmentObject var kindle: KindleWatcher
    /// Closes the card; the owner removes it from the window.
    var onClose: () -> Void = {}
    @State private var status: String?
    @State private var editing = false
    @State private var dropTargeted = false
    @State private var expanded = false   // description shown in full
    @State private var editFocus: EditView.Field?
    @State private var confirmingRemoval = false
    @State private var heroTint = Self.neutralHero

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                navButton(-1).frame(width: Self.gutter)
                card
                    .frame(width: min(860, geo.size.width - 2 * Self.gutter), height: geo.size.height - 40)
                navButton(1).frame(width: Self.gutter)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .contextMenu { menuItems }
        // ⌘E / ⇧⌘R / ⌘⌫ come from the app's Book menu, which posts these.
        .onReceive(NotificationCenter.default.publisher(for: .editCurrentBook)) { _ in edit() }
        .onReceive(NotificationCenter.default.publisher(for: .revealCurrentBook)) { _ in reveal() }
        .onReceive(NotificationCenter.default.publisher(for: .removeCurrentBook)) { _ in confirmingRemoval = true }
        .onChange(of: book.id) { status = nil; expanded = false }
        .task(id: book.coverPath) {
            let path = book.coverPath
            let color = await Task.detached { path.flatMap { heroColor(forCover: $0) } }.value
            heroTint = color.map(Color.init(nsColor:)) ?? Self.neutralHero
        }
        .task(id: book.id) {
            let id = book.id
            if let updated = try? await store.cachePageCount(book), book.id == id { book = updated }
        }
        .sheet(isPresented: $editing) {
            EditView(book: book, focus: editFocus, neighbor: neighbor, onOpen: { book = $0 }) { book = $0 }
                .id(book.id)
        }
        .confirmationDialog("Remove \(book.title)?", isPresented: $confirmingRemoval) {
            Button("Remove", role: .destructive) {
                store.remove(book)
                onClose()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(store.isManaged(book)
                 ? "The book will be moved to the Trash."
                 : "The book will be removed from the library. The file stays where it is.")
        }
    }

    private static let gutter: CGFloat = 72

    /// The book page itself: hero + description in one scrolling rounded card.
    private var card: some View {
        ScrollView {
            VStack(spacing: 0) {
                hero
                lower
            }
        }
        .background(Theme.bg)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 10)
        // ponytail: chrome floats over the card (fixed while scrolling).
        .overlay(alignment: .topLeading) { closeButton }
        .overlay(alignment: .topTrailing) { chrome }
    }

    private static let neutralHero = Color(white: 0.22)

    // MARK: Hero — cover-colored band, always dark-scheme so text stays white

    private var hero: some View {
        #if DEBUG
        _ = DescriptionHTMLCheck.run
        #endif
        return HStack(alignment: .top, spacing: 32) {
            leftColumn
            rightColumn
        }
        .padding(.horizontal, 64)
        .padding(.top, 64)
        .padding(.bottom, 32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [heroTint.mix(with: .white, by: 0.12), heroTint],
                                   startPoint: .top, endPoint: .bottom))
        .environment(\.colorScheme, .dark)
    }

    // MARK: Lower — description, follows system appearance

    private var lower: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Description").font(.system(size: 20, weight: .semibold, design: .serif))
            if let desc = book.description, !desc.isEmpty {
                Text(renderedDescription(desc)).font(.body).lineSpacing(3)
                    .lineLimit(expanded ? nil : 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // ponytail: character count stands in for "is it actually truncated".
                if desc.count > 400 {
                    Button(expanded ? "Less" : "More") { expanded.toggle() }
                        .buttonStyle(.plain).foregroundStyle(Theme.accent)
                }
            } else {
                placeholder("Add description…", .description)
            }
            information.padding(.top, 20)
        }
        .padding(32)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
    }

    // MARK: Left — cover

    private var leftColumn: some View {
        CoverImage(path: book.coverPath, title: book.title,
                   authors: book.authors.joined(separator: ", "), maxPixel: 600)
            .frame(width: 200, height: 300)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(dropTargeted ? Theme.accent : .clear, lineWidth: 3)
            )
            .shadow(color: .black.opacity(0.45), radius: 24, y: 14)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, let data = try? Data(contentsOf: url),
                      NSImage(data: data) != nil else { return false }
                setCover(data)
                return true
            } isTargeted: { dropTargeted = $0 }
    }

    /// Replace the cover directly, keeping every other field as is.
    private func setCover(_ data: Data) {
        let current = book
        let edit = BookEdit(title: current.title, authors: current.authors, series: current.series,
                            seriesIndex: current.seriesIndex, publisher: current.publisher,
                            isbn: current.isbn, language: current.language,
                            description: current.description, cover: data, removeCover: false)
        Task {
            do {
                let saved = try await store.update(current, edit)
                if book.id == saved.id { book = saved }
            } catch {
                status = "Couldn't set cover: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Right — series, title, authors, transfer

    private var rightColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            seriesEyebrow
            Text(book.title)
                .font(.system(size: 30, weight: .bold, design: .serif))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(book.authors, id: \.self) { author in
                HStack(spacing: 4) {
                    FilterLink(text: author) { filter(author) }
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                }
                .font(.title3).foregroundStyle(.white.opacity(0.85))
            }
            transferSection.padding(.top, 16)
            if let status {
                Text(status).font(.caption).foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var seriesEyebrow: some View {
        if let series = book.series, !series.isEmpty {
            let pos = book.seriesIndex.map { "BOOK \(EditView.formatIndex($0)), " } ?? ""
            Button { filter(series) } label: { eyebrow("\(pos)\(series.uppercased()) ›") }
                .buttonStyle(.plain).pointerStyle(.link)
                .foregroundStyle(.white.opacity(0.6))
        } else {
            Button { edit(.series) } label: { eyebrow("ADD SERIES…") }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.35))
        }
    }

    private func eyebrow(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).tracking(1).underline()
    }

    // MARK: Information — label-over-value cells, three per row

    private var information: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Information").font(.system(size: 20, weight: .semibold, design: .serif))
            VStack(spacing: 0) {
                infoRow {
                    infoCell("Format", first: true) { Text(book.format.uppercased()) }
                    infoCell("Pages") { Text(pagesText) }
                    infoCell("Added") { Text(formattedAdded) }
                }
                Divider()
                infoRow {
                    editableCell("Language", book.language, .language, first: true)
                    editableCell("Publisher", book.publisher, .publisher)
                    editableCell("ISBN", book.isbn, .isbn)
                }
                Divider()
                infoRow {
                    infoCell("Series", first: true) { seriesValue }
                    infoCell("File") {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(fileURLWithPath: book.filePath).lastPathComponent)
                                .lineLimit(1).truncationMode(.middle)
                            Button { reveal() } label: { Text("Show in Finder ›") }
                                .buttonStyle(.plain).foregroundStyle(Theme.accent).pointerStyle(.link)
                        }
                    }
                    Color.clear.frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func infoRow<Content: View>(@ViewBuilder _ cells: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 0) { cells() }.padding(.vertical, 14)
    }

    private func infoCell<Value: View>(_ label: String, first: Bool = false,
                                       @ViewBuilder _ value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.caption2.weight(.semibold)).tracking(0.8).foregroundStyle(Theme.subtle)
            value().font(.subheadline).textSelection(.enabled)
        }
        .padding(.leading, first ? 0 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            if !first { Rectangle().fill(.quaternary).frame(width: 1) }
        }
    }

    @ViewBuilder private func editableCell(_ label: String, _ value: String?, _ field: EditView.Field,
                                           first: Bool = false) -> some View {
        infoCell(label, first: first) {
            if let value, !value.isEmpty { Text(value) }
            else { placeholder("Add \(label.lowercased())…", field) }
        }
    }

    @ViewBuilder private var seriesValue: some View {
        if let series = book.series, !series.isEmpty {
            let pos = book.seriesIndex.map { " #\(EditView.formatIndex($0))" } ?? ""
            FilterLink(text: series + pos) { filter(series) }
        } else {
            placeholder("Add series…", .series)
        }
    }

    private var pagesText: String {
        book.pageCount > 0 ? "\(book.pageCount)" : book.pageCount < 0 ? "~\(-book.pageCount)" : "—"
    }

    private func placeholder(_ text: String, _ field: EditView.Field) -> some View {
        Button(text) { edit(field) }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.subtle.opacity(0.6))
    }

    /// Filter the main grid to `query` and close the detail.
    private func filter(_ query: String) {
        store.filterRequest = query
        onClose()
    }

    private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: book.filePath)])
    }

    private func edit(_ field: EditView.Field? = nil) {
        editFocus = field
        editing = true
    }

    private static let isoParser = ISO8601DateFormatter()
    private static let dateDisplay: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; return f
    }()
    private var formattedAdded: String {
        // ponytail: unknown ISO variant → show the raw string rather than hide the row.
        if let d = Self.isoParser.date(from: book.addedAt) { return Self.dateDisplay.string(from: d) }
        return book.addedAt
    }

    // MARK: Chrome — close, edit + overflow menu

    /// Use exactly the same ordering preferences as the main grid. Grouping's
    /// sorter includes its group order, so navigation also crosses series and
    /// author boundaries in the order they are displayed.
    private var index: Int? { ordered.firstIndex { $0.id == book.id } }

    private func neighbor(_ delta: Int) -> Book? {
        guard let i = index, ordered.indices.contains(i + delta) else { return nil }
        return ordered[i + delta]
    }

    private func step(_ delta: Int) {
        if let next = neighbor(delta) { book = next }
    }

    /// Prev/next book, floating in the gutter left (-1) and right (1) of the card.
    private func navButton(_ delta: Int) -> some View {
        let i = index
        let disabled = delta < 0 ? (i ?? 0) <= 0
                                 : i.map { $0 >= ordered.count - 1 } ?? true
        return Button { step(delta) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 16, weight: .semibold))
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .keyboardShortcut(delta < 0 ? .leftArrow : .rightArrow, modifiers: [])
        .disabled(disabled)
        .opacity(disabled ? 0 : 1)
        .help(delta < 0 ? "Previous book" : "Next book")
    }

    private var closeButton: some View {
        Button { onClose() } label: { chromeIcon("xmark") }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .keyboardShortcut(.cancelAction)
            .help("Close")
            .padding(16)
            .environment(\.colorScheme, .dark)   // sits on the hero; keep the glass symbols light
    }

    private var chrome: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button { edit() } label: { chromeIcon("pencil") }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .help("Edit metadata")
                Menu { menuItems } label: { chromeIcon("ellipsis") }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .fixedSize()
            }
        }
        .padding(16)
        .environment(\.colorScheme, .dark)
    }

    private func chromeIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 13, weight: .semibold)).frame(width: 20, height: 20)
    }

    @ViewBuilder private var menuItems: some View {
        Button { edit() } label: {
            Label("Edit Metadata…", systemImage: "pencil")
        }
        Button { reveal() } label: {
            Label("Show in Finder", systemImage: "folder")
        }
        Divider()
        Button(role: .destructive) {
            confirmingRemoval = true
        } label: {
            Label("Remove…", systemImage: "trash")
        }
    }

    // MARK: Transfer

    @ViewBuilder private var transferSection: some View {
        if kindle.devices.isEmpty {
            Text("Connect a Kindle to send").font(.caption).foregroundStyle(.white.opacity(0.5))
        } else {
            let working = kindle.busy(book)
            ForEach(kindle.devices) { dev in
                if kindle.onDevice(book) {
                    Menu {
                        Button(role: .destructive) { remove(from: dev) } label: {
                            Label("Remove from \(dev.name)", systemImage: "trash")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if working { ProgressView().controlSize(.small) }
                            else { Image(systemName: "checkmark") }
                            Text(working ? "Removing…" : "On \(dev.name)")
                        }
                        .capsuleLabel(fill: .white.opacity(0.2), text: .white)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(working)
                } else if kindle.scanning {
                    // Keys aren't in yet — the book may already be on the device,
                    // so don't imply it isn't with a Send button.
                    Label {
                        Text("Checking \(dev.name)…")
                    } icon: { ProgressView().controlSize(.small) }
                        .font(.subheadline).foregroundStyle(.white.opacity(0.7))
                } else {
                    Button { send(to: dev) } label: {
                        HStack(spacing: 6) {
                            if working { ProgressView().controlSize(.small) }
                            Text(working ? "Converting…" : "Send to \(dev.name)")
                        }
                        .capsuleLabel(fill: .white, text: .black.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(working)
                }
            }
        }
    }

    /// Hand off to the watcher, which owns the work so it keeps running (and
    /// stays visible in the status bar) after this page closes.
    private func remove(from device: Device) { kindle.remove(book, from: device) }

    private func send(to device: Device) {
        do { kindle.send(book, epubPath: try store.transferPath(book), to: device) }
        catch { status = "Failed: \(error.localizedDescription)" }
    }
}

/// Text that reads as a link: pointing hand and underline on hover.
private struct FilterLink: View {
    let text: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(text, action: action)
            .buttonStyle(.plain)
            .underline(hovering)
            .pointerStyle(.link)
            .onHover { hovering = $0 }
    }
}

private extension View {
    func capsuleLabel(fill: Color, text: Color) -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 16).padding(.vertical, 7)
            .background(fill, in: Capsule())
    }
}
