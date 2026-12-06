import SwiftUI
import Observation

/// The bundled font family in use, for `Font`'s text styles below to read.
/// It is observable, so a view whose body asks for `.subheadline` is
/// redrawn when the family changes, without that view knowing about fonts.
///
/// `SettingsStore` writes it, on the main actor only; it is a plain class
/// because `Font`'s static members are not actor-isolated.
@Observable
final class AppFontState: @unchecked Sendable {
    static let shared = AppFontState()
    /// The PostScript name of a bundled family's regular face, or nil for
    /// the system font. `Font.custom` finds a font by this name, not by its
    /// family name; weights then come from the same family.
    var face: String?
}

/// The system text styles, redeclared so the whole app follows a bundled
/// font: `.font(.subheadline)` anywhere in this module resolves here, not
/// to SwiftUI's member. With no bundled family each returns exactly what
/// SwiftUI's would; with one, the family at the style's default size,
/// scaling with Dynamic Type like the style it stands in for.
///
/// Navigation titles and the tab bar are drawn by UIKit and stay in the
/// system font.
extension Font {
    static func appStyle(_ style: Font.TextStyle, size: CGFloat, weight: Font.Weight? = nil) -> Font {
        guard let face = AppFontState.shared.face else { return .system(style) }
        let font = Font.custom(face, size: size, relativeTo: style)
        return weight.map { font.weight($0) } ?? font
    }

    // Sizes are the styles' sizes at the default text size.
    static var largeTitle: Font { appStyle(.largeTitle, size: 34) }
    static var title: Font { appStyle(.title, size: 28) }
    static var title2: Font { appStyle(.title2, size: 22) }
    static var title3: Font { appStyle(.title3, size: 20) }
    static var headline: Font { appStyle(.headline, size: 17, weight: .semibold) }
    static var body: Font { appStyle(.body, size: 17) }
    static var callout: Font { appStyle(.callout, size: 16) }
    static var subheadline: Font { appStyle(.subheadline, size: 15) }
    static var footnote: Font { appStyle(.footnote, size: 13) }
    static var caption: Font { appStyle(.caption, size: 12) }
    static var caption2: Font { appStyle(.caption2, size: 11) }
}
