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
    @State private var slideX: CGFloat = 0        // page offset while switching books
    @State private var slideOpacity: Double = 1
    @State private var showingProposal = false
    @State private var confirmingDiscard = false
    @State private var closeAfterDiscard = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingRemoval = false
    @State private var heroTint = Self.neutralHero
    #if DEBUG
    /// Screenshot aid. Forcing hoverSide doesn't stick: the gutter's first onHover(false) resets it.
    private static let debugPeekNext = CommandLine.arguments.contains("-KatalogPeekNext")
    #else
    private static let debugPeekNext = false
    #endif
    @State private var hoverOrigin: CGPoint?   // first pointer position seen in a gutter since opening
    @State private var hoverArmed = false      // set once the pointer has moved from it
    @State private var swipedAway = false   // card flew up after an overscroll past the bottom
    @State private var hoverSide = 0   // -1 / 1 while the pointer is over that gutter
    @State private var heroHeight: CGFloat = 0
    @State private var neighborTints: [Int64: Color] = [:]   // hero colors of the books beside this one

    var body: some View {
        ZStack {
            // Clear hit area only: the dim/blur lives on the grid, so it ramps up instead of fading in as a layer.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { cancel(thenClose: true) }
            GeometryReader { geo in
                let size = CGSize(width: min(860, geo.size.width - 2 * Self.gutter), height: geo.size.height - 40)
                ZStack {
                    // The peeks travel with the page, so a switch never shows them drifting against it.
                    Group {
                        peek(-1, size)
                        peek(1, size)
                    }
                    .offset(x: slideX)
                    .opacity(slideOpacity)
                    // The whole page slides — card, chrome and its chevrons — so the next one comes in from
                    // where it peeked, bringing its own chevrons. Keyed here, not inside the ScrollView,
                    // which doesn't animate its content's insertion.
                    ZStack {
                        HStack(spacing: 0) {
                            navButton(-1).frame(width: Self.gutter)
                            card.frame(width: size.width, height: size.height)
                                .offset(y: swipedAway ? -160 : 0)
                                .opacity(swipedAway ? 0 : 1)
                            navButton(1).frame(width: Self.gutter)
                        }
                        .id(book.id)   // fresh page (scroll at top); swapped without animation, see show(_:)
                        .offset(x: slideX)
                        .opacity(slideOpacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()   // the peeks run off the window edge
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
    private static let slideDistance: CGFloat = 220   // how far a page travels while switching books
    private static let swipeAwayDistance: CGFloat = 110   // overscroll past the bottom that closes the card
    private static let peekGap: CGFloat = 40   // between the card and a peeking neighbor; the chevron sits in it

    /// The book page itself: hero + description in one scrolling rounded card.
    private var card: some View {
        ScrollView {
            VStack(spacing: 0) {
                hero
                // Dark runs on past a short page, so the hero-colored top half of the fill never shows here.
                lower.background { Theme.bg.padding(.bottom, -2000) }
            }
        }
        // Swipe away: past the bottom, the trackpad's elastic overscroll first bounces; pulling
        // further closes the card. ponytail: needs elastic scrolling — a plain mouse wheel can't
        // overscroll, so those users keep the close button and Esc.
        .onScrollGeometryChange(for: CGFloat.self) { g in
            g.contentOffset.y - max(0, g.contentSize.height - g.containerSize.height)
        } action: { _, overscroll in
            if overscroll > Self.swipeAwayDistance { swipeAway() }
        }
        // Rubber-band fill: pulling down past the top reveals more hero color, past the bottom more dark.
        .background {
            VStack(spacing: 0) {
                heroTint.mix(with: .white, by: 0.12)
                Theme.bg
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        // Depth: the card in focus floats above the grid and the peeking neighbors — a hairline
        // rim catches the light, a deep soft shadow lifts it. Both live on the card so they slide with it.
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
            .strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 40, y: 24)
        // ponytail: chrome floats over the card (fixed while scrolling).
        .overlay(alignment: .topLeading) { if draft == nil { closeButton } }
        .overlay(alignment: .topTrailing) { chrome }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: draft == nil)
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
        .padding(.top, draft == nil ? 40 : 64)   // edit mode clears the chrome row
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heroHeight = $0 }
        .background(LinearGradient(colors: [heroTint.mix(with: .white, by: 0.12), heroTint],
                                   startPoint: .top, endPoint: .bottom)
            .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: heroTint))
        .environment(\.colorScheme, .dark)
    }

    // MARK: Lower — description, follows system appearance

    private var lower: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Description").font(.system(size: 20, weight: .semibold, design: .serif))
            if draft != nil {
                // ponytail: description edits are plain text; renderedDescription handles non-HTML.
                TextEditor(text: bind(\.descriptionText))
                    .font(.body).scrollContentBackground(.hidden)
                    .focused($focus, equals: .description)
                    .frame(minHeight: 160)
                    .padding(6)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else if let desc = book.description, !desc.isEmpty {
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
        let cover = ZStack {
            if let image = draft?.coverImage {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                // removeCover forces the placeholder by hiding the current cover.
                CoverImage(path: draft?.removeCover == true ? nil : book.coverPath, title: book.title,
                           authors: book.authors.joined(separator: ", "), maxPixel: 600)
            }
        }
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
            if let draft { draft.setCover(data) } else { setCover(data) }
            return true
        } isTargeted: { dropTargeted = $0 }
        return Group {
            if let d = draft { coverWell(cover, d) } else { cover }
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

    // MARK: Right — series, title, authors, transfer

    private var rightColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            seriesEyebrow
            if draft != nil { titleField } else {
                Text(book.title)
                    .font(.system(size: 30, weight: .bold, design: .serif))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if draft != nil { authorFields } else {
                HStack(spacing: 0) {
                    ForEach(Array(book.authors.enumerated()), id: \.offset) { i, author in
                        FilterLink(text: author) { filter(author) }
                        if i < book.authors.count - 1 { Text(", ") }
                    }
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).padding(.leading, 4)
                }
                .font(.title3).foregroundStyle(.white.opacity(0.85))
                if !heroFacts.isEmpty {
                    Text(heroFacts.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.white.opacity(0.65))
                }
                transferSection.padding(.top, 16)
            }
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

    @ViewBuilder private var seriesEyebrow: some View {
        if draft != nil {
            HStack(spacing: 6) {
                input("Series", \.series, .series)
                input("#", \.seriesIndex, .seriesIndex).frame(width: 56)
            }
            .font(.caption)
        } else if let series = book.series, !series.isEmpty {
            let pos = book.seriesIndex.map { " #\(BookDraft.formatIndex($0))" } ?? ""
            // Same link behavior as the authors: underline only on hover.
            FilterLink(text: "\(series.uppercased())\(pos) ›") { filter(series) }
                .font(.caption.weight(.semibold)).tracking(1)
                .foregroundStyle(.white.opacity(0.6))
        } else {
            Button { edit(.series) } label: { eyebrow("ADD SERIES…") }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.35))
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

    private func eyebrow(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).tracking(1)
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
                    editableCell("Language", book.language.map(Self.languageName), \.language, .language, first: true)
                    editableCell("Publisher", book.publisher, \.publisher, .publisher)
                    editableCell("ISBN", book.isbn, \.isbn, .isbn)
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

    @ViewBuilder private func editableCell(_ label: String, _ value: String?,
                                           _ kp: ReferenceWritableKeyPath<BookDraft, String>,
                                           _ field: BookDraft.Field, first: Bool = false) -> some View {
        infoCell(label, first: first) {
            if draft != nil { input(label, kp, field) }
            else if let value, !value.isEmpty { Text(value) }
            else { placeholder("Add \(label.lowercased())…", field) }
        }
    }

    @ViewBuilder private var seriesValue: some View {
        if let d = draft {
            // Edited in the hero; mirrored here so the grid stays complete.
            Text([d.series, d.seriesIndex.isEmpty ? "" : "#\(d.seriesIndex)"].filter { !$0.isEmpty }.joined(separator: " "))
        } else if let series = book.series, !series.isEmpty {
            let pos = book.seriesIndex.map { " #\(BookDraft.formatIndex($0))" } ?? ""
            FilterLink(text: series + pos) { filter(series) }
        } else {
            placeholder("Add series…", .series)
        }
    }

    /// The at-a-glance line under the authors, Apple Books style: format, length, language, publisher.
    private var heroFacts: [String] { Self.heroFacts(book) }

    fileprivate static func heroFacts(_ book: Book) -> [String] {
        var facts = [book.format.uppercased()]
        if book.pageCount > 0 { facts.append("\(book.pageCount) pages") }
        else if book.pageCount < 0 { facts.append("~\(-book.pageCount) pages") }
        if let code = book.language, !code.isEmpty { facts.append(languageName(code)) }
        if let p = book.publisher, !p.isEmpty { facts.append(p) }
        return facts
    }

    /// "de-DE" → "German"; unknown codes stay as they are.
    fileprivate static func languageName(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    private var pagesText: String {
        book.pageCount > 0 ? "\(book.pageCount)" : book.pageCount < 0 ? "~\(-book.pageCount)" : "—"
    }

    private func placeholder(_ text: String, _ field: BookDraft.Field) -> some View {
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

    private func show(_ next: Book) {
        let forward = (index ?? 0) < (ordered.firstIndex { $0.id == next.id } ?? 0)
        // Explicit out → swap → in rather than an insertion/removal transition: SwiftUI left the
        // removed page stuck half-faded over the grid. One page exists at a time, so nothing lingers.
        let distance: CGFloat = reduceMotion ? 0 : (forward ? -1 : 1) * Self.slideDistance
        withAnimation(.easeIn(duration: 0.15)) {
            slideX = distance; slideOpacity = 0
        } completion: {
            var swap = Transaction(); swap.disablesAnimations = true
            withTransaction(swap) {
                book = next
                expanded = false
                // Prefetched, so the new page arrives in its own color instead of crossfading in.
                if let tint = neighborTints[next.id] { heroTint = tint }
                if draft != nil { draft = BookDraft(book: next, library: store.books) }
                slideX = -distance
            }
            withAnimation(.smooth(duration: 0.3)) { slideX = 0; slideOpacity = 1 }
        }
    }

    private func go(_ delta: Int) {
        guard let next = neighbor(delta) else { return }
        if draft?.dirty == true { save(then: next) } else { show(next) }
    }

    private static let isoParser = ISO8601DateFormatter()
    /// The library stores SQLite-style UTC timestamps.
    private static let sqlParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    private static let dateDisplay: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; return f
    }()
    private var formattedAdded: String {
        // ponytail: unknown ISO variant → show the raw string rather than hide the row.
        if let d = Self.sqlParser.date(from: book.addedAt) ?? Self.isoParser.date(from: book.addedAt) { return Self.dateDisplay.string(from: d) }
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
                // Centered in the gap between this card and the peeking neighbor.
                .padding(delta < 0 ? .trailing : .leading, (Self.peekGap - 14) / 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: delta < 0 ? .trailing : .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0 : 1)
        .help(delta < 0 ? "Previous book" : "Next book")
        // Ignore the pointer until it actually moves: clicking a tile at the grid's edge opens the
        // card with the pointer already in a gutter, and that shouldn't trigger the peek.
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

    /// The neighbor's card peeking in beside this one while its gutter is hovered: a static copy of
    /// its hero and description head, same size and radius, 16pt away.
    @ViewBuilder private func peek(_ delta: Int, _ size: CGSize) -> some View {
        if let n = neighbor(delta) {
            let shown = hoverSide == delta || (delta == 1 && Self.debugPeekNext)
            PeekCard(book: n, tint: neighborTints[n.id] ?? Self.neutralHero)
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .brightness(-0.12)   // recessed behind the card in focus
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
            .offset(x: CGFloat(delta) * (size.width + Self.peekGap + (shown || reduceMotion ? 0 : 40)))
            .opacity(shown ? 1 : 0)
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35), value: shown)
            .allowsHitTesting(false)
        }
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

    /// Edit-mode chrome, top right: a labeled glass capsule for the online lookup, then Cancel
    /// and an accent-tinted Done side by side. Close is hidden while editing.
    private func editChrome(_ d: BookDraft) -> some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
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
                    .padding(.trailing, 8)   // set apart from the Cancel/Done pair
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

/// Static, read-only look of a book's card, for the neighbor peek.
/// ponytail: duplicates the main card's read-mode layout instead of sharing it; that layout is
/// entangled with edit-mode state and callbacks, and the peek never needs them.
private struct PeekCard: View {
    let book: Book
    let tint: Color

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 32) {
                CoverImage(path: book.coverPath, title: book.title,
                           authors: book.authors.joined(separator: ", "), maxPixel: 600)
                    .frame(width: 200, height: 300)
                    .background(Theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .shadow(color: .black.opacity(0.45), radius: 24, y: 14)
                VStack(alignment: .leading, spacing: 8) {
                    if let series = book.series, !series.isEmpty {
                        let pos = book.seriesIndex.map { " #\(BookDraft.formatIndex($0))" } ?? ""
                        Text("\(series.uppercased())\(pos) ›")
                            .font(.caption.weight(.semibold)).tracking(1).foregroundStyle(.white.opacity(0.6))
                    }
                    Text(book.title)
                        .font(.system(size: 30, weight: .bold, design: .serif))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(book.authors.joined(separator: ", ") + " ›")
                        .font(.title3).foregroundStyle(.white.opacity(0.85))
                    Text(DetailView.heroFacts(book).joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 64).padding(.vertical, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LinearGradient(colors: [tint.mix(with: .white, by: 0.12), tint],
                                       startPoint: .top, endPoint: .bottom))
            .environment(\.colorScheme, .dark)
            VStack(alignment: .leading, spacing: 12) {
                Text("Description").font(.system(size: 20, weight: .semibold, design: .serif))
                if let desc = book.description, !desc.isEmpty {
                    Text(renderedDescription(desc)).font(.body).lineSpacing(3).lineLimit(6)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.bg)
        }
    }
}
