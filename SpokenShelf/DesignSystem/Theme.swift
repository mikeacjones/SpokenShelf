import SwiftUI
import UIKit

/// One sRGB colour of a theme, kept as a number so palettes are data and
/// their contrast can be unit tested.
struct ThemeColor: Equatable, Sendable {
    let hex: UInt32

    init(_ hex: UInt32) { self.hex = hex }

    var red: Double { Double((hex >> 16) & 0xFF) / 255 }
    var green: Double { Double((hex >> 8) & 0xFF) / 255 }
    var blue: Double { Double(hex & 0xFF) / 255 }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

    #if DEBUG
    /// WCAG relative luminance.
    var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio, 1...21.
    func contrast(with other: ThemeColor) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
    #endif
}

/// A colour theme: five colours from a published open-source palette.
/// `nil` wherever a `Theme?` appears means the system look (semantic
/// colours and the asset catalogue accent).
struct Theme: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let isDark: Bool
    /// The screen.
    let background: ThemeColor
    /// Grouped rows, cards and cover placeholders.
    let surface: ThemeColor
    let text: ThemeColor
    /// Secondary text.
    let muted: ThemeColor
    /// Tint: buttons, progress, selection.
    let accent: ThemeColor

    /// Text on a filled accent button. Dark themes have bright accents,
    /// where white is unreadable, so they use the background colour.
    var onAccent: ThemeColor { isDark ? background : ThemeColor(0xFFFFFF) }

    /// The id stored for "no theme".
    static let systemID = "system"

    /// Where a palette's own comment colour was too faint for secondary
    /// text, `muted` is a darker or lighter neighbour from the same palette.
    static let light: [Theme] = [
        Theme(id: "solarizedLight", name: "Solarized Light", isDark: false,
              background: .init(0xFDF6E3), surface: .init(0xEEE8D5), text: .init(0x073642), muted: .init(0x586E75), accent: .init(0x268BD2)),
        Theme(id: "githubLight", name: "GitHub Light", isDark: false,
              background: .init(0xFFFFFF), surface: .init(0xF6F8FA), text: .init(0x1F2328), muted: .init(0x59636E), accent: .init(0x0969DA)),
        Theme(id: "oneLight", name: "One Light", isDark: false,
              background: .init(0xFAFAFA), surface: .init(0xEAEAEB), text: .init(0x383A42), muted: .init(0x696C77), accent: .init(0x4078F2)),
        Theme(id: "gruvboxLight", name: "Gruvbox Light", isDark: false,
              background: .init(0xFBF1C7), surface: .init(0xEBDBB2), text: .init(0x3C3836), muted: .init(0x665C54), accent: .init(0xAF3A03)),
        Theme(id: "catppuccinLatte", name: "Catppuccin Latte", isDark: false,
              background: .init(0xEFF1F5), surface: .init(0xDCE0E8), text: .init(0x4C4F69), muted: .init(0x5C5F77), accent: .init(0x8839EF)),
        Theme(id: "tokyoNightLight", name: "Tokyo Night Light", isDark: false,
              background: .init(0xD5D6DB), surface: .init(0xC8C9CF), text: .init(0x343B58), muted: .init(0x565A6E), accent: .init(0x34548A)),
        Theme(id: "rosePineDawn", name: "Rosé Pine Dawn", isDark: false,
              background: .init(0xFAF4ED), surface: .init(0xF2E9E1), text: .init(0x575279), muted: .init(0x6E6A86), accent: .init(0x286983)),
        Theme(id: "everforestLight", name: "Everforest Light", isDark: false,
              background: .init(0xFDF6E3), surface: .init(0xEFEBD4), text: .init(0x5C6A72), muted: .init(0x64736D), accent: .init(0x3A94C5)),
        Theme(id: "lightOwl", name: "Light Owl", isDark: false,
              background: .init(0xFBFBFB), surface: .init(0xF0F0F0), text: .init(0x403F53), muted: .init(0x637777), accent: .init(0x4876D6)),
        Theme(id: "nordLight", name: "Nord Light", isDark: false,
              background: .init(0xECEFF4), surface: .init(0xE5E9F0), text: .init(0x2E3440), muted: .init(0x4C566A), accent: .init(0x5E81AC)),
        Theme(id: "flexokiLight", name: "Flexoki Light", isDark: false,
              background: .init(0xFFFCF0), surface: .init(0xF2F0E5), text: .init(0x100F0F), muted: .init(0x6F6E69), accent: .init(0x205EA6)),
        Theme(id: "kanagawaLotus", name: "Kanagawa Lotus", isDark: false,
              background: .init(0xF2ECBC), surface: .init(0xE7DBA0), text: .init(0x43436C), muted: .init(0x545464), accent: .init(0x4D699B)),
        Theme(id: "selenizedLight", name: "Selenized Light", isDark: false,
              background: .init(0xFBF3DB), surface: .init(0xECE3CC), text: .init(0x3A4D53), muted: .init(0x53676D), accent: .init(0x0072D4)),
        Theme(id: "melangeLight", name: "Melange Light", isDark: false,
              background: .init(0xF1F1F1), surface: .init(0xE9E1DB), text: .init(0x54433A), muted: .init(0x7D6658), accent: .init(0xBC5C00)),
        Theme(id: "dayfox", name: "Dayfox", isDark: false,
              background: .init(0xF6F2EE), surface: .init(0xE4DCD4), text: .init(0x3D2B5A), muted: .init(0x643F61), accent: .init(0x2848A9)),
    ]

    static let dark: [Theme] = [
        Theme(id: "dracula", name: "Dracula", isDark: true,
              background: .init(0x282A36), surface: .init(0x44475A), text: .init(0xF8F8F2), muted: .init(0xB4B9D4), accent: .init(0xBD93F9)),
        Theme(id: "tokyoNight", name: "Tokyo Night", isDark: true,
              background: .init(0x1A1B26), surface: .init(0x24283B), text: .init(0xC0CAF5), muted: .init(0x9AA5CE), accent: .init(0x7AA2F7)),
        Theme(id: "monokai", name: "Monokai", isDark: true,
              background: .init(0x272822), surface: .init(0x3E3D32), text: .init(0xF8F8F2), muted: .init(0xB3B09E), accent: .init(0xA6E22E)),
        Theme(id: "oneDark", name: "One Dark", isDark: true,
              background: .init(0x282C34), surface: .init(0x353B45), text: .init(0xABB2BF), muted: .init(0x9198A5), accent: .init(0x61AFEF)),
        Theme(id: "nord", name: "Nord", isDark: true,
              background: .init(0x2E3440), surface: .init(0x3B4252), text: .init(0xECEFF4), muted: .init(0xAEB7C8), accent: .init(0x88C0D0)),
        Theme(id: "gruvboxDark", name: "Gruvbox Dark", isDark: true,
              background: .init(0x282828), surface: .init(0x3C3836), text: .init(0xEBDBB2), muted: .init(0xA89984), accent: .init(0xFE8019)),
        Theme(id: "solarizedDark", name: "Solarized Dark", isDark: true,
              background: .init(0x002B36), surface: .init(0x073642), text: .init(0x93A1A1), muted: .init(0x839496), accent: .init(0x2AA198)),
        Theme(id: "catppuccinMocha", name: "Catppuccin Mocha", isDark: true,
              background: .init(0x1E1E2E), surface: .init(0x313244), text: .init(0xCDD6F4), muted: .init(0xA6ADC8), accent: .init(0xCBA6F7)),
        Theme(id: "nightOwl", name: "Night Owl", isDark: true,
              background: .init(0x011627), surface: .init(0x0B2942), text: .init(0xD6DEEB), muted: .init(0x7F9BB3), accent: .init(0x82AAFF)),
        Theme(id: "rosePine", name: "Rosé Pine", isDark: true,
              background: .init(0x191724), surface: .init(0x26233A), text: .init(0xE0DEF4), muted: .init(0x908CAA), accent: .init(0xEBBCBA)),
        Theme(id: "githubDark", name: "GitHub Dark", isDark: true,
              background: .init(0x0D1117), surface: .init(0x161B22), text: .init(0xC9D1D9), muted: .init(0x8B949E), accent: .init(0x58A6FF)),
        Theme(id: "everforestDark", name: "Everforest Dark", isDark: true,
              background: .init(0x2D353B), surface: .init(0x3D484D), text: .init(0xD3C6AA), muted: .init(0x9DA9A0), accent: .init(0xA7C080)),
        Theme(id: "flexokiDark", name: "Flexoki Dark", isDark: true,
              background: .init(0x100F0F), surface: .init(0x1C1B1A), text: .init(0xCECDC3), muted: .init(0x878580), accent: .init(0x3AA99F)),
        Theme(id: "kanagawa", name: "Kanagawa", isDark: true,
              background: .init(0x1F1F28), surface: .init(0x2A2A37), text: .init(0xDCD7BA), muted: .init(0xC8C093), accent: .init(0x7E9CD8)),
        Theme(id: "melangeDark", name: "Melange Dark", isDark: true,
              background: .init(0x292522), surface: .init(0x34302C), text: .init(0xECE1D7), muted: .init(0xC1A78E), accent: .init(0xEBC06D)),
    ]

    /// The theme with this id for the given appearance; `nil` for the
    /// system look and for an id that no longer exists.
    static func named(_ id: String, dark: Bool) -> Theme? {
        (dark ? Theme.dark : Theme.light).first { $0.id == id }
    }
}

