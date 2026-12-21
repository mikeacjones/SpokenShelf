import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// What applying a match would change, and what is sent for it.
final class MatchChangesTests: XCTestCase {
    private func book(title: String = "The Colour of Magic", author: String = "Terry Pratchett", narrator: String? = nil,
                      series: String? = nil, year: String? = nil) -> ShelfCore.LibraryItem {
        var metadata: [String: Any] = ["title": title, "authorName": author]
        if let narrator { metadata["narratorName"] = narrator }
        if let series { metadata["seriesName"] = series }
        if let year { metadata["publishedYear"] = year }
        let json: [String: Any] = ["id": "b", "libraryId": "lib", "mediaType": "book", "addedAt": 0,
                                   "media": ["id": "m", "metadata": metadata, "tags": [String]()]]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// As Audible answers for this book: under two series.
    private var audible: BookMatch {
        BookMatch(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Colin Morgan, Peter Serafinowicz", publisher: "Penguin Audio",
                  publishedYear: "2022", description: "<p>The first Discworld novel.</p>", cover: "https://example.com/cover.jpg", asin: "B09XYZ",
                  genres: ["Science Fiction & Fantasy", "Comedy & Humor"],
                  series: [.init(name: "Discworld", sequence: "1"), .init(name: "Discworld: Rincewind", sequence: "1")], durationMinutes: 478)
    }

    private func turnOff(_ changes: inout MatchChanges, _ id: String) {
        let index = changes.fields.firstIndex { $0.id == id }!
        changes.fields[index].isOn = false
    }

    func test_onlyWhatDiffersIsOffered() {
        let changes = MatchChanges(current: book(narrator: "Colin Morgan, Peter Serafinowicz", year: "2022"), match: audible, mayChangeCover: true)
        let labels = changes.fields.map(\.label)
        XCTAssertFalse(labels.contains("Title"), "the same title is not a change")
        XCTAssertFalse(labels.contains("Author"))
        XCTAssertFalse(labels.contains("Narrator"))
        XCTAssertFalse(labels.contains("Year"))
        XCTAssertTrue(labels.contains("Cover"))
        XCTAssertTrue(labels.contains("Publisher"))
        XCTAssertTrue(labels.contains("Description"))
        XCTAssertTrue(labels.contains("ASIN"))
        XCTAssertEqual(changes.fields.filter { $0.label == "Series" }.map(\.new), ["Discworld #1", "Discworld: Rincewind #1"])
    }

    func test_withoutPermissionToUploadNoCoverIsOffered() {
        let changes = MatchChanges(current: book(), match: audible, mayChangeCover: false)
        XCTAssertFalse(changes.fields.contains { $0.kind == .cover })
        XCTAssertNil(changes.update.url)
    }

    /// The case that prompted it: the provider files the book under
    /// "Discworld" and "Discworld: Rincewind", and the listener wants one.
    func test_aSeriesTurnedOffIsLeftOutAndTheRestAreSent() {
        var changes = MatchChanges(current: book(), match: audible, mayChangeCover: false)
        turnOff(&changes, "series:discworld: rincewind")
        XCTAssertEqual(changes.update.metadata?.series, [.init(name: "Discworld", sequence: "1")])
    }

    /// A book already in the unwanted series: turning that line off
    /// takes it out, since the server replaces the whole list.
    func test_turningOffASeriesTheBookIsInTakesItOut() {
        var changes = MatchChanges(current: book(series: "Discworld: Rincewind #1"), match: audible, mayChangeCover: false)
        XCTAssertEqual(changes.fields.first { $0.id == "series:discworld: rincewind" }?.old, "Discworld: Rincewind #1")
        turnOff(&changes, "series:discworld: rincewind")
        XCTAssertEqual(changes.update.metadata?.series, [.init(name: "Discworld", sequence: "1")])
    }

    /// A series of the listener's own that the match does not name is
    /// kept unless switched off.
    func test_aSeriesTheMatchDoesNotNameIsKeptUnlessTurnedOff() {
        var changes = MatchChanges(current: book(series: "My Favourites #3"), match: audible, mayChangeCover: false)
        XCTAssertEqual(Set(changes.update.metadata?.series?.map(\.name) ?? []), ["Discworld", "Discworld: Rincewind", "My Favourites"])
        XCTAssertEqual(changes.update.metadata?.series?.first { $0.name == "My Favourites" }?.sequence, "3")
        turnOff(&changes, "series:my favourites")
        XCTAssertEqual(Set(changes.update.metadata?.series?.map(\.name) ?? []), ["Discworld", "Discworld: Rincewind"])
    }

    func test_seriesAreNotSentWhenTheyWouldStayAsTheyAre() {
        var same = audible
        same.series = [.init(name: "discworld", sequence: "1")]
        let changes = MatchChanges(current: book(series: "Discworld #1"), match: same, mayChangeCover: false)
        XCTAssertNil(changes.update.metadata?.series, "the same series under the same number")
        var renumbered = audible
        renumbered.series = [.init(name: "Discworld", sequence: "2")]
        let moved = MatchChanges(current: book(series: "Discworld #1"), match: renumbered, mayChangeCover: false)
        XCTAssertEqual(moved.update.metadata?.series, [.init(name: "Discworld", sequence: "2")], "a corrected number is a change")
    }

    func test_onlyTheLinesLeftOnAreSent() throws {
        var changes = MatchChanges(current: book(title: "Colour of Magic"), match: audible, mayChangeCover: true)
        for field in changes.fields where field.label != "Title" { turnOff(&changes, field.id) }
        let update = changes.update
        XCTAssertEqual(update.metadata?.title, "The Colour of Magic")
        XCTAssertNil(update.metadata?.authors)
        XCTAssertNil(update.metadata?.narrators)
        XCTAssertNil(update.url)
        // The book is in no series and every series line is off: the list is not touched.
        XCTAssertNil(update.metadata?.series)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(update)) as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["metadata"])
        XCTAssertEqual(Set((sent["metadata"] as? [String: Any] ?? [:]).keys), ["title"], "nothing else travels")

