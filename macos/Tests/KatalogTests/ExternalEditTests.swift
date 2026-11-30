import Foundation
import Testing
import KatalogCore
@testable import Katalog

/// Temp library with the sample epub imported (organized, so a title edit moves the file).
@MainActor
private func makeStore() throws -> (LibraryStore, Book, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let dir = root.appendingPathComponent("books").path
    let library = try Library.open(dbPath: root.appendingPathComponent("db").path, booksDir: dir)
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fixture = repo.appendingPathComponent("core/tests/fixtures/sample.epub")
    let book = try library.import(epubPath: fixture.path, copy: true, organize: true)
    let store = LibraryStore(library: library, booksDir: dir, copyOnImport: true, keepOrganized: true)
    return (store, book, root)
}

private func edit(_ b: Book, title: String? = nil, publisher: String? = nil) -> BookEdit {
    BookEdit(title: title ?? b.title, authors: b.authors, series: b.series, seriesIndex: b.seriesIndex,
             publisher: publisher ?? b.publisher, isbn: b.isbn, language: b.language,
             description: b.description, cover: nil, removeCover: false)
}

@MainActor
@Test func draftSaveKeepsExternalEditsToUntouchedFields() async throws {
    let (store, book, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    let draft = BookDraft(book: book, library: store.books)
    // Another process edits the publisher after the draft opened.
    _ = try await store.update(book, edit(book, publisher: "External Press"))
    draft.title = "Draft Title"
    let saved = try #require(await draft.save(in: store))
    #expect(saved.title == "Draft Title")
    #expect(saved.publisher == "External Press")
}

@MainActor
@Test func removeAfterExternalMoveRemovesTheCurrentFile() async throws {
    let (store, stale, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    // An external title edit re-organizes the file to a new path.
    let moved = try await store.update(stale, edit(stale, title: "Moved Elsewhere"))
    try #require(moved.filePath != stale.filePath)
    #expect(FileManager.default.fileExists(atPath: moved.filePath))
    store.remove(stale)
    for _ in 0..<100 where !store.books.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    #expect(store.books.isEmpty)
    // Gone from the library folder (trashed), not left behind at the new path.
    #expect(!FileManager.default.fileExists(atPath: moved.filePath))
}
