import CoreGraphics
import Observation

/// What the player has open beside or over it. Owned by the player for as
/// long as it is on screen, so every panel starts closed each time it
/// opens, and kept whole across size-class changes: a panel open in the
/// inspector column is the same panel in the compact sheet.
@MainActor @Observable
final class PlayerPresentation {
    /// The panel in the trailing inspector, or nil when it is closed.
    var panel: PlayerPanel? {
        didSet { if let panel { shownPanel = panel } }
    }
    /// The Speed or Sleep Timer popover, or nil.
    var popover: PlayerPopover?
    /// What the inspector shows: the open panel, or while it closes the
    /// one it was showing.
    private(set) var shownPanel: PlayerPanel = .chapters

    /// Bound to `.inspector(isPresented:)`. When the width crosses between
    /// regular and compact, SwiftUI closes the column (`false`) and opens
    /// the sheet (`true`), or the other way round; setting `true` brings
    /// back whichever panel was open.
    var isInspectorPresented: Bool {
        get { panel != nil }
        set {
            if newValue {
                if panel == nil { panel = shownPanel }
            } else {
                panel = nil
            }
        }
    }

    init() {}

    /// Opens a panel, closes it when it is the one open, or switches the
    /// open column to it.
    func toggle(_ panel: PlayerPanel) {
        self.panel = self.panel == panel ? nil : panel
    }

    func toggle(_ popover: PlayerPopover) {
        self.popover = self.popover == popover ? nil : popover
    }

    /// For Player Lock: nothing stays open over a locked player.
    func closeAll() {
        panel = nil
        popover = nil
    }
}

/// The lists shown in the player's trailing inspector.
enum PlayerPanel: String, Identifiable {
    case chapters, bookmarks, history

    var id: String { rawValue }
}

/// The two player controls that open as popovers anchored to their own
/// buttons: arrow popovers in regular width, sheets in compact width.
enum PlayerPopover: String, Identifiable {
    case speed, sleep

    var id: String { rawValue }

    /// The popover's frame in regular width, where iPadOS keeps an arrow
    /// popover even in a short freeform window, so its height is clamped
    /// to fit; nil in compact width, where it adapts to a sheet that sizes
    /// itself. 420pt keeps all six speed presets on one line.
    func size(isRegular: Bool, windowHeight: CGFloat) -> CGSize? {
        guard isRegular else { return nil }
        let room = windowHeight - 64
        switch self {
        case .speed: return CGSize(width: 420, height: min(370, max(260, room)))
        case .sleep: return CGSize(width: 420, height: min(440, max(280, room)))
        }
    }
}
