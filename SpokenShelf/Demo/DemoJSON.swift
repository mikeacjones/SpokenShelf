import Foundation

/// JSON objects shaped like AudiobookShelf 2.38's responses, built from the
/// demo catalog. Keys follow the real server's, including the ones the app
/// does not decode, so the demo exercises the same decoding paths.
extension DemoCatalog {
    typealias JSON = [String: Any]

    private var folderID: String { "fol-demo-books" }

    func relPath(of book: Book) -> String {
        let author = book.authors.first ?? "Unknown"
        if let series = book.series.first {
            return "\(author)/\(series.name)/\(book.title)"
        }
        return "\(author)/\(book.title)"
    }

    func coverPath(of book: Book) -> String { "/audiobooks/\(relPath(of: book))/cover.jpg" }

    func updatedAt(of book: Book) -> Int64 { book.addedAt.demoMillis + 3_600_000 }

    func seriesName(of book: Book) -> String {
        book.series.map { "\($0.name) #\($0.sequence)" }.joined(separator: ", ")
    }

    private func top(_ book: Book) -> JSON {
        let added = book.addedAt.demoMillis
        return [
            "id": book.id,
            "ino": String(1000 * (index(of: book) + 1)),
            "oldLibraryItemId": NSNull(),
            "libraryId": Self.bookLibraryID,
            "folderId": folderID,
            "path": "/audiobooks/\(relPath(of: book))",
            "relPath": relPath(of: book),
            "isFile": false,
            "mtimeMs": added,
            "ctimeMs": added,
            "birthtimeMs": 0,
            "addedAt": added,
            "updatedAt": updatedAt(of: book),
            "isMissing": false,
            "isInvalid": false,
            "mediaType": "book",
        ]
    }

    private func mediaID(_ book: Book) -> String { "media-\(book.id)" }

    private func counts(_ book: Book) -> JSON {
        let files = files(of: book)
        return [
            "numTracks": files.count,
            "numAudioFiles": files.count,
            "numChapters": chapters(of: book).count,
            "duration": duration(of: book),
            "size": size(of: book),
        ]
    }

    /// The flat metadata of a minified item (`?minified=1` listings, shelves).
    private func minifiedMetadata(_ book: Book) -> JSON {
        [
            "title": book.title,
            "titleIgnorePrefix": Self.ignoringPrefix(book.title),
            "subtitle": book.subtitle ?? NSNull(),
            "authorName": book.authors.joined(separator: ", "),
            "authorNameLF": book.authors.map(Self.lastFirst).joined(separator: ", "),
            "narratorName": book.narrators.joined(separator: ", "),
            "seriesName": seriesName(of: book),
            "genres": book.genres,
            "publishedYear": book.year,
            "publishedDate": NSNull(),
            "publisher": book.publisher,
            "description": book.description,
            "isbn": NSNull(),
            "asin": NSNull(),
            "language": "English",
            "explicit": false,
            "abridged": false,
        ]
    }

    /// The structured metadata of a full item (`GET /api/items/:id`).
    private func fullMetadata(_ book: Book) -> JSON {
        [
            "title": book.title,
            "subtitle": book.subtitle ?? NSNull(),
            "authors": book.authors.map { ["id": Self.authorID($0), "name": $0] },
            "narrators": book.narrators,
            "series": book.series.map { ["id": Self.seriesID($0.name), "name": $0.name, "sequence": $0.sequence] },
            "genres": book.genres,
            "publishedYear": book.year,
            "publishedDate": NSNull(),
            "publisher": book.publisher,
            "description": book.description,
            "isbn": NSNull(),
            "asin": NSNull(),
            "language": "English",
            "explicit": false,
            "abridged": false,
        ]
    }

    /// A library item as listings return it with `minified=1`.
    /// `seriesFor` adds the `series` object that continue-series shelves carry.
    func minifiedItem(_ book: Book, seriesFor seriesName: String? = nil) -> JSON {
        var metadata = minifiedMetadata(book)
        if let seriesName, let ref = book.series.first(where: { $0.name == seriesName }) {
            metadata["series"] = ["id": Self.seriesID(ref.name), "name": ref.name, "sequence": ref.sequence]
        }
        var media: JSON = [
            "id": mediaID(book),
            "metadata": metadata,
            "coverPath": coverPath(of: book),
            "tags": book.tags,
        ]
        media.merge(counts(book)) { _, new in new }
        var item = top(book)
        item["media"] = media
        item["numFiles"] = files(of: book).count + 1
        item["size"] = size(of: book)
        return item
    }

    func audioFileJSON(_ book: Book, _ file: BookFile) -> JSON {
        let added = book.addedAt.demoMillis
        return [
            "index": file.index,
            "ino": file.ino,
            "metadata": fileMetadata(book, name: file.fileName, size: file.size),
            "addedAt": added,
            "updatedAt": added,
            "trackNumFromMeta": file.index,
            "discNumFromMeta": NSNull(),
            "trackNumFromFilename": file.index,
            "discNumFromFilename": NSNull(),
            "manuallyVerified": false,
            "exclude": false,
            "error": NSNull(),
            "format": "QuickTime / MOV",
            "duration": file.source.duration,
            "bitRate": 48000,
            "language": "eng",
            "codec": "aac",
            "timeBase": "1/22050",
            "channels": 1,
            "channelLayout": "mono",
            "chapters": [Any](),
            "embeddedCoverArt": NSNull(),
            "metaTags": [
                "tagAlbum": book.title,
                "tagArtist": book.authors.joined(separator: ", "),
                "tagTitle": file.source.title,
                "tagGenre": book.genres.first ?? "",
                "tagTrack": String(file.index),
            ],
            "mimeType": "audio/mp4",
        ]
    }

