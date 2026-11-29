import SwiftUI
import AppKit
import KatalogCore

struct DetailView: View {
    @State private var book: Book
    @EnvironmentObject var store: LibraryStore

    /// The library in display order, owned by ContentView so it is sorted once, not per render.
    let ordered: [Book]

    let startEditing: Bool

    init(book: Book, ordered: [Book], startEditing: Bool = false, onClose: @escaping () -> Void) {
        _book = State(initialValue: book)
        self.ordered = ordered
        self.startEditing = startEditing
        self.onClose = onClose
    }
    @EnvironmentObject var kindle: KindleWatcher
    /// Closes the card; the owner removes it from the window.
    var onClose: () -> Void = {}
    @State private var status: String?
    /// Non-nil while the card is in edit mode.
    @State private var draft: BookDraft?
    @State private var dropTargeted = false
    @State private var expanded = false   // description shown in full
    @FocusState private var focus: BookDraft.Field?
    @State private var showingSearch = false
    @State private var showingProposal = false
    @State private var confirmingDiscard = false
    @State private var closeAfterDiscard = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingRemoval = false
    @State private var heroTint = Self.neutralHero
    @State private var hoverOrigin: CGPoint?   // first pointer position seen in a gutter since opening
    @State private var hoverArmed = false      // set once the pointer has moved from it
    @State private var swipedAway = false   // card flew up after an overscroll past the bottom
    @State private var hoverSide = 0   // -1 / 1 while the pointer is over that gutter
    @State private var neighborTints: [Int64: Color] = [:]   // hero colors of the books beside this one

    @State private var moving = false       // a switch is in flight
    @State private var dimmed = false       // the card is faded out mid-switch
    @State private var drift: CGFloat = 0   // small sideways nudge while switching, in the direction of travel

