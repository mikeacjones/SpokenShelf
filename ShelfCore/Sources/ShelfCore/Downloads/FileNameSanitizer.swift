import Foundation

/// Reduces server- or file-supplied strings to safe file name pieces.
public enum FileNameSanitizer {
    private static let disallowed = CharacterSet(charactersIn: "/\\:*?\"<>|")
        .union(.controlCharacters)
        .union(.illegalCharacters)
        .union(.newlines)
        // Format characters include the bidi overrides that can disguise an
        // extension ("exe.mp3" shown as "3pm.exe").
        .union(CharacterSet(charactersIn: "\u{200B}"..."\u{200F}"))
        .union(CharacterSet(charactersIn: "\u{202A}"..."\u{202E}"))
        .union(CharacterSet(charactersIn: "\u{2066}"..."\u{2069}"))
        .union(CharacterSet(charactersIn: "\u{FEFF}"))

    /// A readable title with path separators and control characters turned
    /// into spaces, no leading dots, cut to `maxBytes` of UTF-8 on a
    /// character boundary.
    public static func title(_ raw: String, maxBytes: Int) -> String {
        let cleaned = raw.unicodeScalars
            .map { disallowed.contains($0) ? " " : String($0) }
            .joined()
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        var trimmed = Substring(cleaned)
        while let first = trimmed.first, first == "." || first == " " { trimmed = trimmed.dropFirst() }
        var result = ""
        var bytes = 0
        for character in trimmed {
            let size = String(character).utf8.count
            if bytes + size > maxBytes { break }
            result.append(character)
            bytes += size
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// ASCII letters, digits, `-` and `_` only.
    public static func token(_ raw: String, maxLength: Int, fallback: String) -> String {
        let kept = raw.unicodeScalars.filter {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_")
        }
        let token = String(String.UnicodeScalarView(kept.prefix(maxLength)))
        return token.isEmpty ? fallback : token
    }

    /// A lowercase ASCII alphanumeric extension of at most 8 characters, or
    /// nil when nothing usable is left.
    public static func fileExtension(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let kept = raw.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
        let ext = String(String.UnicodeScalarView(kept.prefix(8))).lowercased()
        return ext.isEmpty ? nil : ext
    }

    /// The name a stored file name may resolve to inside the downloads
    /// folder: its last path component, never a traversal, never the
    /// metadata file. Stored names are untrusted because `downloads.json`
    /// lives in a folder the user can edit from the Files app.
    public static func storedName(_ raw: String) -> String {
        let last = (raw as NSString).lastPathComponent
        let cleaned = String(last.unicodeScalars.filter { $0 != "/" && $0 != "\0" }.map(Character.init))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned == "downloads.json" {
            return "invalid-download-name"
        }
        return cleaned
    }
}
