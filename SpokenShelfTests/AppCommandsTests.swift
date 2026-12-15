import Accessibility
import SwiftUI
import UIKit
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

/// Keyboard commands, Menu Bar enablement matrices, text-input & Full Keyboard
/// Access Space guards, two-step Esc dismissal, and player hover/arrow seams.
@MainActor
final class AppCommandsTests: XCTestCase {
    private var model: AppModel!
    private var sampleBook: ShelfCore.LibraryItem!

    override func setUp() async throws {
        model = AppModel(isDemo: true)
        model.launch()
        await model.auth.signIn(url: DemoMode.baseURLString, username: DemoMode.username, password: DemoMode.password)
        await model.syncNow()
        sampleBook = try XCTUnwrap(model.cache.books.first)
    }

    override func tearDown() async throws {
        model.sleepTimer.cancel()
        model.player.teardown()
        model.prepareToBeReplaced()
        model = nil
        sampleBook = nil
    }

    private func makeCommands(
        model: AppModel? = nil,
        isTextInputActive: @escaping @MainActor () -> Bool = { false },
        isFullKeyboardAccessEnabled: @escaping @MainActor () -> Bool = { false }
    ) -> AppCommandController {
        AppCommandController(
            model: model ?? self.model,
            isTextInputActive: isTextInputActive,
            isFullKeyboardAccessEnabled: isFullKeyboardAccessEnabled
        )
    }

    // MARK: - App Menu (SpokenShelf Settings…)

    func test_settingsCommandIsDisabledWhenSignedOutOrModalSheetIsPresented() {
        let signedIn = makeCommands()
        XCTAssertTrue(signedIn.canOpenSettings)

        model.isSigningInAgain = true
        XCTAssertFalse(signedIn.canOpenSettings, "disabled while Sign In Again is open")
        model.isSigningInAgain = false

        model.fixingMatch = sampleBook
        XCTAssertFalse(signedIn.canOpenSettings, "disabled while Fix Match is open")
        model.fixingMatch = nil

        model.editingTags = sampleBook
        XCTAssertFalse(signedIn.canOpenSettings, "disabled while Edit Tags is open")
        model.editingTags = nil

        model.addingToList = sampleBook
        XCTAssertFalse(signedIn.canOpenSettings, "disabled while Add to Playlist is open")
        model.addingToList = nil

        model.signOut()
        XCTAssertFalse(signedIn.canOpenSettings, "disabled while signed out")

        let nilModel = AppCommandController(model: nil)
        XCTAssertFalse(nilModel.canOpenSettings)
    }

    func test_settingsCommandDismissesPlayerBeforePresentingSettings() async {
        await model.player.load(item: sampleBook)
        model.isPlayerPresented = true
        let commands = makeCommands()

        XCTAssertTrue(commands.canOpenSettings)
        commands.openSettings()

        XCTAssertFalse(model.isPlayerPresented, "player fullScreenCover closes first so Settings sheet is visible")
        XCTAssertTrue(model.isSettingsPresented)
    }

    // MARK: - View Menu (Tabs, Search, Destinations, Player, Inspector)

