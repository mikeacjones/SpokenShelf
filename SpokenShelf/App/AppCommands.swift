import Accessibility
import Observation
import ShelfCore
import SwiftUI
import UIKit
import ShelfPhoneCore

/// Tracks live UIKit text-input first-responder and focus updates so SwiftUI
/// `.commands` reactively disables unmodified `Space` while typing or when
/// keyboard focus owns Space activation.
@MainActor @Observable
final class KeyboardInputMonitor {
    /// Bumped on text-edit / window-key / focus-system notifications so
    /// SwiftUI command views re-evaluate `.disabled(...)`.
    private(set) var revision = 0
    @ObservationIgnored nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UITextField.textDidBeginEditingNotification,
            UITextField.textDidEndEditingNotification,
            UITextView.textDidBeginEditingNotification,
            UITextView.textDidEndEditingNotification,
            UIWindow.didBecomeKeyNotification,
            UIFocusSystem.didUpdateNotification,
        ]
        tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.revision &+= 1
                }
            }
        }
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    /// Foreground-active scene windows inspected for text-input first responder
    /// and active keyboard focus.
    private static func activeWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
    }

    /// True when any window in the foreground-active scene has a first
    /// responder conforming to `UITextInput` (`.searchable`, `TextField`,
    /// `SecureField`, `TextEditor`, alert text fields).
    static func isTextInputActive() -> Bool {
        hasTextInputFirstResponder(in: activeWindows())
    }

    /// Testable seam for inspecting a specific set of windows.
    static func hasTextInputFirstResponder(in windows: [UIWindow]) -> Bool {
        windows.contains { isTextInputResponder($0.firstResponderView) }
    }

    static func isTextInputResponder(_ responder: UIResponder?) -> Bool {
        responder is UITextInput
    }

    /// True when any window in `windows` has an active `UIFocusSystem` focused
    /// item (such as Full Keyboard Access or keyboard focus navigation).
    static func hasActiveFocus(
        in windows: [UIWindow],
        focusedItem: (UIWindow) -> (any UIFocusItem)? = { UIFocusSystem(for: $0)?.focusedItem }
    ) -> Bool {
        windows.contains { focusedItem($0) != nil }
    }

    /// True when iPadOS Full Keyboard Access or an active `UIFocusSystem` item
    /// owns `Space` activation. iOS 27's public SDK does not expose
    /// `UIAccessibility.isFullKeyboardAccessEnabled`, so this combines
    /// `AccessibilityRequest.current?.technology == .fullKeyboardAccess` with
    /// live `UIFocusSystem` focus presence. SwiftUI's `.keyboardShortcut(.space)`
    /// also yields at the responder level (`wantsPriorityOverSystemBehavior == false`).
    static func isFullKeyboardAccessActive() -> Bool {
        isFullKeyboardAccessActive(
            accessibilityTechnology: AccessibilityRequest.current?.technology,
            hasFocusedItem: hasActiveFocus(in: activeWindows())
        )
    }

    /// Testable seam combining the Accessibility technology signal and live
    /// `UIFocusSystem` focused-item presence.
    static func isFullKeyboardAccessActive(
        accessibilityTechnology: AccessibilityTechnology?,
        hasFocusedItem: @autoclosure () -> Bool
    ) -> Bool {
        accessibilityTechnology == .fullKeyboardAccess || hasFocusedItem()
    }
}

extension UIView {
    /// Walks the view hierarchy for the current first responder.
    var firstResponderView: UIView? {
        if isFirstResponder { return self }
        for subview in subviews {
            if let found = subview.firstResponderView { return found }
        }
        return nil
    }
}

/// Enablement, dynamic titles, and actions for SpokenShelf's App, View, and
/// Playback Menu Bar / ⌘-hold HUD commands.
@MainActor
struct AppCommandController {
    let model: AppModel?
    let isTextInputActive: @MainActor () -> Bool
    let isFullKeyboardAccessEnabled: @MainActor () -> Bool

