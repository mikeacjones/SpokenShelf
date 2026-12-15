import CoreGraphics

/// The player's main-pane geometry, measured on the pane beside any open
/// inspector: whether the cover and the controls stand side by side, and
/// how large each is.
///
/// Two columns need a regular-width pane at least 700pt wide and not much
/// taller than it is wide. That keeps 11-inch and mini iPads in landscape
/// side by side even with the inspector dragged to 420pt, and puts every
/// portrait canvas, iPhone Duo with the inspector open, and short-and-
/// narrow freeform windows in one column.
struct PlayerLayout: Equatable {
    /// The widest the side-by-side stage grows before it centres.
    static let maxStageWidth: CGFloat = 1120
    /// The horizontal margin on each side of the stage.
    static let margin: CGFloat = 24

    let isTwoColumn: Bool
    /// The space between the cover and the controls in two columns.
    let gutter: CGFloat
    let coverSide: CGFloat
    let controlsWidth: CGFloat

    init(isRegular: Bool, pane: CGSize) {
        let width = pane.width
        let height = pane.height
        isTwoColumn = isRegular && width >= 700 && width >= height * 0.80
        gutter = width < 860 ? 24 : 40
        if isTwoColumn {
            let available = min(width, Self.maxStageWidth) - 2 * Self.margin
            let fraction: CGFloat = width < 860 ? 0.40 : 0.44
            let natural = min(width * fraction, height * 0.72, 460)
            coverSide = max(180, min(natural, available - gutter - 330))
            controlsWidth = min(500, max(330, available - coverSide - gutter))
        } else {
            // What is left of the height after the controls, so that the
            // controls stay on screen on short or near-square panes.
            let leftOver = max(height - (isRegular ? 420 : 520), 140)
            coverSide = max(140, min(width - 2 * Self.margin, isRegular ? 440 : 340, leftOver))
            controlsWidth = min(520, max(260, width - 2 * Self.margin))
        }
    }
}

/// The two pages of a partially open iPhone Duo held like a book: the
/// cover centred on the left page, the controls on the right, and nothing
/// on the fold between them.
struct PlayerCreaseLayout: Equatable {
    let leadingPageWidth: CGFloat
    /// The fold and the margins the system asks to keep clear around it.
    let creaseWidth: CGFloat
    let trailingPageWidth: CGFloat
    let coverSide: CGFloat
    let controlsWidth: CGFloat

    /// Nil unless the division runs top to bottom: a crease across the
    /// screen is left to the system.
    ///
    /// - Parameters:
    ///   - division: the fold, in the stage's coordinates.
    ///   - coverSide: the cover's size from `PlayerLayout`, which shrinks
    ///     to fit the left page.
    init?(division: CGRect, leadingMargin: CGFloat, trailingMargin: CGFloat, stage: CGSize, coverSide: CGFloat) {
        guard division.width > 0 || division.height > 0, division.height >= division.width else { return nil }
        let leadingEdge = max(0, division.minX - leadingMargin)
        let trailingEdge = min(stage.width, max(leadingEdge + 28, division.maxX + trailingMargin))
        let margin = PlayerLayout.margin
        leadingPageWidth = max(200, leadingEdge - margin)
        creaseWidth = trailingEdge - leadingEdge
        trailingPageWidth = max(280, stage.width - trailingEdge - margin)
        self.coverSide = min(coverSide, leadingPageWidth - 16, stage.height * 0.72)
        controlsWidth = min(500, max(320, trailingPageWidth - 16))
    }
}