    private func fileMetadata(_ book: Book, name: String, size: Int64) -> JSON {
        let added = book.addedAt.demoMillis
        let ext = (name as NSString).pathExtension
        return [
            "filename": name,
            "ext": ".\(ext)",
            "path": "/audiobooks/\(relPath(of: book))/\(name)",
            "relPath": name,
            "size": size,
            "mtimeMs": added,
            "ctimeMs": added,
            "birthtimeMs": 0,
        ]
    }

    func contentPath(_ book: Book, _ file: BookFile) -> String {
        "/api/items/\(book.id)/file/\(file.ino)"
    }

    func trackJSON(_ book: Book, _ file: BookFile) -> JSON {
        var track = audioFileJSON(book, file)
        track["title"] = file.fileName
        track["startOffset"] = file.startOffset
        track["contentUrl"] = contentPath(book, file)
        return track
    }

    func chaptersJSON(_ book: Book) -> [JSON] {
        chapters(of: book).map { ["id": $0.id, "start": $0.start, "end": $0.end, "title": $0.title] }
    }

    /// `GET /api/items/:id`, and with `expanded` the `?expanded=1` form that
    /// adds tracks and the flat metadata fields.
    func fullItem(_ book: Book, expanded: Bool) -> JSON {
        let files = files(of: book)
        var metadata = fullMetadata(book)
        var media: JSON = [
            "id": mediaID(book),
            "libraryItemId": book.id,
            "coverPath": coverPath(of: book),
            "tags": book.tags,
            "audioFiles": files.map { audioFileJSON(book, $0) },
            "chapters": chaptersJSON(book),
            "ebookFile": NSNull(),
        ]
        var item = top(book)
        item["lastScan"] = updatedAt(of: book)
        item["scanVersion"] = Self.serverVersion
        var libraryFiles: [JSON] = files.map {
            ["ino": $0.ino, "metadata": fileMetadata(book, name: $0.fileName, size: $0.size), "isSupplementary": NSNull(),
             "addedAt": book.addedAt.demoMillis, "updatedAt": book.addedAt.demoMillis, "fileType": "audio"]
        }
        libraryFiles.append([
            "ino": String(1000 * (index(of: book) + 1) + 99), "metadata": fileMetadata(book, name: "cover.jpg", size: 0),
            "isSupplementary": NSNull(), "addedAt": book.addedAt.demoMillis, "updatedAt": book.addedAt.demoMillis, "fileType": "image",
        ])
        item["libraryFiles"] = libraryFiles
        if expanded {
            let flat = minifiedMetadata(book)
            for key in ["titleIgnorePrefix", "authorName", "authorNameLF", "narratorName", "seriesName"] {
                metadata[key] = flat[key]
            }
            metadata["descriptionPlain"] = HTMLText.plainText(from: book.description)
            media.merge(counts(book)) { _, new in new }
            media["tracks"] = files.map { trackJSON(book, $0) }
            item["numFiles"] = files.count + 1
            item["size"] = size(of: book)
        }
        media["metadata"] = metadata
        item["media"] = media
        return item
    }

    func libraryJSON(_ library: Library) -> JSON {
        let created = library.createdAt.demoMillis
        let isBook = library.mediaType == "book"
        return [
            "id": library.id,
            "name": library.name,
            "folders": [[
                "id": isBook ? folderID : "fol-demo-podcasts",
                "fullPath": isBook ? "/audiobooks" : "/podcasts",
                "libraryId": library.id,
                "addedAt": created,
            ]],
            "displayOrder": library.displayOrder,
            "icon": library.icon,
            "mediaType": library.mediaType,
            "provider": isBook ? "audible" : "itunes",
            "settings": [
                "coverAspectRatio": 0,
                "disableWatcher": false,
                "skipMatchingMediaWithAsin": false,
                "skipMatchingMediaWithIsbn": false,
                "autoScanCronExpression": NSNull(),
                "audiobooksOnly": false,
                "hideSingleBookSeries": false,
                "onlyShowLaterBooksInContinueSeries": false,
                "metadataPrecedence": ["folderStructure", "audioMetatags", "nfoFile", "txtFiles", "opfFile", "absMetadata"],
                "podcastSearchRegion": "us",
            ] as JSON,
            "lastScan": created,
            "lastScanVersion": Self.serverVersion,
            "createdAt": created,
            "lastUpdate": created,
        ]
    }

    func seriesJSON(name: String, books: [(book: Book, sequence: String)]) -> JSON {
        let added = books.map { $0.book.addedAt.demoMillis }.min() ?? 0
        let updated = books.map { updatedAt(of: $0.book) }.max() ?? 0
        return [
            "id": Self.seriesID(name),
            "name": name,
            "nameIgnorePrefix": Self.ignoringPrefix(name),
            "description": NSNull(),
            "addedAt": added,
            "updatedAt": updated,
            "libraryId": Self.bookLibraryID,
        ]
    }

    func authorJSON(name: String, books: [Book]) -> JSON {
        [
            "id": Self.authorID(name),
            "asin": NSNull(),
            "name": name,
            "description": NSNull(),
            "imagePath": NSNull(),
            "libraryId": Self.bookLibraryID,
            "addedAt": books.map { $0.addedAt.demoMillis }.min() ?? 0,
            "updatedAt": books.map { updatedAt(of: $0) }.max() ?? 0,
            "numBooks": books.count,
            "lastFirst": Self.lastFirst(name),
        ]
    }
}
