import XCTest
@testable import SpokenShelf

final class HTMLTextTests: XCTestCase {
    func test_paragraph_breaks_preserved() {
        let html = "<p>First paragraph.</p> <p>Second paragraph.</p>"
        let plain = html.htmlStripped
        XCTAssertTrue(plain.contains("First paragraph."))
        XCTAssertTrue(plain.contains("Second paragraph."))
        XCTAssertTrue(plain.contains("\n\n"))
        XCTAssertFalse(plain.contains("<p>"))
        XCTAssertFalse(plain.contains("</p>"))
    }

    func test_br_variants_become_newlines() {
        let html = "Line one<br>Line two<br/>Line three<br />Line four"
        let plain = html.htmlStripped
        XCTAssertFalse(plain.contains("<br"))
        XCTAssertTrue(plain.contains("Line one"))
        XCTAssertTrue(plain.contains("Line four"))
    }

    func test_tags_stripped() {
        let html = "<em>italic</em> and <strong>bold</strong> and <a href=\"x\">link</a>"
        XCTAssertEqual(html.htmlStripped, "italic and bold and link")
    }

    func test_entities_decoded() {
        let html = "Tom&rsquo;s &amp; Jerry&hellip;"
        XCTAssertEqual(html.htmlStripped, "Tom\u{2019}s & Jerry…")
    }

    func test_triple_blank_lines_collapsed() {
        let html = "<p>a</p><p></p><p>b</p>"
        let plain = html.htmlStripped
        XCTAssertFalse(plain.contains("\n\n\n"))
    }

    func test_empty_and_whitespace() {
        XCTAssertEqual("".htmlStripped, "")
        XCTAssertEqual("   \n  ".htmlStripped, "")
    }
}