    init(
        model: AppModel?,
        isTextInputActive: @escaping @MainActor () -> Bool = KeyboardInputMonitor.isTextInputActive,
        isFullKeyboardAccessEnabled: @escaping @MainActor () -> Bool = KeyboardInputMonitor.isFullKeyboardAccessActive
    ) {
        self.model = model
        self.isTextInputActive = isTextInputActive
        self.isFullKeyboardAccessEnabled = isFullKeyboardAccessEnabled
    }

    private var signedInModel: AppModel? {
        guard let model, model.isSignedIn else { return nil }
        return model
    }

    /// Modal sheets other than Settings (which block presenting Settings over them).
    private var hasOtherModalSheet: Bool {
        guard let model else { return false }
        return model.isSigningInAgain || model.fixingMatch != nil || model.editingTags != nil || model.addingToList != nil
    }

    // MARK: App Menu

    var canOpenSettings: Bool {
        signedInModel != nil && !hasOtherModalSheet
    }

    func openSettings() {
        guard canOpenSettings, let model = signedInModel else { return }
        model.isPlayerPresented = false
        model.isEditingUpNext = false
        model.isSettingsPresented = true
    }

    // MARK: View Menu

    var canNavigate: Bool {
        signedInModel != nil
    }

    func selectTab(_ tab: AppTab) {
        guard let model = signedInModel else { return }
        model.dismissModals()
        model.selectedTab = tab
    }

    func find() {
        guard let model = signedInModel else { return }
        model.showSearch()
    }

    var canTogglePlayer: Bool {
        guard let model = signedInModel else { return false }
        return model.player.loadedItem != nil
    }

    var playerToggleTitle: String {
        model?.isPlayerPresented == true ? "Hide Player" : "Show Player"
    }

    func togglePlayer() {
        guard canTogglePlayer, let model = signedInModel else { return }
        if model.isPlayerPresented {
            model.isPlayerPresented = false
        } else {
            model.dismissModals()
            model.isPlayerPresented = true
        }
    }

    func showBookmarks() {
        guard let model = signedInModel else { return }
        model.showBookmarks()
    }

    func showDownloads() {
        guard let model = signedInModel else { return }
        model.showDownloads()
    }

    func canToggleInspector(_ panel: PlayerPanel) -> Bool {
        guard let model = signedInModel, model.isPlayerPresented, !model.isPlayerLocked else { return false }
        if panel == .chapters {
            return !model.player.chapters.isEmpty
        }
        return true
    }

    func inspectorToggleTitle(_ panel: PlayerPanel) -> String {
        let isOpen = model?.isPlayerPresented == true && model?.playerPresentation.panel == panel
        switch panel {
        case .chapters: return isOpen ? "Hide Chapters" : "Show Chapters"
        case .bookmarks: return isOpen ? "Hide Bookmarks" : "Show Bookmarks"
        case .history: return isOpen ? "Hide Position History" : "Show Position History"
        }
    }

    func toggleInspector(_ panel: PlayerPanel) {
        guard canToggleInspector(panel), let model = signedInModel else { return }
        model.playerPresentation.toggle(panel)
    }

    // MARK: Playback Menu

    /// Form-entry sheets where unmodified `Space` must never hijack typing or
    /// sheet controls.
    private var hasFormEntrySheet: Bool {
        guard let model else { return false }
        return model.isSettingsPresented || hasOtherModalSheet
    }

    var canTogglePlayback: Bool {
        guard signedInModel != nil, !hasFormEntrySheet else { return false }
        guard !isFullKeyboardAccessEnabled(), !isTextInputActive() else { return false }
        return true
    }

    var playPauseTitle: String {
        model?.player.isPlaying == true ? "Pause" : "Play"
    }

    func togglePlayback() {
        guard canTogglePlayback, let model = signedInModel else { return }
        Task { try? await model.intentTogglePlayback() }
    }

    /// Every Playback command except Play/Pause requires a signed-in user, an
    /// unlocked player, and a loaded book.
    var canControlPlayback: Bool {
        guard let model = signedInModel, !model.isPlayerLocked else { return false }
        return model.player.loadedItem != nil
    }