/// Whether the app follows the device's light/dark setting or forces one.
enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }

    /// Applied on the windows rather than with `preferredColorScheme`,
    /// which does not return to "follow the system" for a sheet that is
    /// already open (Settings is one).
    @MainActor
    func applyToWindows() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.overrideUserInterfaceStyle != interfaceStyle {
                window.overrideUserInterfaceStyle = interfaceStyle
            }
        }
    }
}

/// The typeface for text set in the text styles: the system font in one
/// of its four designs, or a bundled family (see Resources/Fonts). Every
/// choice keeps Dynamic Type and weights.
enum FontChoice: String, CaseIterable, Identifiable, Sendable {
    case standard, rounded, serif, monospaced, literata, atkinson, manrope, jetBrainsMono, iosevkaTerm
    var id: String { rawValue }
    var label: String {
        switch self {
        case .standard: "Standard"
        case .rounded: "Rounded"
        case .serif: "Serif"
        case .monospaced: "Mono"
        case .literata: "Literata"
        case .atkinson: "Atkinson"
        case .manrope: "Manrope"
        case .jetBrainsMono: "JetBrains Mono"
        case .iosevkaTerm: "Iosevka Term"
        }
    }

    /// The system font's design; the default for a bundled family, which
    /// replaces the system font instead.
    var design: Font.Design {
        switch self {
        case .standard, .literata, .atkinson, .manrope, .jetBrainsMono, .iosevkaTerm: .default
        case .rounded: .rounded
        case .serif: .serif
        case .monospaced: .monospaced
        }
    }

