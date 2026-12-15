import SwiftUI

/// Where Book Detail and Series Detail put their content for the width
/// they have. At 760pt and wider in regular width (below the accessibility
/// text sizes) the page splits: a 300pt summary column beside a main column
/// of at least 350pt, inside 1120pt with 24pt margins and a 32pt gutter.
/// On a partly open iPhone Duo the summary takes the left page and the main
/// column the right. Narrower, the page is one column of at most 720pt.
struct DetailColumns: Equatable {
    /// A column's leading edge and width in the page's coordinates.
    struct Column: Equatable {
        var minX: CGFloat
        var width: CGFloat
    }

    static let breakpoint: CGFloat = 760
    static let maxWidth: CGFloat = 1120
    static let singleColumnMaxWidth: CGFloat = 720
    static let leadingWidth: CGFloat = 300
    static let trailingMinimum: CGFloat = 350

    let isRegular: Bool
    let isAccessibilitySize: Bool
    let margin: CGFloat
    /// Meaningful only when `isTwoColumn`.
    let leading: Column
    let trailing: Column
    let isTwoColumn: Bool

    /// - Parameters:
    ///   - fold: the horizontal extent of an active vertical fold across the
    ///     page, in the page's coordinates.
    ///   - hasTrailingRail: true when the system places an 84pt vertical
    ///     control rail along the trailing edge (iPhone Duo inner landscape),
    ///     already providing the outer screen margin beyond `width`.
    init(
        width: CGFloat,
        isRegular: Bool,
        isAccessibilitySize: Bool,
        fold: ClosedRange<CGFloat>? = nil,
        hasTrailingRail: Bool = false
    ) {
        self.isRegular = isRegular
        self.isAccessibilitySize = isAccessibilitySize
        let margin = isRegular ? Spacing.xl : Spacing.l
        self.margin = margin
        let trailingMargin = hasTrailingRail ? Spacing.xs : margin
        let none = Column(minX: 0, width: 0)
        guard isRegular, !isAccessibilitySize, width >= Self.breakpoint else {
            (leading, trailing, isTwoColumn) = (none, none, false)
            return
        }
        if let fold, fold.lowerBound > margin, fold.upperBound < width - trailingMargin {
            // Each column on its own page, clear of the fold.
            let leftPage = fold.lowerBound - Spacing.l - margin
            let leadingWidth = min(Self.leadingWidth, leftPage)
            let trailingMinX = fold.upperBound + Spacing.l
            let trailingWidth = width - trailingMargin - trailingMinX
            guard trailingWidth >= Self.trailingMinimum, leadingWidth > 0 else {
                (leading, trailing, isTwoColumn) = (none, none, false)
                return
            }
            leading = Column(minX: margin + (leftPage - leadingWidth) / 2, width: leadingWidth)
            trailing = Column(minX: trailingMinX, width: trailingWidth)
        } else {
            let page = min(width, Self.maxWidth)
            let leadingMinX = (width - page) / 2 + margin
            leading = Column(minX: leadingMinX, width: Self.leadingWidth)
            let trailingMinX = leadingMinX + Self.leadingWidth + Spacing.xxl
            trailing = Column(minX: trailingMinX, width: page - 2 * margin - Self.leadingWidth - Spacing.xxl)
        }
        isTwoColumn = true
    }

    /// The gap between the columns: the gutter, or the fold and its margins.
    var gutter: CGFloat { trailing.minX - leading.minX - leading.width }

    // MARK: Book Detail

    /// The cover's largest side.
    var heroCover: CGFloat {
        if isTwoColumn { return Self.leadingWidth }
        return isRegular ? 260 : CoverSize.hero
    }

    /// Play and download stop short of a banner across a wide single column.
    var primaryActionsMaxWidth: CGFloat? {
        isRegular && !isTwoColumn && !isAccessibilitySize ? 420 : nil
    }

    /// About's lines before "More".
    var aboutLineLimit: Int { isRegular ? 8 : 4 }

    /// Chapters listed before "Show All".
    var chapterPreview: Int { isTwoColumn ? 15 : 8 }

    /// Genres and tags side by side, when both are there and each half of
    /// the main column has room for chips.
    func pairsLabels(genres: Int, tags: Int) -> Bool {
        isTwoColumn && genres > 0 && tags > 0 && trailing.width >= 520
    }

    /// More in the Series stays smaller than the 300pt cover beside it.
    var seriesShelfCover: CGFloat? {
        isTwoColumn ? min(CoverSize.shelf(in: trailing.width), 160) : nil
    }

    /// True when the whole description is taller than its collapsed lines.
    static func truncates(fullHeight: CGFloat, collapsedHeight: CGFloat) -> Bool {
        fullHeight - collapsedHeight >= 1
    }

    // MARK: Series Detail

    /// A cover's side in the series' fan.
    var coverFanTile: CGFloat {
        if isTwoColumn { return 120 }
        return isRegular ? 116 : 104
    }

    /// Cover size for each `SeriesBookRow` in the series list.
    var seriesRowCover: CGFloat { isRegular ? 80 : 72 }

    /// Maximum progress-bar width for started books in `SeriesBookRow`.
    var seriesRowProgressMaxWidth: CGFloat { isRegular ? 220 : 160 }
}

/// Holding the summary column below the top while the main column scrolls,
/// for as long as the whole summary fits; a taller one scrolls with the
/// page, so nothing in it is ever out of reach.
enum DetailSticky {
    static func pins(leadingHeight: CGFloat, visibleSafeHeight: CGFloat) -> Bool {
        leadingHeight > 0 && leadingHeight <= visibleSafeHeight
    }