    var canControlChapters: Bool {
        guard canControlPlayback, let model = signedInModel else { return false }
        return !model.player.chapters.isEmpty
    }

    func skipBack() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.player.skipBackward()
    }

    func skipForward() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.player.skipForward()
    }

    func previousChapter() {
        guard canControlChapters, let model = signedInModel else { return }
        model.player.previousChapter()
    }

    func nextChapter() {
        guard canControlChapters, let model = signedInModel else { return }
        model.player.nextChapter()
    }

    func addBookmark() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.addBookmarkHere()
    }

    func faster() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.player.setRate(model.player.rate + Float(SettingsStore.speedStep))
    }

    func slower() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.player.setRate(model.player.rate - Float(SettingsStore.speedStep))
    }

    func normalSpeed() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.player.setRate(1.0)
    }

    var sleepTimerMinutes: Int {
        model?.settings.sleepTimerMinutes ?? 30
    }

    func startSleepTimer() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.sleepTimer.start(minutes: model.settings.sleepTimerMinutes)
    }

    var canStartEndOfChapterTimer: Bool {
        canControlChapters
    }

    func startEndOfChapterTimer() {
        guard canStartEndOfChapterTimer, let model = signedInModel else { return }
        model.sleepTimer.start(chapters: 1)
    }

    func startEndOfBookTimer() {
        guard canControlPlayback, let model = signedInModel else { return }
        model.sleepTimer.startEndOfBook()
    }

    var canTurnOffSleepTimer: Bool {
        guard canControlPlayback, let model = signedInModel else { return false }
        return model.sleepTimer.isActive
    }

    func turnOffSleepTimer() {
        guard canTurnOffSleepTimer, let model = signedInModel else { return }
        model.sleepTimer.cancel()
    }

    func goToBook() {
        guard canControlPlayback, let model = signedInModel, let id = model.player.loadedItem?.id else { return }
        model.dismissModals()
        model.goToBook(id)
    }

    // MARK: Player-Scoped Keys

    var canEscapePlayer: Bool {
        guard let model = signedInModel, model.isPlayerPresented else { return false }
        return !isTextInputActive()
    }

    var playerEscapeTitle: String {
        guard let presentation = model?.playerPresentation else { return "Close Player" }
        switch presentation.panel {
        case .chapters: return "Close Chapters"
        case .bookmarks: return "Close Bookmarks"
        case .history: return "Close Position History"
        case nil:
            switch presentation.popover {
            case .speed: return "Close Speed"
            case .sleep: return "Close Sleep Timer"
            case nil: return "Close Player"
            }
        }
    }

    func escapePlayer() {
        guard canEscapePlayer, let model = signedInModel else { return }
        Self.handlePlayerEscape(presentation: model.playerPresentation) {
            model.isPlayerPresented = false
        }
    }

    /// Two-step `Esc` inside `PlayerView`: closes an open trailing inspector
    /// (or popover) first, then dismisses the player back to `MiniPlayer`.
    static func handlePlayerEscape(presentation: PlayerPresentation, dismiss: () -> Void) {
        if presentation.panel != nil {
            presentation.panel = nil
            return
        }
        if presentation.popover != nil {
            presentation.popover = nil
            return
        }
        dismiss()
    }

    /// Unmodified `←` / `→` strictly inside `PlayerView` when unlocked, loaded,
    /// and no text field owns focus. Returns true when handled.
    @discardableResult
    func handlePlayerArrow(forward: Bool) -> Bool {
        guard canControlPlayback, !isTextInputActive(), let model = signedInModel else { return false }
        if forward {
            model.player.skipForward()
        } else {
            model.player.skipBackward()
        }
        return true
    }
}

/// Unified SwiftUI Menu Bar & ⌘-hold HUD commands attached to `WindowGroup`.
/// Every item stays visible in Title-Style Capitalization and disables when
/// unavailable.
struct SpokenShelfCommands: Commands {
    let model: AppModel?
    let inputMonitor: KeyboardInputMonitor