    /// The bundled family's name, as its font files declare it.
    var family: String? {
        switch self {
        case .literata: "Literata"
        case .atkinson: "Atkinson Hyperlegible Next"
        case .manrope: "Manrope"
        case .jetBrainsMono: "JetBrains Mono"
        case .iosevkaTerm: "Iosevka Term"
        case .standard, .rounded, .serif, .monospaced: nil
        }
    }

    /// The PostScript name of the bundled regular face.
    var regularFaceName: String? {
        switch self {
        case .literata: "Literata-Regular"
        case .atkinson: "AtkinsonHyperlegibleNext-Regular"
        case .manrope: "Manrope-Regular"
        case .jetBrainsMono: "JetBrainsMono-Regular"
        case .iosevkaTerm: "Iosevka-Term"
        case .standard, .rounded, .serif, .monospaced: nil
        }
    }

    /// Whether this choice is fetched on demand via Apple On-Demand Resources.
    var isDownloadable: Bool { family != nil }

    /// The Apple On-Demand Resources tag for this family, or nil for system designs.
    var odrTag: String? { isDownloadable ? "font-\(rawValue)" : nil }

    /// The `.fontpack` resource name inside the ODR tag, or nil for system designs.
    var packResourceName: String? { isDownloadable ? rawValue : nil }