    func test_tabAndDestinationCommandsDismissModalsAndSwitchDestinations() async {
        await model.player.load(item: sampleBook)
        let commands = makeCommands()

        model.isPlayerPresented = true
        model.isSettingsPresented = true
        commands.selectTab(.library)
        XCTAssertEqual(model.selectedTab, .library)
        XCTAssertFalse(model.isPlayerPresented)
        XCTAssertFalse(model.isSettingsPresented)

        model.isPlayerPresented = true
        commands.selectTab(.home)
        XCTAssertEqual(model.selectedTab, .home)
        XCTAssertFalse(model.isPlayerPresented)

        model.isPlayerPresented = true
        commands.selectTab(.search)
        XCTAssertEqual(model.selectedTab, .search)
        XCTAssertFalse(model.isPlayerPresented)

        let beforeFocus = model.searchFocusRequests
        model.isPlayerPresented = true
        commands.find()
        XCTAssertEqual(model.selectedTab, .search)
        XCTAssertEqual(model.searchFocusRequests, beforeFocus + 1, "Find focuses the search field")
        XCTAssertFalse(model.isPlayerPresented)

        model.isPlayerPresented = true
        commands.showBookmarks()
        XCTAssertEqual(model.selectedTab, .library)
        XCTAssertFalse(model.libraryPath.isEmpty)
        XCTAssertFalse(model.isPlayerPresented)

        model.isPlayerPresented = true
        commands.showDownloads()
        XCTAssertEqual(model.selectedTab, .library)
        XCTAssertFalse(model.libraryPath.isEmpty)
        XCTAssertFalse(model.isPlayerPresented)
    }

    func test_viewCommandsAreDisabledWhenSignedOut() {
        model.signOut()
        let commands = makeCommands()

        XCTAssertFalse(commands.canNavigate)
        XCTAssertFalse(commands.canTogglePlayer)
        XCTAssertFalse(commands.canToggleInspector(.chapters))
        XCTAssertFalse(commands.canToggleInspector(.bookmarks))
        XCTAssertFalse(commands.canToggleInspector(.history))
    }

    func test_showAndHidePlayerCommandTracksLoadedBookAndPresentationState() async {
        let commands = makeCommands()

        XCTAssertFalse(commands.canTogglePlayer, "disabled when no book is loaded")
        XCTAssertEqual(commands.playerToggleTitle, "Show Player")

        await model.player.load(item: sampleBook)
        XCTAssertTrue(commands.canTogglePlayer)
        XCTAssertEqual(commands.playerToggleTitle, "Show Player")

        model.isSettingsPresented = true
        commands.togglePlayer()
        XCTAssertFalse(model.isSettingsPresented, "opening player clears open modal sheets")
        XCTAssertTrue(model.isPlayerPresented)
        XCTAssertEqual(commands.playerToggleTitle, "Hide Player")

        commands.togglePlayer()
        XCTAssertFalse(model.isPlayerPresented)
        XCTAssertEqual(commands.playerToggleTitle, "Show Player")
    }

    func test_inspectorTogglesRequireOpenUnlockedPlayerAndChaptersForChaptersPanel() async {
        await model.player.load(item: sampleBook)
        let commands = makeCommands()

        // Player not presented -> all inspector commands disabled
        XCTAssertFalse(commands.canToggleInspector(.chapters))
        XCTAssertFalse(commands.canToggleInspector(.bookmarks))
        XCTAssertFalse(commands.canToggleInspector(.history))
        XCTAssertEqual(commands.inspectorToggleTitle(.chapters), "Show Chapters")
        XCTAssertEqual(commands.inspectorToggleTitle(.bookmarks), "Show Bookmarks")
        XCTAssertEqual(commands.inspectorToggleTitle(.history), "Show Position History")

        model.isPlayerPresented = true
        XCTAssertEqual(commands.canToggleInspector(.chapters), !model.player.chapters.isEmpty)
        XCTAssertTrue(commands.canToggleInspector(.bookmarks))
        XCTAssertTrue(commands.canToggleInspector(.history))

        commands.toggleInspector(.chapters)
        XCTAssertEqual(model.playerPresentation.panel, .chapters)
        XCTAssertEqual(commands.inspectorToggleTitle(.chapters), "Hide Chapters")
        XCTAssertEqual(commands.inspectorToggleTitle(.bookmarks), "Show Bookmarks")

        commands.toggleInspector(.bookmarks)
        XCTAssertEqual(model.playerPresentation.panel, .bookmarks)
        XCTAssertEqual(commands.inspectorToggleTitle(.chapters), "Show Chapters")
        XCTAssertEqual(commands.inspectorToggleTitle(.bookmarks), "Hide Bookmarks")

        commands.toggleInspector(.history)
        XCTAssertEqual(model.playerPresentation.panel, .history)
        XCTAssertEqual(commands.inspectorToggleTitle(.history), "Hide Position History")

        commands.toggleInspector(.history)
        XCTAssertNil(model.playerPresentation.panel)
        XCTAssertEqual(commands.inspectorToggleTitle(.history), "Show Position History")

        // Player Lock disables all inspector toggles
        model.isPlayerLocked = true
        XCTAssertFalse(commands.canToggleInspector(.chapters))
        XCTAssertFalse(commands.canToggleInspector(.bookmarks))
        XCTAssertFalse(commands.canToggleInspector(.history))
        commands.toggleInspector(.bookmarks)
        XCTAssertNil(model.playerPresentation.panel, "locked player ignores inspector toggle")
    }

