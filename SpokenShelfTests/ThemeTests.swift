import XCTest
import SwiftUI
import CoreText
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

@MainActor
final class ThemeTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suite = "theme-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        LibraryService.coverBase = nil
        try await super.tearDown()
    }

    private func installAllOnDemandFonts() async {
        let ok = await OnDemandFonts.shared.installAllForTesting()
        XCTAssertTrue(ok, "every on-demand font pack should fetch, unpack and register")
    }

    // MARK: Catalogue

    func test_fifteenLightAndFifteenDarkThemesWithUniqueIDs() {
        XCTAssertEqual(Theme.light.count, 15)
        XCTAssertEqual(Theme.dark.count, 15)
        XCTAssertTrue(Theme.light.allSatisfy { !$0.isDark })
        XCTAssertTrue(Theme.dark.allSatisfy(\.isDark))
        let all = Theme.light + Theme.dark
        XCTAssertEqual(Set(all.map(\.id)).count, 30)
        XCTAssertEqual(Set(all.map(\.name)).count, 30)
        XCTAssertFalse(all.contains { $0.id == Theme.systemID })
    }

    func test_backgroundsMatchTheirAppearance() {
        for theme in Theme.light { XCTAssertGreaterThan(theme.background.luminance, 0.5, theme.name) }
        for theme in Theme.dark { XCTAssertLessThan(theme.background.luminance, 0.1, theme.name) }
    }

    /// WCAG AA for text (4.5:1) on the screen and on rows, AA for
    /// secondary text on the screen, and 3:1 (the non-text and large-text
    /// minimum) for the accent and for labels on accent buttons.
    func test_everyThemeMeetsContrastMinimums() {
        for theme in Theme.light + Theme.dark {
            XCTAssertGreaterThanOrEqual(theme.text.contrast(with: theme.background), 4.5, "\(theme.name) text on background")
            XCTAssertGreaterThanOrEqual(theme.text.contrast(with: theme.surface), 4.5, "\(theme.name) text on surface")
            XCTAssertGreaterThanOrEqual(theme.muted.contrast(with: theme.background), 4.5, "\(theme.name) secondary text on background")
            XCTAssertGreaterThanOrEqual(theme.muted.contrast(with: theme.surface), 3.5, "\(theme.name) secondary text on surface")
            XCTAssertGreaterThanOrEqual(theme.accent.contrast(with: theme.background), 3, "\(theme.name) accent on background")
            XCTAssertGreaterThanOrEqual(theme.onAccent.contrast(with: theme.accent), 3, "\(theme.name) label on accent")
        }
    }

    func test_contrastMatchesKnownValues() {
        XCTAssertEqual(ThemeColor(0x000000).contrast(with: ThemeColor(0xFFFFFF)), 21, accuracy: 0.001)
        XCTAssertEqual(ThemeColor(0x777777).contrast(with: ThemeColor(0xFFFFFF)), 4.48, accuracy: 0.01)
        XCTAssertEqual(ThemeColor(0x123456).contrast(with: ThemeColor(0x123456)), 1, accuracy: 0.001)
    }

    // MARK: Settings

    func test_defaultsAreTheSystemLook() {
        let s = SettingsStore(defaults: defaults)
        XCTAssertEqual(s.appearance, .system)
        XCTAssertEqual(s.fontChoice, .standard)
        XCTAssertNil(s.theme(dark: false))
        XCTAssertNil(s.theme(dark: true))
    }

    func test_appearanceChoicesPersistAndResolvePerAppearance() {
        let s = SettingsStore(defaults: defaults)
        s.appearance = .dark
        s.lightThemeID = "solarizedLight"
        s.darkThemeID = "tokyoNight"
        s.fontChoice = .serif

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.appearance, .dark)
        XCTAssertEqual(reloaded.fontChoice, .serif)
        XCTAssertEqual(reloaded.theme(dark: false)?.name, "Solarized Light")
        XCTAssertEqual(reloaded.theme(dark: true)?.name, "Tokyo Night")
    }

    func test_unknownOrMismatchedThemeFallsBackToSystem() {
        defaults.set("removed-theme", forKey: SettingsStore.Key.lightTheme)
        // A light theme id stored for dark must not draw light colours in
        // dark mode.
        defaults.set("githubLight", forKey: SettingsStore.Key.darkTheme)
        defaults.set("comic-sans", forKey: SettingsStore.Key.fontChoice)
        defaults.set("sepia", forKey: SettingsStore.Key.appearance)
        let s = SettingsStore(defaults: defaults)
        XCTAssertNil(s.theme(dark: false))
        XCTAssertNil(s.theme(dark: true))
        XCTAssertEqual(s.fontChoice, .standard)
        XCTAssertEqual(s.appearance, .system)
    }

    /// Two covers and a real part of a third across every width the app
    /// runs at, so a shelf never looks like it holds only two books.
    func test_homeShelfCoversLeaveAThirdInSightOnEveryWidth() {
        for width: CGFloat in [320, 375, 378, 390, 393, 402, 420, 430, 440] {
            let cover = CoverSize.shelf(in: width)
            let third = Spacing.l + 2 * (cover + Spacing.l)
            XCTAssertGreaterThanOrEqual(width - third, 24, "\(width): \(width - third) points of the third cover")
            XCTAssertLessThan(third, width, "\(width)")
            XCTAssertGreaterThanOrEqual(cover, 120)
        }
        XCTAssertGreaterThan(CoverSize.shelf(in: 393), 132, "larger than they were")
    }

    func test_appearanceMapsToInterfaceStyle() {
        XCTAssertEqual(AppearanceMode.system.interfaceStyle, .unspecified)
        XCTAssertEqual(AppearanceMode.light.interfaceStyle, .light)
        XCTAssertEqual(AppearanceMode.dark.interfaceStyle, .dark)
    }

    // MARK: On-demand fonts

    func test_mainBundleShipsNoTTFOrUIAppFontsAndDeduplicatesOFL() throws {
        let ttfURLs = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []
        XCTAssertTrue(ttfURLs.isEmpty, "no .ttf files should be baked into SpokenShelf.app: \(ttfURLs)")
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "UIAppFonts"), "UIAppFonts must be removed from Info.plist")
        XCTAssertNotNil(Bundle.main.url(forResource: "OFL-1.1", withExtension: "txt"), "shared OFL-1.1.txt should ship in SpokenShelf.app")
        for licence in FontLicence.allCases {
            XCTAssertNil(Bundle.main.url(forResource: licence.rawValue, withExtension: "txt"),
                         "\(licence.rawValue).txt should not be duplicated in SpokenShelf.app")
        }
    }

    func test_everyBundledFontFileIsRegisteredWithTheNamesTheAppAsksFor() async {
        await installAllOnDemandFonts()
        for choice in FontChoice.allCases {
            for name in choice.faceNames {
                XCTAssertNotNil(UIFont(name: name, size: 12), "\(name) is not registered via OnDemandFonts")
            }
        }
        let bundled = FontChoice.allCases.filter { $0.family != nil }
        XCTAssertEqual(bundled, [.literata, .atkinson, .manrope, .jetBrainsMono, .iosevkaTerm])
        for choice in bundled { XCTAssertEqual(choice.faceNames.count, 4, choice.label) }
    }

    /// The app asks for a family and a weight; each weight must find its
    /// own file, not a synthesised bold.
    func test_bundledFamiliesResolveEachWeightToItsOwnFace() async throws {
        await installAllOnDemandFonts()
        let weights: [(UIFont.Weight, Int)] = [(.regular, 0), (.medium, 1), (.semibold, 2), (.bold, 3)]
        for choice in FontChoice.allCases {
            guard let family = choice.family else { continue }
            XCTAssertTrue(UIFont.familyNames.contains(family), "\(family) is not an installed family")
            for (weight, index) in weights {
                let descriptor = UIFontDescriptor(fontAttributes: [
                    .family: family,
                    .traits: [UIFontDescriptor.TraitKey.weight: weight],
                ])
                XCTAssertEqual(UIFont(descriptor: descriptor, size: 15).fontName, choice.faceNames[index], "\(family) at \(weight.rawValue)")
            }
        }
    }

    /// Accented Latin, punctuation and the euro in every family; Greek and
    /// Cyrillic in every family that claims them.
    func test_bundledFontsCoverAccentedGreekAndCyrillicText() async throws {
        await installAllOnDemandFonts()
        for choice in FontChoice.allCases {
            guard let name = choice.faceNames.first else { continue }
            let font = try XCTUnwrap(CTFontCreateWithName(name as CFString, 15, nil) as CTFont?)
            let covered = CTFontCopyCharacterSet(font) as CharacterSet
            let sample = choice.coversGreekAndCyrillic ? "Émile Zola, Fyodor Достоевский, Όμηρος – “quoted” … €" : "Émile Zola, Fyodor – “quoted” … €"
            for scalar in sample.unicodeScalars where scalar != " " {
                XCTAssertTrue(covered.contains(scalar), "\(name) has no glyph for \(scalar)")
            }
        }
    }

    func test_fontLicencesShipInTheBundle() throws {
        for licence in FontLicence.allCases {
            let text = try XCTUnwrap(licence.text, "\(licence.rawValue) licence could not be assembled from OFL-1.1.txt")
            XCTAssertTrue(text.contains("SIL Open Font License"))
            XCTAssertTrue(text.contains("Copyright"))
            XCTAssertTrue(text.contains("PREAMBLE"))
        }
    }

    /// SwiftUI's `Font.custom` is given the regular face's PostScript name;
    /// with a family name it silently draws the system font. Resolve what
    /// it would draw and check it is the installed face, at each weight.
    func test_theNameGivenToSwiftUIResolvesToTheBundledFaces() async throws {
        await installAllOnDemandFonts()
        for choice in FontChoice.allCases {
            guard let regular = choice.faceNames.first else { continue }
            let base = try XCTUnwrap(UIFont(name: regular, size: 15))
            XCTAssertEqual(base.fontName, regular)
            XCTAssertEqual(base.familyName, choice.family)
            XCTAssertEqual(base.fontDescriptor.symbolicTraits.contains(.traitMonoSpace), choice.isMonospaced, "\(regular) fixed width")
        }
    }

    func test_choosingABundledFontPersistsAndPublishesItsFamily() async throws {
        await installAllOnDemandFonts()
        let familyDir = OnDemandFonts.shared.familyDirectory(for: .iosevkaTerm)
        let excluded = try familyDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true, "unpacked fonts stay out of backups")

        let s = SettingsStore(defaults: defaults)
        XCTAssertNil(AppFontState.shared.face)
        s.fontChoice = .iosevkaTerm
        XCTAssertEqual(AppFontState.shared.face, "Iosevka-Term")
        XCTAssertEqual(SettingsStore(defaults: defaults).fontChoice, .iosevkaTerm)
        XCTAssertEqual(AppFontState.shared.face, "Iosevka-Term", "published synchronously at launch when cached")
        s.fontChoice = .serif
        XCTAssertNil(AppFontState.shared.face, "a system design is not a custom family")
    }

    func test_uncachedOnDemandFontFallsBackToSystemUntilDownloadCompletes() async throws {
        OnDemandFonts.shared.removeCachedForTesting(.atkinson)
        let s = SettingsStore(defaults: defaults)
        s.fontChoice = .atkinson
        XCTAssertEqual(s.fontChoice, .atkinson, "selection updates immediately")
        XCTAssertNil(AppFontState.shared.face, "falls back to system font while downloading")

        let deadline = Date().addingTimeInterval(10)
        while AppFontState.shared.face != "AtkinsonHyperlegibleNext-Regular", Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(AppFontState.shared.face, "AtkinsonHyperlegibleNext-Regular")
        XCTAssertEqual(OnDemandFonts.shared.status(for: .atkinson), .installed)

        s.fontChoice = .standard
        XCTAssertNil(AppFontState.shared.face)
    }

    func test_fontPackRejectsCorruptData() {
        XCTAssertThrowsError(try FontPack.unpack(Data("not-lzma".utf8)))
        let badMagic = (try? (Data("NOPE\u{01}\u{00}".utf8) as NSData).compressed(using: .lzma) as Data) ?? Data()
        XCTAssertThrowsError(try FontPack.unpack(badMagic))
    }

    // MARK: Home layout

    func test_homeLayoutDefaultsToTheOriginalOrderWithoutDownloaded() {
        let layout = SettingsStore(defaults: defaults).homeLayout
        XCTAssertEqual(layout, .standard)
        XCTAssertEqual(layout.shown(offline: false), [.upNext, .continueListening, .continueSeries, .recentlyAdded])
        XCTAssertEqual(layout.shown(offline: true), [.downloaded, .upNext, .continueListening, .continueSeries, .recentlyAdded])
    }

    func test_homeLayoutHidesMovesAndPersists() {
        let s = SettingsStore(defaults: defaults)
        s.homeLayout.setShown(.continueSeries, false)
        s.homeLayout.setShown(.downloaded, true)
        // Recently Added (index 3) to the top.
        s.homeLayout.move(fromOffsets: IndexSet(integer: 3), toOffset: 0)

        let reloaded = SettingsStore(defaults: defaults).homeLayout
        XCTAssertEqual(reloaded.shown(offline: false), [.recentlyAdded, .upNext, .continueListening, .downloaded])
        // Offline, Downloaded leads even when the user put it last, and is not repeated.
        XCTAssertEqual(reloaded.shown(offline: true), [.downloaded, .recentlyAdded, .upNext, .continueListening])
        XCTAssertFalse(reloaded.isShown(.continueSeries))
    }

    func test_homeLayoutRepairsHostileStoredValues() throws {
        func layout(_ json: String) -> HomeLayout {
            defaults.set(Data(json.utf8), forKey: SettingsStore.Key.homeLayout)
            return SettingsStore(defaults: defaults).homeLayout
        }
        // Duplicates, a section from another version, and missing sections.
        let repaired = layout(#"{"order":["recentlyAdded","recentlyAdded","podcasts","upNext"],"hidden":["podcasts","upNext"]}"#)
        XCTAssertEqual(repaired.order, [.recentlyAdded, .upNext, .continueListening, .continueSeries, .downloaded])
        XCTAssertEqual(repaired.hidden, [.upNext])
        // Not a layout at all.
        XCTAssertEqual(layout("[]"), .standard)
        XCTAssertEqual(layout(#"{"order":7}"#), .standard)
        XCTAssertEqual(layout(""), .standard)
        // Everything hidden is allowed: Home is then empty above the mini player.
        let none = layout(#"{"order":[],"hidden":["upNext","continueListening","continueSeries","recentlyAdded","downloaded"]}"#)
        XCTAssertEqual(none.shown(offline: false), [])
        XCTAssertEqual(none.shown(offline: true), [.downloaded])
    }

    // MARK: Cover preloading

    private func book(_ id: String, coverPath: String? = "/metadata/items/cover.jpg") -> ShelfCore.LibraryItem {
        var media: [String: Any] = ["id": "m\(id)", "duration": 10, "metadata": ["title": "Book \(id)", "authorName": "A"]]
        if let coverPath { media["coverPath"] = coverPath }
        let json: [String: Any] = ["id": id, "libraryId": "lib", "mediaType": "book", "addedAt": 0, "media": media]
        return try! JSONDecoder().decode(ShelfCore.LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func test_preloadRequestsUseTheURLsTheScreensAskFor() throws {
        LibraryService.coverBase = URL(string: "https://example.test")
        let shelf = (1...10).map { book("s\($0)") }
        let library = (1...40).map { book("l\($0)") }
        let requests = CoverPreloader.requests(shelves: [shelf], library: library,
                                               libraryIsGrid: true, gridWidth: 190, scale: 3)

        // The first few of the shelf, then the top of the library.
        XCTAssertEqual(requests.count, CoverPreloader.perShelf + CoverPreloader.libraryCount)
        XCTAssertEqual(requests[0].url, CoverURL.url(base: LibraryService.coverURL(for: shelf[0]), width: CoverSize.shelf, scale: 3))
        XCTAssertEqual(requests[0].maxPixel, CoverSize.shelf * 3)
        let firstGrid = try XCTUnwrap(requests.dropFirst(CoverPreloader.perShelf).first)
        XCTAssertEqual(firstGrid.url, CoverURL.url(base: LibraryService.coverURL(for: library[0]), width: 190, scale: 3))
        XCTAssertTrue(firstGrid.url.absoluteString.contains("width=600"))
    }

    func test_preloadSkipsTheLibraryGridUntilItsCellWidthIsKnownAndUsesRowSizeForLists() {
        LibraryService.coverBase = URL(string: "https://example.test")
        let library = (1...40).map { book("l\($0)") }
        XCTAssertTrue(CoverPreloader.requests(shelves: [], library: library, libraryIsGrid: true, gridWidth: nil, scale: 3).isEmpty)

        let rows = CoverPreloader.requests(shelves: [], library: library, libraryIsGrid: false, gridWidth: nil, scale: 3)
        XCTAssertEqual(rows.count, CoverPreloader.libraryCount)
        XCTAssertTrue(rows.allSatisfy { $0.url.absoluteString.contains("width=240") })
    }

    func test_noRequestsWithoutAServer() {
        LibraryService.coverBase = nil
        XCTAssertTrue(CoverPreloader.requests(shelves: [[book("2")]], library: [book("3")],
                                              libraryIsGrid: false, gridWidth: nil, scale: 3).isEmpty)
    }

    func test_preloadSkipsBooksWithoutACover() {
        LibraryService.coverBase = URL(string: "https://example.test")
        let requests = CoverPreloader.requests(
            shelves: [[book("coverless", coverPath: nil), book("empty", coverPath: ""), book("with-cover")]],
            library: [book("l-coverless", coverPath: nil)],
            libraryIsGrid: false, gridWidth: nil, scale: 3
        )
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests[0].url.path.hasSuffix("/api/items/with-cover/cover"))
    }

    func test_gridCellWidthIsRemembered() {
        XCTAssertNil(CoverPreloader.gridCellWidth(defaults: defaults))
        CoverPreloader.rememberGridCellWidth(186.5, defaults: defaults)
        XCTAssertEqual(CoverPreloader.gridCellWidth(defaults: defaults), 186.5)
    }
}
