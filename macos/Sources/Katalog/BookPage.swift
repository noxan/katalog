import SwiftUI
import AppKit
import KatalogCore

/// A book's read-only page: hero (cover, titles, transfer) over description and information.
/// The main card in read mode and both carousel neighbors render this, so they match pixel for pixel.
struct BookPage: View {
    let book: Book
    let tint: Color
    var expanded: Binding<Bool> = .constant(false)   // description shown in full
    var status: Binding<String?> = .constant(nil)
    var filter: (String) -> Void = { _ in }
    var edit: (BookDraft.Field) -> Void = { _ in }
    var reveal: () -> Void = {}
    var setCover: (Data) -> Void = { _ in }

    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var kindle: KindleWatcher
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            hero
            lower
        }
    }

    // MARK: Hero — cover-colored band, always dark-scheme so text stays white

    private var hero: some View {
        #if DEBUG
        _ = DescriptionHTMLCheck.run
        #endif
        return HStack(alignment: .top, spacing: 32) {
            CoverImage(path: book.coverPath, title: book.title,
                       authors: book.authors.joined(separator: ", "), maxPixel: 600)
                .coverFrame(dropTargeted: dropTargeted)
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first, let data = try? Data(contentsOf: url),
                          NSImage(data: data) != nil else { return false }
                    setCover(data)
                    return true
                } isTargeted: { dropTargeted = $0 }
            titles
        }
        .padding(.horizontal, 64)
        .padding(.vertical, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
        .heroBackground(tint)
    }

    private var titles: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let series = book.series, !series.isEmpty {
                let pos = book.seriesIndex.map { " #\(BookDraft.formatIndex($0))" } ?? ""
                // Same link behavior as the authors: underline only on hover.
                FilterLink(text: "\(series.uppercased())\(pos) ›") { filter(series) }
                    .font(.caption.weight(.semibold)).tracking(1)
                    .foregroundStyle(.white.opacity(0.6))
            } else {
                Button { edit(.series) } label: {
                    Text("ADD SERIES…").font(.caption.weight(.semibold)).tracking(1)
                }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.35))
            }
            Text(book.title)
                .font(.system(size: 30, weight: .bold, design: .serif))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 0) {
                ForEach(Array(book.authors.enumerated()), id: \.offset) { i, author in
                    FilterLink(text: author) { filter(author) }
                    if i < book.authors.count - 1 { Text(", ") }
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).padding(.leading, 4)
            }
            .font(.title3).foregroundStyle(.white.opacity(0.85))
            Text(facts.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.white.opacity(0.65))
            transferSection.padding(.top, 16)
            if let message = status.wrappedValue {
                Text(message).font(.caption).foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The at-a-glance line under the authors, Apple Books style: format, length, language, publisher.
    private var facts: [String] {
        var facts = [book.format.uppercased()]
        if book.pageCount > 0 { facts.append("\(book.pageCount) pages") }
        else if book.pageCount < 0 { facts.append("~\(-book.pageCount) pages") }
        if let code = book.language, !code.isEmpty { facts.append(Self.languageName(code)) }
        if let p = book.publisher, !p.isEmpty { facts.append(p) }
        return facts
    }

    /// "de-DE" → "German"; unknown codes stay as they are.
    private static func languageName(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    // MARK: Lower — description and information, follows system appearance

    private var lower: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Description").font(.system(size: 20, weight: .semibold, design: .serif))
            if let desc = book.description, !desc.isEmpty {
                Text(renderedDescription(desc)).font(.body).lineSpacing(3)
                    .lineLimit(expanded.wrappedValue ? nil : 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // ponytail: character count stands in for "is it actually truncated".
                if desc.count > 400 {
                    Button(expanded.wrappedValue ? "Less" : "More") { expanded.wrappedValue.toggle() }
                        .buttonStyle(.plain).foregroundStyle(Theme.accent)
                }
            } else {
                placeholder("Add description…", .description)
            }
            InfoGrid(book: book, reveal: reveal) {
                value(book.language.map(Self.languageName), "language", .language)
            } publisher: {
                value(book.publisher, "publisher", .publisher)
            } isbn: {
                value(book.isbn, "isbn", .isbn)
            } series: {
                if let series = book.series, !series.isEmpty {
                    let pos = book.seriesIndex.map { " #\(BookDraft.formatIndex($0))" } ?? ""
                    FilterLink(text: series + pos) { filter(series) }
                } else {
                    placeholder("Add series…", .series)
                }
            }
            .padding(.top, 20)
        }
        .padding(32)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
    }

    @ViewBuilder private func value(_ text: String?, _ label: String, _ field: BookDraft.Field) -> some View {
        if let text, !text.isEmpty { Text(text) } else { placeholder("Add \(label)…", field) }
    }

    private func placeholder(_ text: String, _ field: BookDraft.Field) -> some View {
        Button(text) { edit(field) }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.subtle.opacity(0.6))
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
                        Button(role: .destructive) { kindle.remove(book, from: dev) } label: {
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
    private func send(to device: Device) {
        do { kindle.send(book, epubPath: try store.transferPath(book), to: device) }
        catch { status.wrappedValue = "Failed: \(error.localizedDescription)" }
    }
}

private let isoParser = ISO8601DateFormatter()
/// The library stores SQLite-style UTC timestamps.
private let sqlParser: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()
private let dateDisplay: DateFormatter = {
    let f = DateFormatter(); f.dateStyle = .medium; return f
}()


/// Label-over-value cells, three per row. The editable cells are supplied by the caller:
/// plain text when reading, inputs when editing.
struct InfoGrid<Language: View, Publisher: View, ISBN: View, Series: View>: View {
    let book: Book
    let reveal: () -> Void
    @ViewBuilder let language: Language
    @ViewBuilder let publisher: Publisher
    @ViewBuilder let isbn: ISBN
    @ViewBuilder let series: Series

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Information").font(.system(size: 20, weight: .semibold, design: .serif))
            VStack(spacing: 0) {
                row {
                    cell("Format", first: true) { Text(book.format.uppercased()) }
                    cell("Pages") { Text(pages) }
                    cell("Added") { Text(added) }
                }
                Divider()
                row {
                    cell("Language", first: true) { language }
                    cell("Publisher") { publisher }
                    cell("ISBN") { isbn }
                }
                Divider()
                row {
                    cell("Series", first: true) { series }
                    cell("File") {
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

    private func row<Content: View>(@ViewBuilder _ cells: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 0) { cells() }.padding(.vertical, 14)
    }

    private func cell<Value: View>(_ label: String, first: Bool = false,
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

    private var pages: String {
        book.pageCount > 0 ? "\(book.pageCount)" : book.pageCount < 0 ? "~\(-book.pageCount)" : "—"
    }

    private var added: String {
        // ponytail: unknown ISO variant → show the raw string rather than hide the row.
        if let d = sqlParser.date(from: book.addedAt) ?? isoParser.date(from: book.addedAt) {
            return dateDisplay.string(from: d)
        }
        return book.addedAt
    }
}

/// Text that reads as a link: pointing hand and underline on hover.
struct FilterLink: View {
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

extension View {
    func capsuleLabel(fill: Color, text: Color) -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 16).padding(.vertical, 7)
            .background(fill, in: Capsule())
    }

    /// The cover's size, corners and shadow; the accent rim shows while an image is dragged over it.
    func coverFrame(dropTargeted: Bool) -> some View {
        frame(width: 200, height: 300)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(dropTargeted ? Theme.accent : .clear, lineWidth: 3))
            .shadow(color: .black.opacity(0.45), radius: 24, y: 14)
    }

    /// Cover-colored band, always dark-scheme so text stays white.
    func heroBackground(_ tint: Color) -> some View { modifier(HeroBackground(tint: tint)) }
}

private struct HeroBackground: ViewModifier {
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background(LinearGradient(colors: [tint.mix(with: .white, by: 0.12), tint],
                                       startPoint: .top, endPoint: .bottom)
                .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: tint))
            // Rubber-band: pulling down past the top shows more hero color, not the dark card fill.
            .background(alignment: .top) {
                tint.mix(with: .white, by: 0.12).frame(height: 2000).offset(y: -2000)
            }
            .environment(\.colorScheme, .dark)
    }
}
