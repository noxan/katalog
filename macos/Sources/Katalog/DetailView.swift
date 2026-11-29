import SwiftUI
import AppKit
import KatalogCore

struct DetailView: View {
    @State private var book: Book
    @EnvironmentObject var store: LibraryStore

    /// The library in display order, owned by ContentView so it is sorted once, not per render.
    let ordered: [Book]

    init(book: Book, ordered: [Book]) {
        _book = State(initialValue: book)
        self.ordered = ordered
    }
    @EnvironmentObject var kindle: KindleWatcher
    @Environment(\.dismiss) private var dismiss
    @State private var status: String?
    @State private var hoverSide = 0   // -1 left, 1 right, 0 none
    @State private var editing = false
    @State private var dropTargeted = false
    @State private var expanded = false   // description shown in full
    @State private var editFocus: EditView.Field?
    @State private var confirmingRemoval = false

    var body: some View {
        ZStack {
            // Ambient backdrop: the book's own cover, blurred — the only color in the room.
            CoverImage(path: book.coverPath)
                .frame(width: 560, height: 500)
                .clipped()
                .blur(radius: 70)
                .opacity(0.9)
            // ponytail: a nil cover just blurs the neutral placeholder — a soft wash, no branch needed.

            // One calm frosted surface the content sits directly on. Replaces per-section boxes.
            Rectangle().fill(.regularMaterial)

            content
        }
        .frame(width: 560, height: 500)
        .overlay(alignment: .leading) { navButton(-1) }
        .overlay(alignment: .trailing) { navButton(1) }
        .overlay(alignment: .topTrailing) { chrome }
        .contextMenu { menuItems }
        .onChange(of: book.id) { status = nil; expanded = false }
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
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(store.isManaged(book)
                 ? "The book will be moved to the Trash."
                 : "The book will be removed from the library. The file stays where it is.")
        }
    }

    private var content: some View {
        #if DEBUG
        _ = DescriptionHTMLCheck.run
        #endif
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: Theme.spacing) {
                leftColumn
                rightColumn
            }

            if let desc = book.description, !desc.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(renderedDescription(desc)).font(.callout).lineSpacing(2).foregroundStyle(Theme.text)
                            .lineLimit(expanded ? nil : 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        // ponytail: character count stands in for "is it actually truncated".
                        if desc.count > 400 {
                            Button(expanded ? "Less" : "More") { expanded.toggle() }
                                .buttonStyle(.plain).font(.callout).foregroundStyle(Theme.accent)
                        }
                    }
                }
            } else {
                placeholder("Add description…", .description)
                    .font(.callout)
            }

            if let status {
                Text(status).font(.caption).foregroundStyle(Theme.subtle)
            }

            Spacer(minLength: 0)
        }
        .padding(Theme.spacing * 1.6)
    }

    // MARK: Left — cover + primary action

    private var leftColumn: some View {
        CoverImage(path: book.coverPath, title: book.title,
                   authors: book.authors.joined(separator: ", "))
            .frame(width: Theme.coverWidth, height: Theme.coverHeight)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radius)
                    .strokeBorder(dropTargeted ? Theme.accent : .clear, lineWidth: 3)
            )
            .shadow(color: .black.opacity(0.5), radius: 18, y: 12)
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

    // MARK: Right — title + aligned metadata

    private var rightColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(book.title)
                .font(.title2).fontWeight(.semibold).tracking(-0.3)
                .foregroundStyle(Theme.text)
            HStack(spacing: 0) {
                ForEach(Array(book.authors.enumerated()), id: \.offset) { i, author in
                    FilterLink(text: author) { filter(author) }
                    if i < book.authors.count - 1 { Text(", ") }
                }
            }
            .font(.body).foregroundStyle(Theme.subtle)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 10) {
                ForEach(metadataRows, id: \.0) { label, value, field in
                    GridRow {
                        Text(label).foregroundStyle(Theme.subtle)
                        if value.isEmpty, let field {
                            placeholder("Add \(label.lowercased())…", field)
                        } else if label == "Series", let series = book.series {
                            FilterLink(text: value) { filter(series) }.foregroundStyle(Theme.text)
                        } else {
                            Text(value).foregroundStyle(Theme.text).textSelection(.enabled)
                        }
                    }
                }
            }
            .font(.subheadline)
            .padding(.top, 16)

            transferSection.padding(.top, 16)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Metadata rows; an empty editable value (with its field) renders as an "Add…" placeholder.
    private var metadataRows: [(String, String, EditView.Field?)] {
        let pos = book.seriesIndex.map { " #\(EditView.formatIndex($0))" } ?? ""
        let series = book.series.flatMap { $0.isEmpty ? nil : $0 + pos } ?? ""
        let pageValue = book.pageCount > 0 ? "\(book.pageCount)" :
                        book.pageCount < 0 ? "~\(-book.pageCount)" : ""
        return [
            ("Series", series, .series),
            ("Publisher", book.publisher ?? "", .publisher),
            ("Format", book.format.uppercased(), nil),
            ("Language", book.language ?? "", .language),
            ("ISBN", book.isbn ?? "", .isbn),
            ("Pages", pageValue, nil),
            ("Added", formattedAdded, nil),
        ]
    }

    private func placeholder(_ text: String, _ field: EditView.Field) -> some View {
        Button(text) { edit(field) }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.subtle.opacity(0.6))
    }

    /// Filter the main grid to `query` and close the detail.
    private func filter(_ query: String) {
        store.filterRequest = query
        dismiss()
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

    // MARK: Chrome — close + overflow menu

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

    /// Prev/next book, docked to the dialog's left (-1) and right (1) edges.
    private func navButton(_ delta: Int) -> some View {
        let i = index
        let disabled = delta < 0 ? (i ?? 0) <= 0
                                 : i.map { $0 >= ordered.count - 1 } ?? true
        return Button { step(delta) } label: {
            Image(systemName: delta < 0 ? "chevron.backward.circle.fill" : "chevron.forward.circle.fill")
        }
        .buttonStyle(.plain)
        .font(.largeTitle)
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(.secondary)
        .keyboardShortcut(delta < 0 ? .leftArrow : .rightArrow, modifiers: [])
        .disabled(disabled)
        .help(delta < 0 ? "Previous book" : "Next book")
        .padding(Theme.spacing)
        .frame(maxHeight: .infinity)   // tall hover strip along the edge
        .contentShape(Rectangle())
        .opacity(disabled ? 0 : hoverSide == delta ? 1 : 0.35)
        .animation(.easeInOut(duration: 0.15), value: hoverSide)
        .onHover { hoverSide = $0 ? delta : 0 }
    }

    private var chrome: some View {
        HStack(spacing: 12) {
            Menu {
                menuItems
            } label: {
                Image(systemName: "ellipsis.circle.fill")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .font(.title2)
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(.secondary)
        .padding(Theme.spacing)
    }

    @ViewBuilder private var menuItems: some View {
        Button { edit() } label: {
            Label("Edit Metadata…", systemImage: "pencil")
        }
        .keyboardShortcut("e", modifiers: .command)
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: book.filePath)])
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        Divider()
        Button(role: .destructive) {
            confirmingRemoval = true
        } label: {
            Label("Remove…", systemImage: "trash")
        }
        .keyboardShortcut(.delete, modifiers: .command)
    }

    // MARK: Transfer

    @ViewBuilder private var transferSection: some View {
        if kindle.devices.isEmpty {
            Label("Connect a Kindle to transfer", systemImage: "cable.connector.horizontal")
                .font(.caption).foregroundStyle(Theme.subtle)
                .multilineTextAlignment(.center)
        } else {
            let working = kindle.busy(book)
            ForEach(kindle.devices) { dev in
                if kindle.onDevice(book) {
                    // Present/settled state: secondary bordered button, accent
                    // checkmark. The menu chevron keeps it reading as interactive.
                    Menu {
                        Button(role: .destructive) { remove(from: dev) } label: {
                            Label("Remove from \(dev.name)", systemImage: "trash")
                        }
                    } label: {
                        // Explicit HStack: a Menu's `.button` style collapses
                        // Label's icon/title spacing, so it wouldn't match the
                        // Send button. 6pt mirrors Label's default.
                        HStack(spacing: 6) {
                            if working { ProgressView().controlSize(.small) }
                            else { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent) }
                            Text(working ? "Removing…" : "On \(dev.name)")
                        }
                    }
                    .menuStyle(.button)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .fixedSize()
                    .disabled(working)
                } else if kindle.scanning {
                    // Keys aren't in yet — the book may already be on the device,
                    // so don't imply it isn't with a Send button.
                    Label {
                        Text("Checking \(dev.name)…")
                    } icon: { ProgressView().controlSize(.small) }
                        .font(.subheadline).foregroundStyle(Theme.subtle)
                } else {
                    // Primary call-to-action: filled accent button, same height.
                    Button { send(to: dev) } label: {
                        Label {
                            Text(working ? "Converting…" : "Send to \(dev.name)")
                        } icon: {
                            if working { ProgressView().controlSize(.small) }
                            else { Image(systemName: "arrow.right.circle.fill") }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(Theme.accent)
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