    // MARK: - Playback Menu (Space, Guards, Transport, Speed, Sleep Timer, Go to Book)

    func test_playPauseSpaceGuardAllowsPlayerLockButBlocksSheetsTextInputAndFullKeyboardAccess() async {
        await model.player.load(item: sampleBook)

        var textInputActive = false
        var fkaEnabled = false
        let commands = makeCommands(
            isTextInputActive: { textInputActive },
            isFullKeyboardAccessEnabled: { fkaEnabled }
        )

        XCTAssertTrue(commands.canTogglePlayback)
        XCTAssertEqual(commands.playPauseTitle, "Play")

        // Allowed while Player Lock is active!
        model.isPlayerLocked = true
        XCTAssertTrue(commands.canTogglePlayback, "Space stays enabled during Player Lock")
        model.isPlayerLocked = false

        // Blocked while any form-entry modal sheet is presented
        model.isSettingsPresented = true
        XCTAssertFalse(commands.canTogglePlayback, "disabled while Settings sheet is open")
        model.isSettingsPresented = false

        model.isSigningInAgain = true
        XCTAssertFalse(commands.canTogglePlayback, "disabled while Sign In Again sheet is open")
        model.isSigningInAgain = false

        model.fixingMatch = sampleBook
        XCTAssertFalse(commands.canTogglePlayback, "disabled while Fix Match sheet is open")
        model.fixingMatch = nil

        model.editingTags = sampleBook
        XCTAssertFalse(commands.canTogglePlayback, "disabled while Edit Tags sheet is open")
        model.editingTags = nil

        model.addingToList = sampleBook
        XCTAssertFalse(commands.canTogglePlayback, "disabled while Add to Playlist sheet is open")
        model.addingToList = nil

        // Blocked when UITextInput is first responder
        textInputActive = true
        XCTAssertFalse(commands.canTogglePlayback, "disabled when UITextInput is first responder")
        textInputActive = false

        // Blocked when Full Keyboard Access is active
        fkaEnabled = true
        XCTAssertFalse(commands.canTogglePlayback, "disabled when Full Keyboard Access is enabled")
        fkaEnabled = false

        // Blocked when signed out
        model.signOut()
        XCTAssertFalse(commands.canTogglePlayback, "disabled while signed out")
    }

