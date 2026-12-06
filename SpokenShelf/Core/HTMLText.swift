import Foundation

enum HTMLText {
    /// Convert a lightweight HTML fragment (the `<p>`, `<br>`, `<em>`, etc.
    /// that AudiobookShelf descriptions contain) to plain text with
    /// paragraph breaks preserved. We don't need a full HTML parser — just
    /// enough to stop raw tags from bleeding into the UI.
    ///
    /// Descriptions come from the server, so this runs in one pass over the
    /// bytes: a regex or repeated replace here goes quadratic on input like
    /// a long run of `<` and can hang the UI for minutes.
    static func plainText(from html: String) -> String {
        let stripped = strippingTags(html)

        // Decode the entities we actually see from ABS.
        var s = stripped
        if s.contains("&") {
            let entities: [(String, String)] = [
                ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"),
                ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"), ("&hellip;", "…"),
                ("&mdash;", "—"), ("&ndash;", "–"), ("&ldquo;", "\u{201C}"), ("&rdquo;", "\u{201D}"),
                ("&lsquo;", "\u{2018}"), ("&rsquo;", "\u{2019}"), ("&amp;", "&"),
            ]
            for (entity, replacement) in entities {
                s = s.replacingOccurrences(of: entity, with: replacement)
            }
        }

        return collapsingBlankLines(s).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes `<...>` tags, turning `</p>` and `<br>` into paragraph
    /// breaks. `<` and `>` are ASCII, so scanning UTF-8 bytes can't split a
    /// character. A `<` with no closing `>` anywhere after it is text.
    private static func strippingTags(_ html: String) -> String {
        let bytes = Array(html.utf8)
        let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">")
        guard bytes.contains(lt) else { return html }

        // nextClose[i] is the index of the first `>` at or after i.
        var nextClose = [Int](repeating: -1, count: bytes.count + 1)
        var i = bytes.count - 1
        while i >= 0 {
            nextClose[i] = bytes[i] == gt ? i : nextClose[i + 1]
            i -= 1
        }

        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        i = 0
        while i < bytes.count {
            let byte = bytes[i]
            // A tag needs at least one character between `<` and `>`.
            if byte == lt, i + 1 < bytes.count, bytes[i + 1] != gt {
                let close = nextClose[i + 1]
                if close > 0 {
                    if isParagraphBreak(bytes[(i + 1)..<close]) {
                        out.append(contentsOf: [10, 10])
                    }
                    i = close + 1
                    continue
                }
            }
            out.append(byte)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// True for the inside of `</p>`, `<br>`, `<br/>` and `<br />`, in any case.
    private static func isParagraphBreak(_ tag: ArraySlice<UInt8>) -> Bool {
        guard tag.count <= 6 else { return false }
        let name = String(decoding: tag, as: UTF8.self).lowercased().filter { $0 != " " }
        return name == "/p" || name == "br" || name == "br/"
    }

    /// Collapses runs of three or more newlines down to a paragraph break.
    private static func collapsingBlankLines(_ text: String) -> String {
        guard text.contains("\n\n\n") else { return text }
        var out = String.UnicodeScalarView()
        var run = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                run += 1
                if run <= 2 { out.append(scalar) }
            } else {
                run = 0
                out.append(scalar)
            }
        }
        return String(out)
    }
}

extension String {
    /// Returns `self` with light HTML tags/entities converted to plain text.
    var htmlStripped: String { HTMLText.plainText(from: self) }
}
