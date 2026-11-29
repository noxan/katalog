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
    let was = ReviewItem(bookId: 1, current: "Novel", newAuthors: [], newTitle: nil, newIndex: nil)
    let junk = ReviewSuggestion(key: "junk:novel", kind: .seriesJunk, options: ["Novel"], items: [was])
    let b = book(series: "Novel", index: 2)
    let edit = try #require(junk.edit(for: was, book: b, keep: ""))
    #expect(edit.series == nil && edit.seriesIndex == nil)
    #expect(edit.title == "Dune")
    #expect(junk.edit(for: was, book: book(), keep: "") == nil)
}

@Test func seriesInTitleWithoutNewTitleKeepsTheTitle() throws {
    let suggestion = ReviewSuggestion(key: "title:onepiece", kind: .seriesInTitle,
                                      options: ["One Piece"], items: [item(nil, index: 100)])
    let b = book(title: "One Piece Vol. 100")
    let edit = try #require(suggestion.edit(for: item(nil, index: 100), book: b, keep: "One Piece"))
    #expect(edit.title == "One Piece Vol. 100")
    #expect(edit.series == "One Piece" && edit.seriesIndex == 100)
}

@Test func foundSeriesFillsTheNumberAndKeepsTheSeriesTheBookHas() throws {
    let found = ReviewSuggestion(key: "found:Q1", kind: .seriesFound, options: ["Dune"], items: [item(index: 2)])
    let edit = try #require(found.edit(for: item(index: 2), book: book(), keep: "Dune"))
    #expect(edit.series == "Dune" && edit.seriesIndex == 2)
    let own = ReviewItem(bookId: 1, current: "The Dune", newAuthors: [], newTitle: nil, newIndex: 2)
    let kept = try #require(found.edit(for: own, book: book(series: "The Dune"), keep: "Dune"))
    #expect(kept.series == "The Dune" && kept.seriesIndex == 2)
    #expect(found.edit(for: item(index: 2), book: book(series: "Dune", index: 2), keep: "Dune") == nil)
}

@Test func siblingSetsTheSeriesAndReplacesJunk() throws {
    let sibling = ReviewSuggestion(key: "sibling:x", kind: .seriesSibling, options: ["Dune"], items: [item(index: nil)])
    let edit = try #require(sibling.edit(for: item(index: nil), book: book(), keep: "Dune"))
    #expect(edit.series == "Dune" && edit.seriesIndex == nil)
    let was = ReviewItem(bookId: 1, current: "NOVEL", newAuthors: [], newTitle: nil, newIndex: nil)
    let junk = try #require(sibling.edit(for: was, book: book(series: "NOVEL"), keep: "Dune"))
    #expect(junk.series == "Dune")
    #expect(sibling.edit(for: item(index: nil), book: book(series: "Dune"), keep: "Dune") == nil)
}

@Test func aJunkSeriesNumberIsNotCarriedIntoTheFoundSeries() throws {
    let found = ReviewSuggestion(key: "found:Q1", kind: .seriesFound, options: ["Hyperion Cantos"], items: [item(index: 1)])
    let junk = book(series: "SF Masterworks", index: 23)
    let edit = try #require(found.edit(for: item(index: 1), book: junk, keep: "Hyperion Cantos"))
    #expect(edit.series == "Hyperion Cantos" && edit.seriesIndex == 1)
    let title = ReviewSuggestion(key: "title:x", kind: .seriesInTitle, options: ["Hyperion Cantos"], items: [item("Hyperion", index: nil)])
    let noNumber = try #require(title.edit(for: item("Hyperion", index: nil), book: junk, keep: "Hyperion Cantos"))
    #expect(noNumber.seriesIndex == nil)
}

@Test func junkAndSiblingEditsIgnoreABookThatChanged() {
    let was = ReviewItem(bookId: 1, current: "Novel", newAuthors: [], newTitle: nil, newIndex: nil)
    let junk = ReviewSuggestion(key: "junk:novel", kind: .seriesJunk, options: ["Novel"], items: [was])
    #expect(junk.edit(for: was, book: book(series: "Dune", index: 1), keep: "") == nil)
    let sibling = ReviewSuggestion(key: "sibling:x", kind: .seriesSibling, options: ["Dune"], items: [item()])
    #expect(sibling.edit(for: item(), book: book(series: "Other"), keep: "Dune") == nil)
}

@Test func aStrayNumberWithoutASeriesGivesWayToTheNewOne() throws {
    // Calibre writes 1.0 for books without a series.
    let stray = book(title: "Dune Messiah", series: nil, index: 1)
    let found = ReviewSuggestion(key: "found:Q1", kind: .seriesFound, options: ["Dune"], items: [item(index: 2)])
    #expect(try #require(found.edit(for: item(index: 2), book: stray, keep: "Dune")).seriesIndex == 2)
    let title = ReviewSuggestion(key: "title:x", kind: .seriesInTitle, options: ["Dune"], items: [item("Dune Messiah", index: 2)])
    #expect(try #require(title.edit(for: item("Dune Messiah", index: 2), book: stray, keep: "Dune")).seriesIndex == 2)
    let sibling = ReviewSuggestion(key: "sibling:x", kind: .seriesSibling, options: ["Dune"], items: [item()])
    #expect(try #require(sibling.edit(for: item(), book: stray, keep: "Dune")).seriesIndex == nil)
}

@Test func foundEditIgnoresABookWhoseSeriesChanged() {
    let found = ReviewSuggestion(key: "found:Q1", kind: .seriesFound, options: ["Dune"], items: [item(index: 2)])
    #expect(found.edit(for: item(index: 2), book: book(series: "Other"), keep: "Dune") == nil)
    let own = ReviewItem(bookId: 1, current: "Dune", newAuthors: [], newTitle: nil, newIndex: 2)
    #expect(found.edit(for: own, book: book(series: "Changed"), keep: "Dune") == nil)
}