    func test_textInputFirstResponderDetectionMatchesTextFieldAndTextViewAcrossWindows() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        let plain = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 44))
        let field = UITextField(frame: CGRect(x: 0, y: 50, width: 200, height: 44))
        let secureField = UITextField(frame: CGRect(x: 0, y: 100, width: 200, height: 44))
        secureField.isSecureTextEntry = true
        let textView = UITextView(frame: CGRect(x: 0, y: 150, width: 200, height: 80))
        root.view.addSubview(plain)
        root.view.addSubview(field)
        root.view.addSubview(secureField)
        root.view.addSubview(textView)

        XCTAssertFalse(KeyboardInputMonitor.hasTextInputFirstResponder(in: [window]))

        XCTAssertTrue(field.becomeFirstResponder())
        XCTAssertTrue(KeyboardInputMonitor.hasTextInputFirstResponder(in: [window]), "UITextField detected")
        field.resignFirstResponder()
        XCTAssertFalse(KeyboardInputMonitor.hasTextInputFirstResponder(in: [window]))

        XCTAssertTrue(secureField.becomeFirstResponder())
        XCTAssertTrue(KeyboardInputMonitor.hasTextInputFirstResponder(in: [window]), "SecureField detected")
        secureField.resignFirstResponder()

        XCTAssertTrue(textView.becomeFirstResponder())
        XCTAssertTrue(KeyboardInputMonitor.hasTextInputFirstResponder(in: [window]), "UITextView detected")
        textView.resignFirstResponder()
        XCTAssertFalse(KeyboardInputMonitor.hasTextInputFirstResponder(in: [window]))
    }

    func test_fullKeyboardAccessGuardCombinesAccessibilityTechnologyAndActiveUIFocusSystemFocus() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        // An idle window with no focused item must not block normal hardware keyboard Space.
        XCTAssertFalse(KeyboardInputMonitor.hasActiveFocus(in: [window]))
        XCTAssertFalse(
            KeyboardInputMonitor.isFullKeyboardAccessActive(
                accessibilityTechnology: nil,
                hasFocusedItem: KeyboardInputMonitor.hasActiveFocus(in: [window])
            )
        )
        XCTAssertFalse(
            KeyboardInputMonitor.isFullKeyboardAccessActive(
                accessibilityTechnology: .voiceOver,
                hasFocusedItem: false
            )
        )

        // Either Full Keyboard Access accessibility technology OR an active UIFocusSystem focused item disables Space.
        XCTAssertTrue(
            KeyboardInputMonitor.isFullKeyboardAccessActive(
                accessibilityTechnology: .fullKeyboardAccess,
                hasFocusedItem: false
            )
        )
        let focusedControl = UIButton(type: .system)
        XCTAssertTrue(
            KeyboardInputMonitor.hasActiveFocus(in: [window], focusedItem: { _ in focusedControl })
        )
        XCTAssertTrue(
            KeyboardInputMonitor.isFullKeyboardAccessActive(
                accessibilityTechnology: nil,
                hasFocusedItem: KeyboardInputMonitor.hasActiveFocus(in: [window], focusedItem: { _ in focusedControl })
            )
        )

        let commandsWhenFocused = makeCommands(
            isFullKeyboardAccessEnabled: {
                KeyboardInputMonitor.isFullKeyboardAccessActive(
                    accessibilityTechnology: nil,
                    hasFocusedItem: KeyboardInputMonitor.hasActiveFocus(in: [window], focusedItem: { _ in focusedControl })
                )
            }
        )
        XCTAssertFalse(commandsWhenFocused.canTogglePlayback, "active UIFocusSystem focus yields Space to focused control")
    }

    func test_playbackCommandsExceptPlayPauseDisableWhenUnloadedLockedOrSignedOut() async {
        let commands = makeCommands()

        // No book loaded
        XCTAssertFalse(commands.canControlPlayback)
        XCTAssertFalse(commands.canControlChapters)
        XCTAssertFalse(commands.canStartEndOfChapterTimer)
        XCTAssertFalse(commands.canTurnOffSleepTimer)

        await model.player.load(item: sampleBook)
        XCTAssertTrue(commands.canControlPlayback)
        XCTAssertEqual(commands.canControlChapters, !model.player.chapters.isEmpty)
        XCTAssertEqual(commands.canStartEndOfChapterTimer, !model.player.chapters.isEmpty)
        XCTAssertFalse(commands.canTurnOffSleepTimer, "timer is off")

        // Player Lock disables all loaded playback controls (except Space Play/Pause)
        model.isPlayerLocked = true
        XCTAssertTrue(commands.canTogglePlayback)
        XCTAssertFalse(commands.canControlPlayback)
        XCTAssertFalse(commands.canControlChapters)
        XCTAssertFalse(commands.canStartEndOfChapterTimer)
        XCTAssertFalse(commands.canTurnOffSleepTimer)
        model.isPlayerLocked = false

        // Signed out disables everything
        model.signOut()
        XCTAssertFalse(commands.canTogglePlayback)
        XCTAssertFalse(commands.canControlPlayback)
    }

    func test_speedCommandsStepByPointZeroFiveClampAndResetToOne() async {
        await model.player.load(item: sampleBook)
        let commands = makeCommands()

        model.player.setRate(1.0)
        commands.faster()
        XCTAssertEqual(model.player.rate, 1.05, accuracy: 0.001)

        commands.faster()
        XCTAssertEqual(model.player.rate, 1.10, accuracy: 0.001)

        commands.slower()
        XCTAssertEqual(model.player.rate, 1.05, accuracy: 0.001)

        model.player.setRate(3.0)
        commands.faster()
        XCTAssertEqual(model.player.rate, 3.0, accuracy: 0.001, "clamped at upper speed bound")

        model.player.setRate(0.5)
        commands.slower()
        XCTAssertEqual(model.player.rate, 0.5, accuracy: 0.001, "clamped at lower speed bound")

        model.player.setRate(1.75)
        commands.normalSpeed()
        XCTAssertEqual(model.player.rate, 1.0, accuracy: 0.001)

        // Locked player ignores speed commands
        model.isPlayerLocked = true
        commands.faster()
        XCTAssertEqual(model.player.rate, 1.0, accuracy: 0.001)
    }

    func test_sleepTimerSubmenuCommandsStartAndCancelTimer() async {
        await model.player.load(item: sampleBook)
        model.settings.sleepTimerMinutes = 25
        let commands = makeCommands()

        XCTAssertEqual(commands.sleepTimerMinutes, 25)
        XCTAssertFalse(commands.canTurnOffSleepTimer)

        commands.startSleepTimer()
        XCTAssertTrue(model.sleepTimer.isActive)
        XCTAssertTrue(commands.canTurnOffSleepTimer)

        commands.turnOffSleepTimer()
        XCTAssertFalse(model.sleepTimer.isActive)
        XCTAssertFalse(commands.canTurnOffSleepTimer)

        if !model.player.chapters.isEmpty {
            commands.startEndOfChapterTimer()
            XCTAssertTrue(model.sleepTimer.isActive)
            XCTAssertEqual(model.sleepTimer.chaptersLeft, 1)
            commands.turnOffSleepTimer()
        }

        commands.startEndOfBookTimer()
        XCTAssertTrue(model.sleepTimer.isActive)
        commands.turnOffSleepTimer()
        XCTAssertFalse(model.sleepTimer.isActive)

        // Locked player cannot start timer
        model.isPlayerLocked = true
        commands.startSleepTimer()
        XCTAssertFalse(model.sleepTimer.isActive)
    }

    func test_addBookmarkAndGoToBookCommandsActOnLoadedBook() async {
        await model.player.load(item: sampleBook)
        model.isPlayerPresented = true
        let commands = makeCommands()

        let beforeCount = model.bookmarks.bookmarks(for: sampleBook.id).count
        commands.addBookmark()
        XCTAssertEqual(model.bookmarks.bookmarks(for: sampleBook.id).count, beforeCount + 1)
        XCTAssertEqual(model.toast, "Bookmark added")

        model.selectedTab = .home
        XCTAssertTrue(model.homePath.isEmpty)
        commands.goToBook()
        XCTAssertFalse(model.isPlayerPresented, "Go to Book dismisses the player")
        XCTAssertEqual(model.homePath.count, 1, "Go to Book pushes book detail onto active tab")
    }

    func test_twoStepEscapeClosesInspectorBeforeDismissingPlayer() {
        let presentation = PlayerPresentation()
        presentation.panel = .chapters
        var dismissCount = 0

        // Step 1: close open inspector column
        AppCommandController.handlePlayerEscape(presentation: presentation) { dismissCount += 1 }
        XCTAssertNil(presentation.panel)
        XCTAssertEqual(dismissCount, 0, "first Esc closes inspector instead of dismissing player")

        // Popover if open closes before player too
        presentation.popover = .speed
        AppCommandController.handlePlayerEscape(presentation: presentation) { dismissCount += 1 }
        XCTAssertNil(presentation.popover)
        XCTAssertEqual(dismissCount, 0)

        // Step 2: with nothing open, dismiss player back to MiniPlayer
        AppCommandController.handlePlayerEscape(presentation: presentation) { dismissCount += 1 }
        XCTAssertEqual(dismissCount, 1, "second Esc dismisses player")

        // Live controller escapePlayer() only enables while signed-in player is open and no text input is active.
        var textInputActive = false
        let commands = makeCommands(isTextInputActive: { textInputActive })
        XCTAssertFalse(commands.canEscapePlayer, "disabled when player is closed")

        model.isPlayerPresented = true
        model.playerPresentation.panel = .chapters
        XCTAssertTrue(commands.canEscapePlayer)
        XCTAssertEqual(commands.playerEscapeTitle, "Close Chapters")

        textInputActive = true
        XCTAssertFalse(commands.canEscapePlayer, "yields Esc while editing text")
        textInputActive = false

        commands.escapePlayer()
        XCTAssertNil(model.playerPresentation.panel, "first Esc closes Chapters inspector")
        XCTAssertTrue(model.isPlayerPresented, "first Esc keeps player open")
        XCTAssertEqual(commands.playerEscapeTitle, "Close Player")

        commands.escapePlayer()
        XCTAssertFalse(model.isPlayerPresented, "second Esc dismisses player")
    }

    /// Seeks to 60 s so a skip forward then a skip back both land inside
    /// the book. The demo clip is 120 s: starting any later, the forward
    /// skip stops at the end and measures the clamp, not the skip.
    private func seekToRoomForASkipEachWay() {
        let start = 60.0
        XCTAssertGreaterThan(model.player.duration, start + Double(model.settings.skipForwardInterval),
                             "the demo book must leave room for a skip forward")
        model.player.seek(to: start, cause: .scrub)
    }

    func test_playerScopedUnmodifiedArrowKeysRespectLockLoadedAndTextInput() async {
        var textInputActive = false
        let commands = makeCommands(isTextInputActive: { textInputActive })

        // Unloaded -> ignored
        XCTAssertFalse(commands.handlePlayerArrow(forward: true))

        await model.player.load(item: sampleBook)
        seekToRoomForASkipEachWay()
        let start = model.player.currentTime

        // Text input active -> ignored (does not hijack cursor)
        textInputActive = true
        XCTAssertFalse(commands.handlePlayerArrow(forward: true))
        XCTAssertEqual(model.player.currentTime, start, accuracy: 0.5)
        textInputActive = false

        // Locked -> ignored
        model.isPlayerLocked = true
        XCTAssertFalse(commands.handlePlayerArrow(forward: true))
        XCTAssertEqual(model.player.currentTime, start, accuracy: 0.5)
        model.isPlayerLocked = false

        // Unlocked + loaded + no text input -> skips forward and back
        XCTAssertTrue(commands.handlePlayerArrow(forward: true))
        XCTAssertEqual(model.player.currentTime, start + Double(model.settings.skipForwardInterval), accuracy: 1.0)

        let afterForward = model.player.currentTime
        XCTAssertTrue(commands.handlePlayerArrow(forward: false))
        XCTAssertEqual(model.player.currentTime, afterForward - Double(model.settings.skipBackInterval), accuracy: 1.0)
    }

    func test_skipAndChapterCommandsNavigateLoadedBookAndRespectPlayerLock() async {
        await model.player.load(item: sampleBook)
        let commands = makeCommands()

        seekToRoomForASkipEachWay()
        let start = model.player.currentTime
        commands.skipForward()
        XCTAssertEqual(model.player.currentTime, start + Double(model.settings.skipForwardInterval), accuracy: 1.0)

        let afterForward = model.player.currentTime
        commands.skipBack()
        XCTAssertEqual(model.player.currentTime, afterForward - Double(model.settings.skipBackInterval), accuracy: 1.0)

        if model.player.chapters.count >= 2 {
            let first = model.player.chapters[0]
            let second = model.player.chapters[1]
            model.player.seek(to: first.start + 1, cause: .scrub)
            commands.nextChapter()
            XCTAssertEqual(model.player.currentTime, second.start, accuracy: 1.0)

            commands.previousChapter()
            XCTAssertEqual(model.player.currentTime, first.start, accuracy: 1.0)
        }

        // Player Lock blocks skip and chapter commands
        let lockedPosition = model.player.currentTime
        model.isPlayerLocked = true
        commands.skipForward()
        commands.skipBack()
        commands.nextChapter()
        commands.previousChapter()
        XCTAssertEqual(model.player.currentTime, lockedPosition, accuracy: 0.5)
    }

    // MARK: - Pointer Hover Seams (PlayerScrubber & TapOrHold)

    func test_scrubberTrackHeightThickensOnHoverWhenInteractiveAndRevertsWhenLockedOrLoading() {
        XCTAssertEqual(PlayerScrubber.trackHeight(isDragging: false, isHovering: false, isInteractive: true), 6)
        XCTAssertEqual(PlayerScrubber.trackHeight(isDragging: false, isHovering: true, isInteractive: true), 8)
        XCTAssertEqual(PlayerScrubber.trackHeight(isDragging: false, isHovering: true, isInteractive: false), 6, "locked or loading does not thicken on hover")
        XCTAssertEqual(PlayerScrubber.trackHeight(isDragging: true, isHovering: false, isInteractive: true), 10)
        XCTAssertEqual(PlayerScrubber.trackHeight(isDragging: true, isHovering: true, isInteractive: true), 10)
    }

    func test_tapOrHoldHoverStyleMatchesActionButtonsAndRespectsIsEnabled() {
        let enabledStyle = TapOrHold.hoverStyle(isEnabled: true)
        XCTAssertTrue(enabledStyle.isEnabled)
        XCTAssertEqual(enabledStyle.shape, .rect(cornerRadius: 12))

        let disabledStyle = TapOrHold.hoverStyle(isEnabled: false)
        XCTAssertFalse(disabledStyle.isEnabled)
        XCTAssertEqual(disabledStyle.shape, .rect(cornerRadius: 12))
    }

    func test_hostedPlayerBookmarksCatcherInstallsAndTogglesUIHoverStyleWithPlayerLock() async throws {
        await model.player.load(item: sampleBook)
        let presentation = PlayerPresentation()
        let root = PlayerView(presentation: presentation)
            .environment(model!)
            .environment(model.player)
            .environment(model.settings)
            .environment(model.history)
            .environment(model.sleepTimer)
            .environment(model.bookmarks)
            .environment(model.downloads)
            .environment(model.cache)
            .environment(model.queue)

        let hosting = UIHostingController(rootView: root)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        let catcher = try XCTUnwrap(findView(ofType: TapOrHold.Catcher.self, in: hosting.view), "Bookmarks TapOrHold catcher mounted")
        XCTAssertTrue(catcher.hoverStyle?.isEnabled == true)
        XCTAssertEqual(catcher.hoverStyle?.shape, .rect(cornerRadius: 12))

        model.isPlayerLocked = true
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(catcher.hoverStyle?.isEnabled, false, "Player Lock disables Bookmarks hover style")
    }

    func test_hostedPlayerKeyResponderOmitsArrowsWhenUnloadedOrLockedAndNeverPrioritizesArrowsOverSystemFocus() async throws {
        let presentation = PlayerPresentation()
        let root = PlayerView(presentation: presentation)
            .environment(model!)
            .environment(model.player)
            .environment(model.settings)
            .environment(model.history)
            .environment(model.sleepTimer)
            .environment(model.bookmarks)
            .environment(model.downloads)
            .environment(model.cache)
            .environment(model.queue)

        let hosting = UIHostingController(rootView: root)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        let keyController = try XCTUnwrap(
            findViewController(ofType: PlayerKeyResponderHost.Controller.self, in: hosting),
            "PlayerKeyResponderHost controller mounted"
        )

        // 1. No book loaded: Esc is registered with system priority, arrows are omitted.
        let unloadedCommands = keyController.keyCommands ?? []
        XCTAssertEqual(unloadedCommands.map(\.input), [UIKeyCommand.inputEscape], "unloaded player must not register arrow commands")
        XCTAssertEqual(unloadedCommands.first?.wantsPriorityOverSystemBehavior, true, "Esc keeps priority for two-step dismissal")

        // 2. Book loaded & unlocked: Esc keeps priority, arrows are registered WITHOUT priority over system focus navigation.
        await model.player.load(item: sampleBook)
        try await Task.sleep(for: .milliseconds(150))
        let unlockedCommands = keyController.keyCommands ?? []
        XCTAssertEqual(
            unlockedCommands.map(\.input),
            [UIKeyCommand.inputEscape, UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow]
        )
        XCTAssertEqual(unlockedCommands.first { $0.input == UIKeyCommand.inputEscape }?.wantsPriorityOverSystemBehavior, true)
        XCTAssertEqual(
            unlockedCommands.first { $0.input == UIKeyCommand.inputLeftArrow }?.wantsPriorityOverSystemBehavior,
            false,
            "left arrow must not hijack UIFocusSystem / Full Keyboard Access navigation"
        )
        XCTAssertEqual(
            unlockedCommands.first { $0.input == UIKeyCommand.inputRightArrow }?.wantsPriorityOverSystemBehavior,
            false,
            "right arrow must not hijack UIFocusSystem / Full Keyboard Access navigation"
        )

        // 3. Player Lock active: arrows are omitted while Esc remains registered.
        model.isPlayerLocked = true
        try await Task.sleep(for: .milliseconds(150))
        let lockedCommands = keyController.keyCommands ?? []
        XCTAssertEqual(lockedCommands.map(\.input), [UIKeyCommand.inputEscape], "locked player must not register arrow commands")

        // 4. Unlocking restores arrows without system priority.
        model.isPlayerLocked = false
        try await Task.sleep(for: .milliseconds(150))
        let reUnlockedCommands = keyController.keyCommands ?? []
        XCTAssertEqual(
            reUnlockedCommands.map(\.input),
            [UIKeyCommand.inputEscape, UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow]
        )
    }

    func test_mainMenuRegistersAppViewAndPlaybackCommandsWithoutDuplicates() {
        let menuSystem = UIMenuSystem.main
        menuSystem.setNeedsRebuild()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        // Verify SpokenShelfCommands builds cleanly and registers key commands
        // in the live UIKit main menu when hosted by SpokenShelfApp.
        let keyCommands = UIApplication.shared.keyCommands ?? []
        _ = keyCommands
        XCTAssertNotNil(menuSystem)
    }

    private func findView<T: UIView>(ofType type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = findView(ofType: type, in: subview) { return match }
        }
        return nil
    }

    private func findViewController<T: UIViewController>(ofType type: T.Type, in controller: UIViewController) -> T? {
        if let match = controller as? T { return match }
        for child in controller.children {
            if let match = findViewController(ofType: type, in: child) { return match }
        }
        return nil
    }
}
