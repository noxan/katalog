import Testing
import KatalogCore
@testable import Katalog

private func book(title: String = "Dune", series: String? = nil, index: Double? = nil) -> Book {
    Book(id: 1, title: title, authors: ["Frank Herbert"], series: series, seriesIndex: index,
         coverPath: nil, filePath: "", format: "epub", isbn: nil, language: nil, publisher: nil,
         description: nil, pageCount: 0, addedAt: "")
}

private func item(_ title: String? = nil, index: Double? = nil) -> ReviewItem {
    ReviewItem(bookId: 1, current: "", newAuthors: [], newTitle: title, newIndex: index)
}

@Test func junkSeriesClearsSeriesAndIndexWithoutAName() throws {
    let junk = ReviewSuggestion(key: "junk:novel", kind: .seriesJunk, options: ["Novel"], items: [item()])
    let b = book(series: "Novel", index: 2)
    let edit = try #require(junk.edit(for: item(), book: b, keep: ""))
    #expect(edit.series == nil && edit.seriesIndex == nil)
    #expect(edit.title == "Dune")
    #expect(junk.edit(for: item(), book: book(), keep: "") == nil)
}

@Test func seriesInTitleWithoutNewTitleKeepsTheTitle() throws {
    let suggestion = ReviewSuggestion(key: "title:onepiece", kind: .seriesInTitle,
                                      options: ["One Piece"], items: [item(nil, index: 100)])
    let b = book(title: "One Piece Vol. 100")
    let edit = try #require(suggestion.edit(for: item(nil, index: 100), book: b, keep: "One Piece"))
    #expect(edit.title == "One Piece Vol. 100")
    #expect(edit.series == "One Piece" && edit.seriesIndex == 100)
}
