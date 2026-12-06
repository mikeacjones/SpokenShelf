import ShelfCore
import SwiftUI
import UIKit

/// One cover at one displayed size: the URL `CoverImage` will ask for at
/// that width, and the pixel size to decode at.
struct CoverRequest: Equatable, Sendable {
    let url: URL
    let maxPixel: CGFloat

    @MainActor
    init?(item: LibraryItem, width: CGFloat, scale: CGFloat) {
        guard let url = CoverURL.url(base: LibraryService.coverURL(for: item), width: width, scale: scale) else { return nil }
        self.init(url: url, maxPixel: width * scale)
    }

    init(url: URL, maxPixel: CGFloat) {
        self.url = url
        self.maxPixel = maxPixel
    }
}

/// Decides which covers to load before they are on screen: what Home shows
/// first and the top of the Library, at the sizes those screens draw them.
/// Without this, a cover already on disk still draws a placeholder for the
/// frames it takes to decode.
@MainActor
enum CoverPreloader {
    /// Covers per Home shelf: the three or so on screen and the next swipe.
    static let perShelf = 6
    /// Books from the top of the Library: about two screens.
    static let libraryCount = 16
    /// Covers loaded past the last visible cell while scrolling.
    static let scrollAhead = 12

    private static let gridWidthKey = "covers.gridCellWidth"

    /// The Library grid's cell width, measured the last time it was drawn.
    /// It depends on the screen and text size, so it is measured, not
    /// computed.
    static func rememberGridCellWidth(_ width: CGFloat, defaults: UserDefaults = .standard) {
        guard abs(defaults.double(forKey: gridWidthKey) - width) > 0.5 else { return }
        defaults.set(Double(width), forKey: gridWidthKey)
    }

    static func gridCellWidth(defaults: UserDefaults = .standard) -> CGFloat? {
        let width = defaults.double(forKey: gridWidthKey)
        return width > 0 ? width : nil
    }

    /// The covers for Home and the top of the Library, most urgent first.
    /// `gridWidth` is nil until the Library grid has been drawn once; the
    /// Library is then left to load as it appears.
    static func requests(shelves: [[LibraryItem]], library: [LibraryItem], libraryIsGrid: Bool,
                         gridWidth: CGFloat?, scale: CGFloat) -> [CoverRequest] {
        var result: [CoverRequest] = []
        for shelf in shelves {
            result += shelf.prefix(perShelf).compactMap { CoverRequest(item: $0, width: CoverSize.shelf, scale: scale) }
        }
        if let width = libraryIsGrid ? gridWidth : CoverSize.row {
            result += library.prefix(libraryCount).compactMap { CoverRequest(item: $0, width: width, scale: scale) }
        }
        return result
    }

    static var screenScale: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first?.screen.scale ?? 3
    }
}
