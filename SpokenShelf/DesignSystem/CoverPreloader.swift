import ShelfCore
import SwiftUI
import UIKit
import ShelfPhoneCore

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
    /// Covers per Home shelf on a compact phone: the three or so on screen
    /// and the next swipe.
    nonisolated static let perShelf = 6
    /// Covers per Home section when Home is drawn as a list.
    nonisolated static let perListSection = 8
    /// Covers loaded past the item that just appeared when swiping a Home shelf.
    nonisolated static let shelfScrollAhead = 4
    /// Books from the top of the Library on a two-column phone or list.
    nonisolated static let libraryCount = 16
    /// Covers loaded past the last visible cell while scrolling a list or
    /// two-column grid.
    nonisolated static let scrollAhead = 12

    /// Display geometry and layout settings used to pick cover widths and
    /// preloading budgets that match what Home and Library actually render.
    struct Canvas: Equatable, Sendable {
        let width: CGFloat
        let isRegular: Bool
        let isAccessibilitySize: Bool
        let homeShowsList: Bool

        var homeIsList: Bool { homeShowsList || isAccessibilitySize }

        /// Cover width Home renders for each book in this canvas.
        var homeCoverWidth: CGFloat {
            homeIsList ? CoverSize.row : CoverSize.shelf(in: width)
        }

        /// Number of covers initially visible on a horizontal Home shelf,
        /// including the trailing peeking cover.
        var visibleOnShelf: Int {
            let cover = CoverSize.shelf(in: width)
            let usable = max(0, width - Spacing.margin(isRegular: isRegular))
            return max(1, Int((usable / (cover + Spacing.l)).rounded(.up)))
        }

        /// Launch/post-sync covers to preload per visible Home section.
        var perShelf: Int {
            if homeIsList { return CoverPreloader.perListSection }
            return min(max(CoverPreloader.perShelf, visibleOnShelf + 3), 10)
        }

        /// Active column count of `BooksCollection`'s adaptive grid.
        var gridColumns: Int {
            CoverSize.gridColumns(
                containerWidth: width,
                isRegular: isRegular,
                isAccessibilitySize: isAccessibilitySize
            )
        }
    }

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

    /// Initial Library preload budget: scaled to active grid columns
    /// (`max(16, columns * 6)`), or 16 in list mode (`columns == nil`).
    static func libraryCount(columns: Int?) -> Int {
        guard let columns else { return libraryCount }
        return max(libraryCount, columns * 6)
    }

    /// Vertical Library scroll-ahead budget: scaled to active grid columns
    /// (`max(12, columns * 3)`), or 12 in list mode (`columns == nil`).
    static func scrollAhead(columns: Int?) -> Int {
        guard let columns else { return scrollAhead }
        return max(scrollAhead, columns * 3)
    }

    /// Up to `count` items following `index` in `items`.
    static func ahead(after index: Int, in items: [LibraryItem], count: Int) -> ArraySlice<LibraryItem> {
        guard count > 0, items.indices.contains(index) else { return [] }
        return items[(index + 1)...].prefix(count)
    }

    /// Up to `count` items following `item` in `items`.
    static func ahead(of item: LibraryItem, in items: [LibraryItem], count: Int) -> ArraySlice<LibraryItem> {
        guard count > 0, let index = items.firstIndex(where: { $0.id == item.id }) else { return [] }
        return ahead(after: index, in: items, count: count)
    }

    /// The covers for Home and the top of the Library, most urgent first.
    /// `gridWidth` is nil until the Library grid has been drawn once; the
    /// Library is then left to load as it appears.
    static func requests(
        shelves: [[LibraryItem]],
        library: [LibraryItem],
        libraryIsGrid: Bool,
        gridWidth: CGFloat?,
        canvas: Canvas? = nil,
        scale: CGFloat
    ) -> [CoverRequest] {
        let shelfLimit = canvas?.perShelf ?? perShelf
        let homeWidth = canvas?.homeCoverWidth ?? CoverSize.shelf
        let libraryLimit = libraryIsGrid ? libraryCount(columns: canvas?.gridColumns) : libraryCount
        var result: [CoverRequest] = []
        for shelf in shelves {
            result += shelf.prefix(shelfLimit).compactMap { CoverRequest(item: $0, width: homeWidth, scale: scale) }
        }
        if let width = libraryIsGrid ? gridWidth : CoverSize.row {
            result += library.prefix(libraryLimit).compactMap { CoverRequest(item: $0, width: width, scale: scale) }
        }
        return result
    }

    static var primaryWindowScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let primaryID = WindowSceneCoordinator.shared.primarySessionID,
           let primary = scenes.first(where: { $0.session.persistentIdentifier == primaryID }) {
            return primary
        }
        return scenes.first { $0.session.role == .windowApplication } ?? scenes.first
    }

    static func currentCanvas(homeShowsList: Bool) -> Canvas {
        guard let scene = primaryWindowScene else {
            return Canvas(width: 393, isRegular: false, isAccessibilitySize: false, homeShowsList: homeShowsList)
        }
        let coordinateWidth = scene.coordinateSpace.bounds.width
        let width = coordinateWidth > 0 ? coordinateWidth : (scene.windows.first?.bounds.width ?? 393)
        let traits = scene.traitCollection
        return Canvas(
            width: width,
            isRegular: traits.horizontalSizeClass == .regular,
            isAccessibilitySize: traits.preferredContentSizeCategory.isAccessibilityCategory,
            homeShowsList: homeShowsList
        )
    }

    static var screenScale: CGFloat {
        if let scale = primaryWindowScene?.traitCollection.displayScale, scale > 0 { return scale }
        return primaryWindowScene?.screen.scale ?? 3
    }
}
