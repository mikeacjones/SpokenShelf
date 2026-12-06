import ShelfCore
import SwiftUI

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

    /// A Home shelf's cover for the width it scrolls in: two covers and
    /// about a quarter of a third, between the two margins and gaps, so
    /// that on every screen the shelf shows there is more to scroll to.
    static func shelf(in width: CGFloat) -> CGFloat {
        let gaps = 3 * Spacing.l
        return min(max(((width - gaps) / 2.25).rounded(.down), 120), shelf)
    }
    static let gridMinimum: CGFloat = 150
    static let hero: CGFloat = 220
    static let player: CGFloat = 340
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
}

extension EnvironmentValues {
    /// How durations are shown: book time, or time at the playback speed.
    @Entry var listeningTime = ListeningTime.bookTime
}
