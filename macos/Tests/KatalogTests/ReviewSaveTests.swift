import Foundation
import Testing
import KatalogCore
@testable import Katalog

@MainActor
@Test func applyingTwoCardsPreservesBothChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("books").path
    let library = try Library.open(dbPath: root.appendingPathComponent("db").path, booksDir: dir)
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fixture = repo.appendingPathComponent("core/tests/fixtures/sample.epub")
    let book = try library.import(epubPath: fixture.path, copy: true, organize: false)
    _ = try library.backfillFromFiles()
    let store = LibraryStore(library: library, booksDir: dir, copyOnImport: true, keepOrganized: false)
    // The second card sees a snapshot from before the first save.
    let secondStore = LibraryStore(library: library, booksDir: dir, copyOnImport: true, keepOrganized: false)
    let model = ReviewModel()
    let item = ReviewItem(bookId: book.id, current: try #require(book.authors.first),
                          newAuthors: [], newTitle: nil, newIndex: nil)
    let author = ReviewSuggestion(key: "test-author", kind: .authorSpelling, options: [], items: [item])
    let series = ReviewSuggestion(key: "test-series", kind: .seriesName, options: [], items: [item])
    await model.apply(author, keep: "New author", store: store)
    await model.apply(series, keep: "New series", store: secondStore)
    let updated = try store.book(id: book.id)
    #expect(updated.authors == ["New author"] + book.authors.dropFirst())
    #expect(updated.series == "New series")
}
