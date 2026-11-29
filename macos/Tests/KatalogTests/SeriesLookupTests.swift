import Foundation
import Testing
import KatalogCore
@testable import Katalog

private func book(_ title: String, _ author: String, language: String? = nil, series: String? = nil) -> Book {
    Book(id: 1, title: title, authors: [author], series: series, seriesIndex: nil,
         coverPath: nil, filePath: "", format: "epub", isbn: nil, language: language, publisher: nil,
         description: nil, pageCount: 0, addedAt: "")
}

private func parse(_ works: String, authors: String = wikidataAuthors, series: String = wikidataSeries) -> [WikidataWork] {
    let found = WikidataJSON.entities(Data(works.utf8))
    // The order the search returned them in does not matter to the matcher.
    return WikidataJSON.works(found.keys.sorted().compactMap { found[$0] },
                              authors: WikidataJSON.entities(Data(authors.utf8)),
                              series: WikidataJSON.entities(Data(series.utf8)))
}

private func resolved(_ book: Book, _ works: [WikidataWork]) -> OnlineSeries? {
    guard case .done(let found) = SeriesMatch.resolve(book, title: book.title, works: { _ in works }) else { return nil }
    return found
}

@Test func parsesSearchHitsAndEntities() {
    #expect(WikidataJSON.searchIDs(Data(wikidataSearchGuards.utf8)) == ["Q2078564", "Q116787414"])
    let found = WikidataJSON.entities(Data(wikidataWorks.utf8))
    let soho = found["Q6907535"]
    #expect(soho?.labels["en"] == "Moon Over Soho")
    #expect(soho?.authors == ["Q816409"])
    #expect(soho?.series.first?.qid == "Q30609751" && soho?.series.first?.ordinal == 2)
    // Two series statements, each with its own number.
    #expect(found["Q2078564"]?.series.map(\.ordinal) == [8, 1])
    #expect(WikidataJSON.entities(Data("not json".utf8)).isEmpty)
}

@Test func acceptsAWorkByTitleAndAuthorAndNamesItsSeries() throws {
    let works = parse(wikidataWorks)
    let hit = try #require(resolved(book("Moon Over Soho", "Ben Aaronovitch"), works))
    #expect(!hit.standalone && hit.series.count == 1)
    #expect(hit.series[0].qid == "Q30609751" && hit.series[0].index == 2)
    #expect(hit.series[0].names.first == "Rivers of London")
}

@Test func matchesAnyLanguageAndOrdersTheNamesByLanguage() throws {
    let works = parse(wikidataWorks)
    let hit = try #require(resolved(book("Blood of Elves", "Andrzej Sapkowski", language: "ger"), works))
    #expect(hit.series[0].preferred == ["The Witcher", "Geralt-Saga"])
    // An English book is offered the English name only.
    let english = try #require(resolved(book("Blood of Elves", "Andrzej Sapkowski", language: "en"), works))
    #expect(english.series[0].preferred == ["The Witcher"])
    #expect(hit.series[0].index == 3)
}

@Test func keepsEveryNumberedSeriesOfABook() throws {
    let hit = try #require(resolved(book("Guards! Guards!", "Terry Pratchett"), parse(wikidataWorks)))
    #expect(hit.series.map(\.qid) == ["Q3257270", "Q122929150"])
    #expect(hit.series.map(\.index) == [8, 1])
}

@Test func rejectsAnEpisodeAndAWrongAuthor() {
    let works = parse(wikidataWorks)
    // The podcast episode has the title inside a longer label and no author.
    #expect(resolved(book("Guards! Guards!", "Isaac Asimov"), works) == nil)
    #expect(resolved(book("Moon Over Soho", "Unknown"), works) == nil)
    #expect(resolved(book("Soho", "Ben Aaronovitch"), works) == nil)
}

@Test func aWorkWithoutASeriesMarksTheBookStandalone() throws {
    let works = [WikidataWork(titles: ["Dune"], authors: [["Frank Herbert"]], series: [])]
    let hit = try #require(resolved(book("Dune: Roman", "Frank Herbert"), works))
    #expect(hit.standalone && hit.series.isEmpty)
}

@Test func aSeriesItemIsNotItsFirstNovel() throws {
    // "Foundation series" is the series item itself, not the novel.
    let works = parse(wikidataFoundationWorks, authors: #"{"entities":{"Q34981":{"labels":{"en":{"value":"Isaac Asimov"}}}}}"#,
                      series: #"{"entities":{}}"#)
    #expect(works.count == 5)
    let accepted = works.filter { SeriesMatch.accepts($0, book: book("Foundation", "Isaac Asimov"), title: "Foundation") }
    #expect(accepted.count == 1)
}

@Test func buildsTheTwoSearchesFromTheTitleAndFirstAuthor() {
    let b = book("Guards! \"Guards!\"", "Terry Pratchett")
    // Quotes and backslashes cannot alter the query syntax.
    #expect(SeriesMatch.queries(for: b, title: b.title) == [
        "\"Guards!  Guards!\" haswbstatement:P179",
        "\"Guards!  Guards!\" Pratchett haswbstatement:P50",
    ])
    #expect(SeriesMatch.queries(for: book("Dune", "Unknown"), title: "Dune").isEmpty)
}

@Test func mapsBookLanguagesToWikidataCodes() {
    #expect(SeriesMatch.languageCode("en-GB") == "en")
    #expect(SeriesMatch.languageCode("ger") == "de")
    #expect(SeriesMatch.languageCode("xyz") == nil)
    #expect(SeriesMatch.languageCode(nil) == nil)
}

@Test func offersTheMulLabelAfterEnglishAndTheBookLanguage() {
    // Q8337 has no "en" label: its Latin-script name is under "mul".
    let potter = WikidataSeries(qid: "Q8337", labels: ["mul": "Harry Potter", "ar": "هاري بوتر", "ja": "ハリー・ポッター"],
                                aliases: [], ordinal: 1)
    #expect(SeriesMatch.preferred(potter, language: "en") == ["Harry Potter"])
    #expect(SeriesMatch.names(of: potter, language: nil).first == "Harry Potter")
    let witcher = WikidataSeries(qid: "Q1", labels: ["en": "The Witcher", "de": "Hexer", "mul": "Wiedźmin"], aliases: [], ordinal: nil)
    #expect(SeriesMatch.preferred(witcher, language: "de") == ["The Witcher", "Hexer", "Wiedźmin"])
}

@Test func findsTheFamilyNameInListedAndSuffixedForms() {
    #expect(SeriesMatch.familyName("Anna Smith-Jones") == "Smith-Jones")
    #expect(SeriesMatch.familyName("Tolkien, J.R.R.") == "Tolkien")
    #expect(SeriesMatch.familyName("Martin Luther King Jr.") == "King")
    #expect(SeriesMatch.familyName("Frank Herbert") == "Herbert")
    #expect(SeriesMatch.familyName("Madonna") == "Madonna")
}

@Test func readsAnApiErrorSentWithStatus200() {
    let maxlag = Data(#"{"error":{"code":"maxlag","info":"Waiting for a database server"}}"#.utf8)
    #expect(WikidataJSON.apiError(maxlag) == "Waiting for a database server")
    #expect(WikidataJSON.apiError(Data(#"{"entities":{}}"#.utf8)) == nil)
}