        turnOff(&changes, "Title")
        XCTAssertTrue(changes.update.isEmpty)
        XCTAssertFalse(changes.changesAnything)
    }

    func test_authorsAndNarratorsAreSentAsLists() {
        var match = audible
        match.author = "Terry Pratchett, Neil Gaiman"
        let update = MatchChanges(current: book(), match: match, mayChangeCover: false).update
        XCTAssertEqual(update.metadata?.authors?.map(\.name), ["Terry Pratchett", "Neil Gaiman"])
        XCTAssertEqual(update.metadata?.narrators, ["Colin Morgan", "Peter Serafinowicz"])
        XCTAssertEqual(update.metadata?.genres, ["Science Fiction & Fantasy", "Comedy & Humor"])
    }

    /// Results as providers send them: a year as a number, a missing
    /// series as null or the text "None" never reaches here as a list,
    /// genres as a list or as one text.
    func test_resultsAreReadHoweverTheProviderWritesThem() throws {
        let json = #"""
        [{"title":"Pride and Prejudice","subtitle":null,"author":"Jane Austen, Lulu Raczka","narrator":"Marisa Abela","publisher":"Audible Originals",
          "publishedYear":2025,"description":"<p>Grab your sisters.</p>","cover":"https://m.media-amazon.com/images/I/91.jpg","asin":"B0FBS2CPR7","isbn":"",
          "genres":["Literature & Fiction","Romance"],"tags":"Classics, Romance","series":null,"language":"English","duration":274,"region":"us","rating":"4.8"},
         {"title":"The Colour of Magic","author":"Terry Pratchett","publishedYear":"2022","duration":"478",
          "series":[{"series":"Discworld","sequence":1},{"series":"Discworld: Rincewind","sequence":"1"},{"series":"","sequence":"9"}]},
         {}]
        """#
        let results = try JSONDecoder().decode([BookMatch].self, from: Data(json.utf8))
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results[0].publishedYear, "2025")
        XCTAssertNil(results[0].subtitle)
        XCTAssertNil(results[0].isbn, "empty is the same as missing")
        XCTAssertEqual(results[0].tags, ["Classics", "Romance"])
        XCTAssertEqual(results[0].series, [])
        XCTAssertEqual(results[0].durationMinutes, 274)
        XCTAssertEqual(results[1].series, [.init(name: "Discworld", sequence: "1"), .init(name: "Discworld: Rincewind", sequence: "1")])
        XCTAssertEqual(results[1].durationMinutes, 478)
        XCTAssertNil(results[2].title)
        XCTAssertNotEqual(results[0].id, results[1].id)
    }

    func test_aNameWithATailIsOnePerson() {
        var match = audible
        match.author = "Martin Luther King, Jr., Coretta Scott King, Henry Louis Gates, PhD"
        let update = MatchChanges(current: book(), match: match, mayChangeCover: false).update
        XCTAssertEqual(update.metadata?.authors?.map(\.name), ["Martin Luther King, Jr.", "Coretta Scott King", "Henry Louis Gates, PhD"])
    }

    func test_whatIsOnlyWrittenDifferentlyIsNotOfferedAsAChange() {
        var match = audible
        match.narrator = "Peter Serafinowicz, colin morgan"
        match.genres = ["Comedy & Humor", "Science Fiction & Fantasy"]
        match.description = "<p>The first   Discworld novel &amp; more.</p>"
        var metadata: [String: Any] = ["title": "The Colour of Magic", "authorName": "Terry Pratchett", "narratorName": "Colin Morgan, Peter Serafinowicz",
                                       "genres": ["Science Fiction & Fantasy", "Comedy & Humor"], "description": "The first Discworld novel & more."]
        metadata["publishedYear"] = "2022"
        let json: [String: Any] = ["id": "b", "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": ["id": "m", "metadata": metadata]]
        let current = try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
        let labels = MatchChanges(current: current, match: match, mayChangeCover: false).fields.map(\.label)
        XCTAssertFalse(labels.contains("Narrator"), "the same narrators in another order")
        XCTAssertFalse(labels.contains("Genres"))
        XCTAssertFalse(labels.contains("Description"), "the same words with their markup")
    }

    func test_aSeriesAResultNamesTwiceIsOneLine() {
        var match = audible
        match.series = [.init(name: "Discworld", sequence: "1"), .init(name: "discworld", sequence: "2")]
        let changes = MatchChanges(current: book(), match: match, mayChangeCover: false)
        XCTAssertEqual(changes.fields.filter { $0.label == "Series" }.count, 1)
        XCTAssertEqual(Set(changes.fields.map(\.id)).count, changes.fields.count, "every line has its own identity")
        XCTAssertEqual(changes.update.metadata?.series, [.init(name: "Discworld", sequence: "1")])
    }

    func test_matchConfidenceDecodesNumbersStringsClampsAndIgnoresInvalidValues() throws {
        let json = #"""
        [
          {"title":"High","matchConfidence":0.946},
          {"title":"StringVal","matchConfidence":"0.72"},
          {"title":"OverOne","matchConfidence":1.4},
          {"title":"Zero","matchConfidence":0},
          {"title":"Negative","matchConfidence":-0.2},
          {"title":"NullVal","matchConfidence":null},
          {"title":"BadString","matchConfidence":"not-a-number"},
          {"title":"Missing"}
        ]
        """#
        let results = try JSONDecoder().decode([BookMatch].self, from: Data(json.utf8))
        XCTAssertEqual(results.count, 8)
        XCTAssertEqual(results[0].matchConfidence ?? -1, 0.946, accuracy: 0.0001)
        XCTAssertEqual(results[0].confidencePercent, 95)
        XCTAssertEqual(results[1].matchConfidence ?? -1, 0.72, accuracy: 0.0001)
        XCTAssertEqual(results[1].confidencePercent, 72)
        XCTAssertEqual(results[2].matchConfidence, 1.0)
        XCTAssertEqual(results[2].confidencePercent, 100)
        XCTAssertEqual(results[3].matchConfidence, 0.0)
        XCTAssertEqual(results[3].confidencePercent, 0)
        XCTAssertNil(results[4].matchConfidence)
        XCTAssertNil(results[4].confidencePercent)
        XCTAssertNil(results[5].matchConfidence)
        XCTAssertNil(results[6].matchConfidence)
        XCTAssertNil(results[7].matchConfidence)
    }

    func test_rankedByConfidenceSortsDescendingPreservingTiesAndUnscoredOrder() {
        let matches = [
            BookMatch(title: "Low", matchConfidence: 0.62),
            BookMatch(title: "Unscored 1"),
            BookMatch(title: "Top 1", matchConfidence: 0.96),
            BookMatch(title: "Top 2", matchConfidence: 0.96),
            BookMatch(title: "Unscored 2"),
            BookMatch(title: "Mid", matchConfidence: 0.85),
        ]
        let ranked = BookMatch.rankedByConfidence(matches)
        XCTAssertEqual(ranked.map(\.title), ["Top 1", "Top 2", "Mid", "Low", "Unscored 1", "Unscored 2"])

        let unscoredOnly = [BookMatch(title: "First"), BookMatch(title: "Second"), BookMatch(title: "Third")]
        XCTAssertEqual(BookMatch.rankedByConfidence(unscoredOnly).map(\.title), ["First", "Second", "Third"])
    }
}
