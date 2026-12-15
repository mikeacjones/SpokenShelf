import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// The few constants the screens share. Colours are the system's semantic
/// colours plus one accent (Assets: AccentColor, with light and dark
/// variants that pass WCAG AA on the system backgrounds); text uses the
/// system text styles, so everything scales with Dynamic Type.
enum Spacing {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32

    /// Outer screen margin: 24pt in `.regular` width, 16pt in `.compact`.
    static func margin(isRegular: Bool) -> CGFloat {
        isRegular ? xl : l
    }
}

enum Radius {
    static let cover: CGFloat = 8
    static let coverLarge: CGFloat = 14
    static let card: CGFloat = 16
}

enum CoverSize {
    /// Audiobook covers are square.
    static let aspect: CGFloat = 1
    static let row: CGFloat = 56
    /// A Home shelf's cover on the widest iPhone.
    static let shelf: CGFloat = 176
    /// A Home shelf's cover cap on the widest iPad (still inside the 200pt WebP bucket).
    static let shelfMax: CGFloat = 196

    /// A Home shelf's cover for the width it scrolls in: two covers and
    /// about a quarter of a third up to 860pt, then a linear ramp from
    /// 176pt at 860pt to 196pt at >= 1150pt, so every canvas keeps a
    /// trailing cover peeking into view.
    static func shelf(in width: CGFloat) -> CGFloat {
        if width > 860 {
            let progress = min(max((width - 860) / (1150 - 860), 0), 1)
            return (shelf + progress * (shelfMax - shelf)).rounded(.down)
        }
        let gaps = 3 * Spacing.l
        return min(max(((width - gaps) / 2.25).rounded(.down), 120), shelf)
    }

    static let gridMinimum: CGFloat = 150
    static let regularGridMinimum: CGFloat = 160
    static let accessibilityGridMinimum: CGFloat = 260

    static func gridMinimum(isRegular: Bool, isAccessibilitySize: Bool) -> CGFloat {
        if isAccessibilitySize { return accessibilityGridMinimum }
        return isRegular ? regularGridMinimum : gridMinimum
    }

    /// Active column count of `BooksCollection`'s adaptive `LazyVGrid` for a container width.
    static func gridColumns(containerWidth: CGFloat, isRegular: Bool, isAccessibilitySize: Bool) -> Int {
        let available = max(0, containerWidth - 2 * Spacing.margin(isRegular: isRegular))
        let minimum = gridMinimum(isRegular: isRegular, isAccessibilitySize: isAccessibilitySize)
        return max(1, Int(((available + Spacing.l) / (minimum + Spacing.l)).rounded(.down)))
    }

    static let hero: CGFloat = 220
}

enum ReadableListWidth {
    static let defaultMaxWidth: CGFloat = 760
    static let formMaxWidth: CGFloat = 520

    /// Symmetric horizontal scroll-content margin that centers a `maxWidth`
    /// column inside wide `.regular` containers, leaving `.compact` and
    /// narrow `.regular` containers (`<= maxWidth + 48pt`) untouched.
    static func margin(containerWidth: CGFloat, maxWidth: CGFloat = defaultMaxWidth, isRegular: Bool) -> CGFloat? {
        guard isRegular, containerWidth > maxWidth + 2 * Spacing.xl else { return nil }
        return ((containerWidth - maxWidth) / 2).rounded(.down)
    }
}

/// Preferred dimensions for toolbar-anchored popovers in `.regular` width;
/// `nil` in `.compact` width so compact sheet adaptation uses system sizing.
struct PopoverSize: Equatable {
    let minWidth: CGFloat
    let idealWidth: CGFloat
    let minHeight: CGFloat
    let idealHeight: CGFloat
}

private struct ReadableListWidthModifier: ViewModifier {
    let maxWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var containerWidth: CGFloat = 0

    func body(content: Content) -> some View {
        let margin = ReadableListWidth.margin(
            containerWidth: containerWidth,
            maxWidth: maxWidth,
            isRegular: sizeClass == .regular
        )
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                if abs(containerWidth - newWidth) > 0.5 {
                    containerWidth = newWidth
                }
            }
            .contentMargins(.horizontal, margin, for: .scrollContent)
    }
}

enum EmptyStateOffset {
    static let regularMiniPlayerOffset: CGFloat = 48

    /// Bottom optical offset for centered `ContentUnavailableView` empty
    /// states: in `.regular` width (no bottom tab bar), offset only while
    /// the floating MiniPlayer is showing (`hasLoadedItem`); in `.compact`,
    /// keep the screen's compact offset.
    static func bottom(isRegular: Bool, hasLoadedItem: Bool, compact: CGFloat = 0) -> CGFloat {
        isRegular ? (hasLoadedItem ? regularMiniPlayerOffset : 0) : compact
    }
}

private struct EmptyStateBottomOffsetModifier: ViewModifier {
    let compact: CGFloat
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(PlayerEngine.self) private var player: PlayerEngine?

    func body(content: Content) -> some View {
        content.padding(.bottom, EmptyStateOffset.bottom(
            isRegular: sizeClass == .regular,
            hasLoadedItem: player?.loadedItem != nil,
            compact: compact
        ))
    }
}

extension Font {
    /// Computed, not stored: `title3` follows the chosen font.
    static var sectionTitle: Font { Font.title3.weight(.semibold) }
}

extension View {
    /// Large hit target for small icon buttons.
    func hitTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }

    /// Centers scrollable list content inside a readable column on wide
    /// `.regular` canvases while keeping scroll indicators at the outer
    /// window edge and leaving `.compact` / narrow containers untouched.
    func readableListWidth(maxWidth: CGFloat = ReadableListWidth.defaultMaxWidth) -> some View {
        modifier(ReadableListWidthModifier(maxWidth: maxWidth))
    }

    /// Gates the 48pt bottom optical offset on centered empty states in
    /// `.regular` width so it applies only while a book is loaded in the
    /// floating MiniPlayer.
    func emptyStateBottomOffset(compact: CGFloat = 0) -> some View {
        modifier(EmptyStateBottomOffsetModifier(compact: compact))
    }

    /// Applies optional `.regular`-only popover frame bounds while leaving
    /// `.compact` adapted sheets unconstrained.
    func popoverFrame(_ size: PopoverSize?) -> some View {
        frame(
            minWidth: size?.minWidth,
            idealWidth: size?.idealWidth,
            minHeight: size?.minHeight,
            idealHeight: size?.idealHeight
        )
    }

    /// Keeps a sheet's or popover's navigation bar buttons, such as Cancel,
    /// Done, or Apply, in sight while its list scrolls: on iPhone Duo the
    /// system otherwise hides the navigation bar until scrolled back.
    @ViewBuilder func keepsNavigationBar() -> some View {
        if #available(iOS 27, *) {
            toolbarMinimizationBehavior(.never, for: .navigationBar)
        } else {
            self
        }
    }
}

extension EnvironmentValues {
    /// How durations are shown: book time, or time at the playback speed.
    @Entry var listeningTime = ListeningTime.bookTime
}