    var body: some Commands {
        let _ = inputMonitor.revision
        let commands = AppCommandController(model: model)

        // Single-window app: omit File > New Window (⌘N).
        CommandGroup(replacing: .newItem) {}

        // Replaces the default `.appSettings` placeholder so `⌘,` stays unique
        // in iOS 27's `UIMainMenuSystem` (`CommandGroup(after: .appSettings)`
        // crashes on duplicate `⌘,` alongside `orderFrontPreferencesPanel:`).
        CommandGroup(replacing: .appSettings) {
            Button("SpokenShelf Settings…") {
                commands.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(!commands.canOpenSettings)
        }

        CommandGroup(after: .sidebar) {
            Button("Home") {
                commands.selectTab(.home)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(!commands.canNavigate)

            Button("Library") {
                commands.selectTab(.library)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(!commands.canNavigate)

            Button("Search") {
                commands.selectTab(.search)
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(!commands.canNavigate)

            Button("Find…") {
                commands.find()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!commands.canNavigate)

            Divider()

            Button(commands.playerToggleTitle) {
                commands.togglePlayer()
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(!commands.canTogglePlayer)

            Button("Bookmarks") {
                commands.showBookmarks()
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(!commands.canNavigate)

            Button("Downloads") {
                commands.showDownloads()
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(!commands.canNavigate)

            Divider()

            Button(commands.inspectorToggleTitle(.chapters)) {
                commands.toggleInspector(.chapters)
            }
            .keyboardShortcut("c", modifiers: [.option, .command])
            .disabled(!commands.canToggleInspector(.chapters))

            Button(commands.inspectorToggleTitle(.bookmarks)) {
                commands.toggleInspector(.bookmarks)
            }
            .keyboardShortcut("b", modifiers: [.option, .command])
            .disabled(!commands.canToggleInspector(.bookmarks))

            Button(commands.inspectorToggleTitle(.history)) {
                commands.toggleInspector(.history)
            }
            .keyboardShortcut("h", modifiers: [.option, .command])
            .disabled(!commands.canToggleInspector(.history))
        }

        CommandMenu("Playback") {
            Button(commands.playPauseTitle) {
                commands.togglePlayback()
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(!commands.canTogglePlayback)

            Divider()

            Button("Skip Back") {
                commands.skipBack()
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(!commands.canControlPlayback)

            Button("Skip Forward") {
                commands.skipForward()
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(!commands.canControlPlayback)

            Button("Previous Chapter") {
                commands.previousChapter()
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
            .disabled(!commands.canControlChapters)

            Button("Next Chapter") {
                commands.nextChapter()
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
            .disabled(!commands.canControlChapters)

            Divider()

            Button("Add Bookmark") {
                commands.addBookmark()
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(!commands.canControlPlayback)

            Divider()

            Button("Faster") {
                commands.faster()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!commands.canControlPlayback)

            Button("Slower") {
                commands.slower()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!commands.canControlPlayback)

            Button("Normal Speed (1×)") {
                commands.normalSpeed()
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(!commands.canControlPlayback)

            Divider()

            Menu("Sleep Timer") {
                Button("Start \(commands.sleepTimerMinutes)-Minute Timer") {
                    commands.startSleepTimer()
                }
                .disabled(!commands.canControlPlayback)

                Button("End of Chapter") {
                    commands.startEndOfChapterTimer()
                }
                .disabled(!commands.canStartEndOfChapterTimer)

                Button("End of Book") {
                    commands.startEndOfBookTimer()
                }
                .disabled(!commands.canControlPlayback)

                Divider()

                Button("Turn Off Timer") {
                    commands.turnOffSleepTimer()
                }
                .disabled(!commands.canTurnOffSleepTimer)
            }

            Divider()

            Button("Go to Book") {
                commands.goToBook()
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(!commands.canControlPlayback)
        }
    }
}