    /// How far down to move the column: enough to stay below the top safe
    /// area while scrolling, never past the bottom of the two columns, and
    /// zero whenever the column is taller than the visible window.
    static func offset(
        scrollOffset: CGFloat,
        leadingHeight: CGFloat,
        rowHeight: CGFloat,
        visibleSafeHeight: CGFloat
    ) -> CGFloat {
        guard pins(leadingHeight: leadingHeight, visibleSafeHeight: visibleSafeHeight) else { return 0 }
        let travel = max(0, rowHeight - leadingHeight)
        return min(max(0, scrollOffset), travel)
    }
}

/// The scroll view's visible height below the bars and how far it has been
/// scrolled past the top.
struct DetailViewport: Equatable {
    var scrollOffset: CGFloat = 0
    var visibleSafeHeight: CGFloat = 0
}

/// The detail page's one vertical scroll view, the full width of the
/// window so it scrolls from anywhere. It measures its width and any fold,
/// and gives its content the arrangement and the visible height.
struct DetailScroll<Content: View>: View {
    @ViewBuilder var content: (DetailColumns, DetailViewport) -> Content

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var canvas = DetailCanvas()
    @State private var hasVerticalTrailingBar = false
    @State private var viewport = DetailViewport()

    var body: some View {
        let isRegular = sizeClass == .regular
        let columns = DetailColumns(
            width: canvas.width,
            isRegular: isRegular,
            isAccessibilitySize: typeSize.isAccessibilitySize,
            fold: canvas.fold,
            hasTrailingRail: hasVerticalTrailingBar || canvas.hasTrailingSafeRail
        )
        ScrollView {
            content(columns, viewport)
                .padding(.top, Spacing.l)
                .padding(.bottom, isRegular ? Spacing.xl : Spacing.l)
        }
        .modifier(TrailingBarEdgeObserver(isTrailing: $hasVerticalTrailingBar))
        .onGeometryChange(for: DetailCanvas.self) { proxy in
            let fold = detailFoldDivision(in: proxy)
            let trailingClippedByRail = fold.map { $0.lowerBound - (proxy.size.width - $0.upperBound) >= 2 * Spacing.xl } ?? false
            return DetailCanvas(
                width: proxy.size.width,
                fold: fold,
                hasTrailingSafeRail: proxy.safeAreaInsets.trailing >= Spacing.xl || trailingClippedByRail
            )
        } action: { canvas = $0 }
        .onScrollGeometryChange(for: DetailViewport.self) { geometry in
            let safeHeight = max(0, geometry.containerSize.height - geometry.contentInsets.top
                - geometry.contentInsets.bottom - Spacing.l)
            let scroll = columns.isTwoColumn ? max(0, geometry.contentOffset.y + geometry.contentInsets.top) : 0
            return DetailViewport(scrollOffset: scroll, visibleSafeHeight: safeHeight)
        } action: { _, new in viewport = new }
    }
}

private struct DetailCanvas: Equatable {
    var width: CGFloat = 0
    var fold: ClosedRange<CGFloat>?
    var hasTrailingSafeRail = false
}

private struct TrailingBarEdgeObserver: ViewModifier {
    @Binding var isTrailing: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.background(TrailingBarEdgeProbe(isTrailing: $isTrailing))
        } else {
            content
        }
    }
}

@available(iOS 27.1, *)
private struct TrailingBarEdgeProbe: View {
    @Environment(\.toolbarVerticalEdge) private var edge
    @Binding var isTrailing: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: edge == .trailing, initial: true) { _, next in
                if isTrailing != next { isTrailing = next }
            }
    }
}

/// An active vertical fold across the page (an iPhone Duo held partly open
/// in landscape), in the page's coordinates.
private func detailFoldDivision(in proxy: GeometryProxy) -> ClosedRange<CGFloat>? {
    if #available(iOS 27.1, *) {
        let regions = proxy.reservedRegions(kind: .division)
        guard let fold = regions.first(where: { $0.isActive && $0.frame.height >= $0.frame.width && $0.frame.height > 0 }) else {
            return nil
        }
        return fold.frame.minX...fold.frame.maxX
    }
    return nil
}

/// The two columns at their places in the page. The summary column pins
/// below the top with a real layout offset (so button hit targets and
/// VoiceOver frames move with it) while it fits the visible height.
struct DetailSplit<Leading: View, Trailing: View>: View {
    let columns: DetailColumns
    let viewport: DetailViewport
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    @State private var leadingHeight: CGFloat = 0
    @State private var rowHeight: CGFloat = 0

    var body: some View {
        let offset = DetailSticky.offset(
            scrollOffset: viewport.scrollOffset,
            leadingHeight: leadingHeight,
            rowHeight: rowHeight,
            visibleSafeHeight: viewport.visibleSafeHeight
        )
        HStack(alignment: .top, spacing: columns.gutter) {
            leading
                .frame(width: columns.leading.width, alignment: .topLeading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { leadingHeight = $0 }
                .offset(y: offset)
                .zIndex(1)
            trailing
                .frame(width: columns.trailing.width, alignment: .topLeading)
        }
        .padding(.leading, columns.leading.minX)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
    }
}

extension View {
    /// The single centred column below 760pt or at accessibility sizes.
    func detailSingleColumn(_ columns: DetailColumns) -> some View {
        padding(.horizontal, columns.margin)
            .frame(maxWidth: DetailColumns.singleColumnMaxWidth)
            .frame(maxWidth: .infinity)
    }
}