    /// The unpacked TTF file names for this family, regular through bold.
    var fontFileNames: [String] {
        switch self {
        case .literata:
            ["Literata-Regular.ttf", "Literata-Medium.ttf", "Literata-SemiBold.ttf", "Literata-Bold.ttf"]
        case .atkinson:
            ["AtkinsonHyperlegibleNext-Regular.ttf", "AtkinsonHyperlegibleNext-Medium.ttf",
             "AtkinsonHyperlegibleNext-SemiBold.ttf", "AtkinsonHyperlegibleNext-Bold.ttf"]
        case .manrope:
            ["Manrope-Regular.ttf", "Manrope-Medium.ttf", "Manrope-SemiBold.ttf", "Manrope-Bold.ttf"]
        case .jetBrainsMono:
            ["JetBrainsMono-Regular.ttf", "JetBrainsMono-Medium.ttf", "JetBrainsMono-SemiBold.ttf", "JetBrainsMono-Bold.ttf"]
        case .iosevkaTerm:
            ["IosevkaTerm-Regular.ttf", "IosevkaTerm-Medium.ttf", "IosevkaTerm-SemiBold.ttf", "IosevkaTerm-Bold.ttf"]
        case .standard, .rounded, .serif, .monospaced:
            []
        }
    }

    /// Nearest system design shown in previews before an on-demand family is downloaded.
    var fallbackDesign: Font.Design {
        switch self {
        case .literata: .serif
        case .jetBrainsMono, .iosevkaTerm: .monospaced
        case .atkinson, .manrope: .default
        case .standard, .rounded, .serif, .monospaced: design
        }
    }

    #if DEBUG
    /// The PostScript names of the bundled files, regular first.
    var faceNames: [String] {
        switch self {
        case .literata: ["Literata-Regular", "Literata-Medium", "Literata-SemiBold", "Literata-Bold"]
        case .atkinson: ["AtkinsonHyperlegibleNext-Regular", "AtkinsonHyperlegibleNext-Medium",
                         "AtkinsonHyperlegibleNext-SemiBold", "AtkinsonHyperlegibleNext-Bold"]
        case .manrope: ["Manrope-Regular", "Manrope-Medium", "Manrope-SemiBold", "Manrope-Bold"]
        case .jetBrainsMono: ["JetBrainsMono-Regular", "JetBrainsMono-Medium", "JetBrainsMono-SemiBold", "JetBrainsMono-Bold"]
        case .iosevkaTerm: ["Iosevka-Term", "Iosevka-Term-Medium", "Iosevka-Term-Semibold", "Iosevka-Term-Bold"]
        case .standard, .rounded, .serif, .monospaced: []
        }
    }

    /// Whether the bundled family is fixed-width.
    var isMonospaced: Bool { self == .jetBrainsMono || self == .iosevkaTerm }

    /// Whether the bundled family has Greek and Cyrillic as well as
    /// Latin. Atkinson Hyperlegible Next is Latin only; it is here for
    /// its legibility, and other scripts fall back to the system font.
    var coversGreekAndCyrillic: Bool { self != .atkinson }
    #endif

    /// This choice at a fixed size, whatever the app is set to: for the
    /// samples in Settings. Uses the nearest system design until an on-demand
    /// family has been downloaded and registered.
    @MainActor
    func sample(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        if let face = regularFaceName,
           OnDemandFonts.shared.status(for: self) == .installed,
           OnDemandFonts.shared.isRegistered(self) {
            return Font.custom(face, fixedSize: size).weight(weight)
        }
        return .system(size: size, weight: weight, design: fallbackDesign)
    }
}

extension EnvironmentValues {
    /// The active theme; `nil` is the system look.
    @Entry var theme: Theme?
    @Entry var fontChoice: FontChoice = .standard
}

