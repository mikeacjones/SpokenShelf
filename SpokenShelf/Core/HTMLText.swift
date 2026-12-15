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
        if !html.contains("<"), !html.contains("&"), !html.contains("\n\n\n") {
            return html.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let bytes = Array(html.utf8)
        let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">"), amp = UInt8(ascii: "&"), nl = UInt8(ascii: "\n")
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var nextClose = -1
        var newlines = 0
        func emit(_ byte: UInt8) {
            if byte == nl {
                guard newlines < 2 else { return }
                newlines += 1
            } else {
                newlines = 0
            }
            out.append(byte)
        }

        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            // A tag needs at least one character between `<` and `>`.
            if byte == lt, i + 1 < bytes.count, bytes[i + 1] != gt {
                if nextClose <= i {
                    var j = i + 1
                    while j < bytes.count, bytes[j] != gt { j += 1 }
                    nextClose = j
                }
                if nextClose < bytes.count {
                    if isParagraphBreak(bytes, from: i + 1, to: nextClose) {
                        emit(nl)
                        emit(nl)
                    }
                    i = nextClose + 1
                    continue
                }
            }
            if byte == amp, let (decoded, end) = decodeEntity(bytes, from: i) {
                for b in decoded { emit(b) }
                i = end
                continue
            }
            emit(byte)
            i += 1
        }
        return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True for the inside of `</p>`, `<br>`, `<br/>` and `<br />`, in any case.
    private static func isParagraphBreak(_ bytes: [UInt8], from start: Int, to end: Int) -> Bool {
        guard end - start <= 6 else { return false }
        var packed: UInt32 = 0
        var count = 0
        for idx in start..<end {
            var b = bytes[idx]
            if b == UInt8(ascii: " ") { continue }
            if b >= UInt8(ascii: "A"), b <= UInt8(ascii: "Z") { b |= 0x20 }
            count += 1
            if count > 3 { return false }
            packed = (packed << 8) | UInt32(b)
        }
        return packed == 0x2F70 || packed == 0x6272 || packed == 0x62722F
    }

    private static let entities: [(String, [UInt8])] = [
        ("&nbsp;", [0x20]),
        ("&lt;", [0x3C]),
        ("&gt;", [0x3E]),
        ("&quot;", [0x22]),
        ("&apos;", [0x27]),
        ("&#39;", [0x27]),
        ("&hellip;", [0xE2, 0x80, 0xA6]),
        ("&mdash;", [0xE2, 0x80, 0x94]),
        ("&ndash;", [0xE2, 0x80, 0x93]),
        ("&ldquo;", [0xE2, 0x80, 0x9C]),
        ("&rdquo;", [0xE2, 0x80, 0x9D]),
        ("&lsquo;", [0xE2, 0x80, 0x98]),
        ("&rsquo;", [0xE2, 0x80, 0x99]),
        ("&amp;", [0x26]),
    ]

    private static func decodeEntity(_ bytes: [UInt8], from start: Int) -> ([UInt8], Int)? {
        let limit = min(start + 8, bytes.count)
        guard let semi = bytes[start..<limit].firstIndex(of: UInt8(ascii: ";")) else { return nil }
        let len = semi - start + 1
        for (entity, replacement) in entities where entity.utf8.count == len {
            if bytes[start...semi].elementsEqual(entity.utf8) {
                return (replacement, semi + 1)
            }
        }
        return nil
    }
}

extension String {
    /// Returns `self` with light HTML tags/entities converted to plain text.
    var htmlStripped: String { HTMLText.plainText(from: self) }
}