    var body: some View {
        ZStack {
            // Clear hit area only: the dim/blur lives on the grid, so it ramps up instead of fading in as a layer.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { cancel(thenClose: true) }
            GeometryReader { geo in
                let size = CGSize(width: min(860, geo.size.width - 2 * Self.gutter), height: geo.size.height - 40)
                ZStack {
                    card(size)
                        .offset(x: drift)
                        .opacity(dimmed ? 0 : 1)
                    // The chevrons belong to the window, not the card, so they stay put.
                    HStack(spacing: 0) {
                        navButton(-1).frame(width: Self.gutter)
                        Color.clear.frame(width: size.width).allowsHitTesting(false)
                        navButton(1).frame(width: Self.gutter)
                    }
                    .allowsHitTesting(!moving)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background { shortcuts }
        .contextMenu { menuItems }
        // ⌘E / ⇧⌘R / ⌘⌫ come from the app's Book menu, which posts these.
        .onReceive(NotificationCenter.default.publisher(for: .editCurrentBook)) { _ in edit() }
        .onReceive(NotificationCenter.default.publisher(for: .revealCurrentBook)) { _ in reveal() }
        .onReceive(NotificationCenter.default.publisher(for: .removeCurrentBook)) { _ in
            if draft == nil { confirmingRemoval = true }
        }
        .onAppear { if startEditing { edit() } }
        .onChange(of: book.id) { status = nil; expanded = false }
        .task(id: book.coverPath) {
            let path = book.coverPath
            let color = await Task.detached { path.flatMap { heroColor(forCover: $0) } }.value
            heroTint = color.map(Color.init(nsColor:)) ?? Self.neutralHero
        }
        .task(id: book.id) {
            for n in [neighbor(-1), neighbor(1)].compactMap({ $0 }) where neighborTints[n.id] == nil {
                let path = n.coverPath
                let color = await Task.detached { path.flatMap { heroColor(forCover: $0) } }.value
                neighborTints[n.id] = color.map(Color.init(nsColor:)) ?? Self.neutralHero
            }
        }
        .task(id: book.id) {
            let id = book.id
            if let updated = try? await store.cachePageCount(book), book.id == id { book = updated }
        }
        .sheet(isPresented: $showingSearch) {
            if let d = draft {
                MetadataSearchView(
                    query: MetadataFetch.initialQuery(isbn: BookDraft.emptyToNil(d.isbn), title: d.title, author: d.firstAuthor)
                ) { result in
                    Task { await d.fetchProposal(result); showingProposal = true }
                }
            }
        }
        .sheet(isPresented: $showingProposal) { if let d = draft { ProposalSheet(draft: d) } }
        .confirmationDialog("Discard changes?", isPresented: $confirmingDiscard) {
            Button("Discard", role: .destructive) {
                draft = nil
                if closeAfterDiscard { onClose() }
            }
            Button("Keep Editing", role: .cancel) {}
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
    private static let swipeAwayDistance: CGFloat = 110   // overscroll past the bottom that closes the card
    private static let peekGap: CGFloat = 40   // between the card and its gutter; the chevron sits in it
    private static let switchNudge: CGFloat = 24   // how far the card drifts while switching books

    /// The one card in focus: the read-only `BookPage`, or the inline editor.
    private func card(_ size: CGSize) -> some View {
        ScrollView {
            if draft != nil {
                VStack(spacing: 0) { editHero; editLower }
            } else {
                BookPage(book: book, tint: heroTint, expanded: $expanded, status: $status,
                         filter: filter, edit: { edit($0) }, reveal: reveal, setCover: setCover)
            }
        }
        .id(book.id)   // fresh scroll position (at top) on every switch; swapped while faded out
        .scrollEdgeEffectHidden(true, for: .top)   // no edge shade/line under the floating chrome
        // Swipe away: past the bottom, the trackpad's elastic overscroll first bounces; pulling
        // further closes the card. ponytail: needs elastic scrolling — a plain mouse wheel can't
        // overscroll, so those users keep the close button and Esc.
        .onScrollGeometryChange(for: CGFloat.self) { g in
            g.contentOffset.y - max(0, g.contentSize.height - g.containerSize.height)
        } action: { _, overscroll in
            if overscroll > Self.swipeAwayDistance { swipeAway() }
        }
        .frame(width: size.width, height: size.height)
        .background(Theme.bg)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        // Depth: a hairline rim catches the light, a soft shadow lifts the card off the blur.
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
            .strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 40, y: 24)
        // Chrome floats over the card (fixed while scrolling).
        .overlay(alignment: .topLeading) { if let d = draft { findOnlineButton(d) } else { closeButton } }
        .overlay(alignment: .topTrailing) { chrome }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: draft == nil)
        .offset(y: swipedAway ? -160 : 0)
        .opacity(swipedAway ? 0 : 1)
        .onChange(of: store.books) { syncWithStore() }
        .onChange(of: draft == nil) { syncWithStore() }   // catch up on what changed while editing
    }

    /// Follow the library when something else (the MCP server) edited this book.
    /// Compares fields, not the whole struct: the page-count cache rewrites the
    /// row too and must not reassign. Never touches the book under an open draft.
    private func syncWithStore() {
        guard draft == nil else { return }
        guard let fresh = store.books.first(where: { $0.id == book.id }) else { onClose(); return }
        if fresh.title != book.title || fresh.authors != book.authors || fresh.series != book.series
            || fresh.seriesIndex != book.seriesIndex || fresh.publisher != book.publisher
            || fresh.isbn != book.isbn || fresh.language != book.language
            || fresh.description != book.description || fresh.coverPath != book.coverPath
            || fresh.filePath != book.filePath {
            book = fresh
        }
    }

    /// Hidden buttons carry the keyboard shortcuts: arrows step in read mode
    /// (they'd steal the caret in a field), ⌘[ / ⌘] save-and-step and ⌘↩ saves in edit mode.
    private var shortcuts: some View {
        Group {
            if draft == nil {
                Button("Previous Book") { go(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(neighbor(-1) == nil)
                Button("Next Book") { go(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(neighbor(1) == nil)
            } else {
                Button("Previous Book") { go(-1) }.keyboardShortcut("[", modifiers: .command)
                    .disabled(neighbor(-1) == nil || !(draft?.canSave ?? false))
                Button("Next Book") { go(1) }.keyboardShortcut("]", modifiers: .command)
                    .disabled(neighbor(1) == nil || !(draft?.canSave ?? false))
                Button("Done") { done() }.keyboardShortcut(.return, modifiers: .command)
            }
        }
        .opacity(0).allowsHitTesting(false)
    }

    private static let neutralHero = Color(white: 0.22)

    // MARK: Edit mode layout — the read-mode page is BookPage

    private var editHero: some View {
        HStack(alignment: .top, spacing: 32) {
            editCover
            editFields
        }
        .padding(.horizontal, 64)
        .padding(.top, 64)   // clears the chrome row
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
        .heroBackground(heroTint)
    }

    private var editLower: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Description").font(.system(size: 20, weight: .semibold, design: .serif))
            // ponytail: description edits are plain text; renderedDescription handles non-HTML.
            TextEditor(text: bind(\.descriptionText))
                .font(.body).scrollContentBackground(.hidden)
                .focused($focus, equals: .description)
                .frame(minHeight: 160)
                .padding(6)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            InfoGrid(book: book, reveal: reveal) {
                input("Language", \.language, .language)
            } publisher: {
                input("Publisher", \.publisher, .publisher)
            } isbn: {
                input("ISBN", \.isbn, .isbn)
            } series: {
                // Edited in the hero; mirrored here so the grid stays complete.
                if let d = draft {
                    Text([d.series, d.seriesIndex.isEmpty ? "" : "#\(d.seriesIndex)"].filter { !$0.isEmpty }.joined(separator: " "))
                }
            }
            .padding(.top, 20)
        }
        .padding(32)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
    }

    // MARK: Edit cover

    @ViewBuilder private var editCover: some View {
        if let d = draft {
            let cover = ZStack {
                if let image = d.coverImage {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    // removeCover forces the placeholder by hiding the current cover.
                    CoverImage(path: d.removeCover ? nil : book.coverPath, title: book.title,
                               authors: book.authors.joined(separator: ", "), maxPixel: 600)
                }
            }
            .coverFrame(dropTargeted: dropTargeted)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, let data = try? Data(contentsOf: url),
                      NSImage(data: data) != nil else { return false }
                d.setCover(data)
                return true
            } isTargeted: { dropTargeted = $0 }
            coverWell(cover, d)
        }
    }

    /// Edit mode: click, drop or paste an image; right-click to paste or remove.
    private func coverWell(_ cover: some View, _ d: BookDraft) -> some View {
        cover
            .overlay(alignment: .bottom) {
                Text("Click, drop, or paste")
                    .font(.caption2).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.45), in: Capsule())
                    .padding(8)
                    .opacity(dropTargeted ? 1 : 0.7)
            }
            .contentShape(Rectangle())
            .onTapGesture { d.chooseCover() }
            .focusable()
            .focusEffectDisabled()
            .onPasteCommand(of: [.image, .fileURL]) { _ in d.pasteCover() }
            .contextMenu {
                Button { d.pasteCover() } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                    .disabled(!d.clipboardHasImage)
                Button(role: .destructive) { d.clearCover() } label: { Label("Remove", systemImage: "trash") }
                    .disabled(d.removeCover || (book.coverPath == nil && d.coverData == nil))
            }
            .help("Click to choose, drag an image here, or paste to replace the cover")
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
    // MARK: Edit fields — series, title, authors

    private var editFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                input("Series", \.series, .series)
                input("#", \.seriesIndex, .seriesIndex).frame(width: 56)
            }
            .font(.caption)
            titleField
            authorFields
            if let message = draft?.error ?? status {
                Text(message).font(.caption).foregroundStyle(draft?.error == nil ? .white.opacity(0.7) : .red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleField: some View {
        TextField("Title", text: bind(\.title), axis: .vertical)
            .font(.system(size: 30, weight: .bold, design: .serif))
            .foregroundStyle(.white)
            .fieldBox()
            .focused($focus, equals: .title)
            .textInputSuggestions { suggestionList(.title, \.title) }
    }

    private var authorFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(draft?.authors.indices ?? 0..<0, id: \.self) { i in
                HStack(spacing: 6) {
                    TextField("Author", text: authorBinding(i))
                        .font(.title3).fieldBox()
                        .focused($focus, equals: .author)
                        .textInputSuggestions {
                            ForEach(draft?.suggestions(.author, draft?.authors[safe: i] ?? "") ?? [], id: \.self) {
                                Text($0).textInputCompletion($0)
                            }
                        }
                    if (draft?.authors.count ?? 0) > 1 {
                        Button { draft?.authors.remove(at: i) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.white.opacity(0.6))
                            .accessibilityLabel("Remove author")
                    }
                }
            }
            Button { draft?.authors.append("") } label: { Label("Add Author", systemImage: "plus") }
                .buttonStyle(.plain).font(.caption).foregroundStyle(.white.opacity(0.7))
        }
    }

    // MARK: Draft bindings and inputs

    private func bind(_ kp: ReferenceWritableKeyPath<BookDraft, String>) -> Binding<String> {
        Binding(get: { draft?[keyPath: kp] ?? "" }, set: { draft?[keyPath: kp] = $0 })
    }

    private func authorBinding(_ i: Int) -> Binding<String> {
        Binding(get: { draft?.authors[safe: i] ?? "" },
                set: { if draft?.authors.indices.contains(i) == true { draft?.authors[i] = $0 } })
    }

    /// Single-line draft field styled like the read-only text it replaces.
    private func input(_ prompt: String, _ kp: ReferenceWritableKeyPath<BookDraft, String>,
                       _ field: BookDraft.Field) -> some View {
        TextField(prompt, text: bind(kp))
            .fieldBox()
            .focused($focus, equals: field)
            .textInputSuggestions { suggestionList(field, kp) }
    }

    @ViewBuilder private func suggestionList(_ field: BookDraft.Field,
                                             _ kp: ReferenceWritableKeyPath<BookDraft, String>) -> some View {
        ForEach(draft?.suggestions(field, draft?[keyPath: kp] ?? "") ?? [], id: \.self) {
            Text($0).textInputCompletion($0)
        }
    }

    /// Filter the main grid to `query` and close the detail.
    private func filter(_ query: String) {
        store.filterRequest = query
        onClose()
    }

    private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: book.filePath)])
    }

    // MARK: Edit mode

    private func edit(_ field: BookDraft.Field? = nil) {
        if draft == nil { draft = BookDraft(book: book, library: store.books) }
        guard let field else { return }
        // Fields only exist once the card has switched modes.
        Task { try? await Task.sleep(for: .milliseconds(80)); focus = field }
    }

    /// Leave edit mode (confirming if dirty); with `thenClose`, also close the card.
    private func cancel(thenClose: Bool = false) {
        if draft?.dirty == true {
            closeAfterDiscard = thenClose
            confirmingDiscard = true
        } else {
            draft = nil
            if thenClose { onClose() }
        }
    }

    private func done() { save(then: nil) }

    /// Save the draft; with `next`, move on to that book (staying in edit mode) instead of leaving it.
    private func save(then next: Book?) {
        guard let d = draft, d.canSave else { return }
        guard d.dirty else { if let next { show(next) } else { draft = nil }; return }
        Task {
            guard let saved = await d.save(in: store) else { return }
            book = saved
            if let next { show(next) } else { draft = nil }
        }
    }

    private func swipeAway() {
        guard !swipedAway, draft == nil else { return }   // never swipe away unsaved edits
        withAnimation(.easeIn(duration: 0.22)) { swipedAway = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { onClose() }
    }

    /// Make `next` the current book. The pages are identical to what is on screen, so the caller
    /// runs this without animation and nothing visibly changes.
    private func land(_ next: Book) {
        book = next
        expanded = false
        // Prefetched, so the new page arrives in its own color instead of crossfading in.
        if let tint = neighborTints[next.id] { heroTint = tint }
        if draft != nil { draft = BookDraft(book: next, library: store.books) }
    }

    private func withoutAnimation(_ body: () -> Void) {
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t, body)
    }

    /// Switch books calmly in place: a short fade with a small nudge in the direction of travel,
    /// swap while invisible, then settle back in. One card, nothing lingering beside it.
    private func show(_ next: Book) {
        guard !moving else { return }
        let forward = (index ?? 0) < (ordered.firstIndex { $0.id == next.id } ?? 0)
        let nudge: CGFloat = reduceMotion ? 0 : (forward ? -1 : 1) * Self.switchNudge
        moving = true
        withAnimation(.easeIn(duration: 0.14)) { dimmed = true; drift = nudge } completion: {
            withoutAnimation { land(next); drift = -nudge }
            withAnimation(.smooth(duration: 0.32)) { dimmed = false; drift = 0 } completion: { moving = false }
        }
    }

    private func go(_ delta: Int) {
        guard !moving, let next = neighbor(delta) else { return }
        if draft?.dirty == true { save(then: next) } else { show(next) }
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

    /// Prev/next: a thin curved chevron in the gutter (the whole strip is the target).
    private func navButton(_ delta: Int) -> some View {
        let i = index
        let disabled = delta < 0 ? (i ?? 0) <= 0
                                 : i.map { $0 >= ordered.count - 1 } ?? true
        return Button { go(delta) } label: {
            ChevronShape()
                .stroke(Color.gray.opacity(hoverSide == delta ? 1 : 0.6),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                .frame(width: 14, height: 44)
                .scaleEffect(x: delta < 0 ? -1 : 1)
                // Just off the card's edge.
                .padding(delta < 0 ? .trailing : .leading, (Self.peekGap - 14) / 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: delta < 0 ? .trailing : .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0 : 1)
        .help(delta < 0 ? "Previous book" : "Next book")
        // Ignore the pointer until it actually moves: clicking a tile at the grid's edge opens the
        // card with the pointer already in a gutter, and that shouldn't light the chevron.
        .onContinuousHover(coordinateSpace: .global) { phase in
            switch phase {
            case .active(let p):
                if !hoverArmed {
                    if let o = hoverOrigin { hoverArmed = hypot(p.x - o.x, p.y - o.y) > 2 } else { hoverOrigin = p }
                }
                if hoverArmed { hoverSide = delta }
            case .ended:
                if hoverSide == delta { hoverSide = 0 }
            }
        }
        .animation(.easeOut(duration: 0.15), value: hoverSide)
    }

    private var closeButton: some View {
        // Plain button in a glass circle: `.buttonStyle(.glass)` pads the label and came out oversized.
        Button { onClose() } label: {
            Image(systemName: "xmark").font(.system(size: 14, weight: .semibold))
                .frame(width: 36, height: 36).contentShape(Circle())
        }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .keyboardShortcut(.cancelAction)
            .help("Close")
            .padding(16)
            .environment(\.colorScheme, .dark)   // sits on the hero; keep the glass symbols light
    }

    @ViewBuilder private var chrome: some View {
        if let d = draft { editChrome(d) } else { readChrome }
    }

    private var readChrome: some View {
        HStack(spacing: 0) {
            // Text, like Contacts: macOS has no settled "edit" glyph.
            Button { edit() } label: {
                Text("Edit").font(.system(size: 13, weight: .semibold))
                    .padding(.leading, 16).padding(.trailing, 6)
                    .frame(height: 36).contentShape(Rectangle())
            }
                .buttonStyle(.plain)
                .help("Edit metadata")
            Menu { menuItems } label: { chromeIcon("ellipsis") }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(16)
        .environment(\.colorScheme, .dark)
    }

    /// Edit-mode chrome, top right: Cancel and an accent-tinted Done side by side.
    private func editChrome(_ d: BookDraft) -> some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                cancelButton(d)
                Button { done() } label: {
                    Group {
                        if d.saving { ProgressView().controlSize(.small) }
                        else { Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)) }
                    }
                    .frame(width: 36, height: 36).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(Theme.accent).interactive(), in: .circle)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!d.canSave)
                .opacity(d.canSave ? 1 : 0.5)
                .help("Done (⌘S)")
            }
        }
        .padding(16)
        .environment(\.colorScheme, .dark)
    }

    /// Edit mode, top left (where Close sits when reading): the online lookup, labeled.
    private func findOnlineButton(_ d: BookDraft) -> some View {
        Button { showingSearch = true } label: {
            HStack(spacing: 6) {
                if d.fetching { ProgressView().controlSize(.small) }
                else { Image(systemName: "magnifyingglass") }
                Text("Find Metadata Online")
            }
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 14)
            .frame(height: 36)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .disabled(d.fetching)
        .help("Search Open Library and pick the right match to fill in title, authors, cover and more")
        .padding(16)
        .environment(\.colorScheme, .dark)
    }

    /// Edit mode's Cancel: a glass circle beside Done.
    private func cancelButton(_ d: BookDraft) -> some View {
        Button { cancel() } label: {
            Image(systemName: "xmark").font(.system(size: 14, weight: .semibold))
                .frame(width: 36, height: 36).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .keyboardShortcut(.cancelAction)
        .disabled(d.saving)   // the rewrite can't be aborted midway
        .help("Cancel editing")
    }

    private func chromeIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 14, weight: .semibold))
            .frame(width: 42, height: 36).contentShape(Rectangle())
    }

    @ViewBuilder private var menuItems: some View {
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

}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

private extension View {
    /// Subtle field background so an input reads like the text it replaces.
    func fieldBox() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// Tall, thin, gently curved "⟩" for the prev/next gutters (mirrored for "⟨").
private struct ChevronShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        return p
    }
}