/// Resolves the theme for the current appearance and publishes it. Applied
/// once, at the root.
struct ThemeRoot: ViewModifier {
    let settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .themed()
            .environment(\.theme, settings.theme(dark: colorScheme == .dark))
            .environment(\.fontChoice, settings.fontChoice)
            .onAppear { settings.appearance.applyToWindows() }
            .onChange(of: settings.appearance) { _, mode in mode.applyToWindows() }
    }
}

/// Tint and typeface from the environment's theme. The root applies it;
/// so does the root of every sheet and cover, because styles do not cross
/// a presentation.
///
/// Text colours are not set here: a foreground style on an ancestor also
/// replaces the tint of every button label beneath it. `themedText()` sets
/// them on the components that are text only.
///
/// Every modifier here is applied unconditionally with a system fallback,
/// so switching between a theme and the system look never changes view
/// identity (which would reset the screen the user is choosing it on).
private struct Themed: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.fontChoice) private var fontChoice

    func body(content: Content) -> some View {
        let activeFace = fontChoice.family == nil ? nil : AppFontState.shared.face
        content
            .tint(theme?.accent.color)
            // nil, not .default, for an installed custom family: an explicit
            // design in the environment is applied to every font under it and
            // turns a custom font back into the system one.
            .fontDesign(activeFace == nil ? fontChoice.design : nil)
            // Text with no font of its own (form rows, list rows) takes the
            // environment's; nil leaves the system default in place and
            // subscribes to live on-demand font completion via AppFontState.
            .font(activeFace.map { Font.custom($0, size: 17, relativeTo: .body) })
    }
}

/// The theme's primary and secondary text colours. For containers of text
/// and plain-style buttons only; see `Themed`.
private struct ThemedText: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content.foregroundStyle(theme?.text.color ?? Color.primary, theme?.muted.color ?? Color.secondary)
    }
}

/// The theme's background behind a screen, replacing the system background
/// of scroll views, lists and forms.
private struct ThemedScreen: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(theme == nil ? .automatic : .hidden)
            .background {
                if let theme { theme.background.color.ignoresSafeArea() }
            }
    }
}

/// A raised panel that groups related content: the theme's surface colour
/// (the system's secondary background in the system look), rounded.
private struct Card: ViewModifier {
    let padding: CGFloat
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .fill(theme?.surface.color ?? Color(.secondarySystemBackground))
            }
    }
}

/// An opaque background for a screen that is not a scroll view or list and
/// so has none of its own (the player): the theme's, or the system's.
private struct ThemedOpaqueBackground: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content.background((theme?.background.color ?? Color(.systemBackground)).ignoresSafeArea())
    }
}

/// Row backgrounds for list and form rows.
private struct ThemedRows: ViewModifier {
    enum Kind { case plain, grouped }
    let kind: Kind
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content.listRowBackground(theme.map { kind == .plain ? $0.background.color : $0.surface.color })
    }
}

/// The label of a filled accent button.
private struct OnAccent: ViewModifier {
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content.foregroundStyle(theme?.onAccent.color ?? .white)
    }
}

extension View {
    func themed() -> some View { modifier(Themed()) }
    func themedText() -> some View { modifier(ThemedText()) }
    func themedScreen() -> some View { modifier(ThemedScreen()) }
    /// For rows of a plain list: the screen colour.
    func themedPlainRows() -> some View { modifier(ThemedRows(kind: .plain)) }
    /// For rows of a form or grouped list: the surface colour.
    func themedGroupedRows() -> some View { modifier(ThemedRows(kind: .grouped)) }
    func onAccentLabel() -> some View { modifier(OnAccent()) }
    func card(padding: CGFloat = Spacing.l) -> some View { modifier(Card(padding: padding)) }
    func themedOpaqueBackground() -> some View { modifier(ThemedOpaqueBackground()) }
}

/// `Form` in the theme: the screen colour behind, the surface colour on
/// rows.
struct ThemedForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form { Group(content: content).themedGroupedRows() }
            .themedScreen()
    }
}

/// A grouped `List` in the theme.
struct ThemedList<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        List { Group(content: content).themedGroupedRows() }
            .listStyle(.insetGrouped)
            .themedScreen()
    }
}
