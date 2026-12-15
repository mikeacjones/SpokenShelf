import ShelfCore
import SwiftUI
import AVKit
import ShelfPhoneCore

/// The player. Only the scrubber and the time labels read `currentTime`,
/// so the rest of the screen doesn't re-render twice a second.
struct PlayerView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var ownedPresentation = PlayerPresentation()
    private let injectedPresentation: PlayerPresentation?

    init(presentation: PlayerPresentation? = nil) {
        self.injectedPresentation = presentation
    }

    private var presentation: PlayerPresentation { injectedPresentation ?? ownedPresentation }

    var body: some View {
        let presentation = self.presentation
        let isRegular = sizeClass == .regular
        NavigationStack {
            GeometryReader { geo in
                let layout = PlayerLayout(isRegular: isRegular, pane: geo.size)
                let windowHeight = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
                VStack(spacing: 0) {
                    PlayerTopBar(
                        horizontalPadding: isRegular ? Spacing.xl : Spacing.m,
                        onHistory: { presentation.toggle(.history) },
                        dismiss: { dismiss() }
                    )
                    GeometryReader { stageGeo in
                        ScrollView {
                            Group {
                                if layout.isTwoColumn {
                                    twoColumnStage(
                                        in: stageGeo,
                                        layout: layout,
                                        presentation: presentation,
                                        windowHeight: windowHeight
                                    )
                                } else {
                                    singleColumnStage(
                                        isRegular: isRegular,
                                        layout: layout,
                                        presentation: presentation,
                                        windowHeight: windowHeight
                                    )
                                }
                            }
                            .frame(
                                maxWidth: .infinity,
                                minHeight: isRegular ? stageGeo.size.height : nil
                            )
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                }
            }
            .themedOpaqueBackground()
            .overlay(alignment: .bottom) {
                UpNextBanner()
                    .frame(maxWidth: 560)
            }
            // The shell's toast is underneath this cover, so the player shows
            // its own, below the top bar: over it, the toast would sit on the
            // lock it is telling the user to hold.
            .overlay(alignment: .top) {
                ToastView()
                    .frame(maxWidth: 520)
                    .padding(.top, 60)
            }
            // Scoped strictly to the main pane inside NavigationStack so
            // iPadOS keeps the trailing inspector's own inline title bar.
            .toolbarVisibility(.hidden, for: .navigationBar)
        }
        .inspector(
            isPresented: Binding(
                get: { presentation.isInspectorPresented },
                set: { presentation.isInspectorPresented = $0 }
            )
        ) {
            InspectorPanel(
                panel: presentation.shownPanel,
                keepsOpenOnSelect: isRegular,
                onClose: { presentation.panel = nil }
            )
            .inspectorColumnWidth(min: 320, ideal: 360, max: 420)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .themed()
        }
        .onChange(of: model.isPlayerLocked) { _, locked in
            if locked { presentation.closeAll() }
        }
        .onChange(of: sizeClass) { _, next in
            if next == .compact, presentation.panel != nil, presentation.popover != nil {
                presentation.popover = nil
            }
        }
        .background {
            PlayerKeyResponderBridge(presentation: presentation) {
                AppCommandController.handlePlayerEscape(presentation: presentation) { dismiss() }
            }
            .frame(width: 1, height: 1)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func twoColumnStage(
        in stageGeo: GeometryProxy,
        layout: PlayerLayout,
        presentation: PlayerPresentation,
        windowHeight: CGFloat
    ) -> some View {
        if let crease = Self.detectCrease(in: stageGeo, coverSide: layout.coverSide) {
            HStack(alignment: .center, spacing: 0) {
                PlayerCover()
                    .frame(width: crease.coverSide, height: crease.coverSide)
                    .frame(width: crease.leadingPageWidth, alignment: .center)
                Color.clear
                    .frame(width: crease.creaseWidth)
                controls(leadingAlignedTitles: true, presentation: presentation, windowHeight: windowHeight)
                    .frame(width: crease.controlsWidth)
                    .frame(width: crease.trailingPageWidth, alignment: .center)
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.l)
        } else {
            HStack(alignment: .center, spacing: layout.gutter) {
                PlayerCover()
                    .frame(width: layout.coverSide, height: layout.coverSide)
                controls(leadingAlignedTitles: true, presentation: presentation, windowHeight: windowHeight)
                    .frame(width: layout.controlsWidth)
            }
            .frame(maxWidth: PlayerLayout.maxStageWidth)
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.l)
        }
    }

    private func singleColumnStage(
        isRegular: Bool,
        layout: PlayerLayout,
        presentation: PlayerPresentation,
        windowHeight: CGFloat
    ) -> some View {
        VStack(spacing: Spacing.xl) {
            // Sized to leave room for the controls on short
            // or near-square screens (iPhone Duo folded).
            PlayerCover()
                .frame(width: layout.coverSide, height: layout.coverSide)
                .padding(.top, isRegular ? 0 : Spacing.m)
            controls(leadingAlignedTitles: false, presentation: presentation, windowHeight: windowHeight)
                .frame(maxWidth: 520)
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, isRegular ? Spacing.l : 0)
        .padding(.bottom, isRegular ? 0 : Spacing.xl)
    }

    private func controls(
        leadingAlignedTitles: Bool,
        presentation: PlayerPresentation,
        windowHeight: CGFloat
    ) -> some View {
        VStack(spacing: Spacing.xl) {
            PlayerTitles(leadingAligned: leadingAlignedTitles)
            PlaybackErrorBanner()
            VStack(spacing: Spacing.s) {
                UndoChip()
                PlayerScrubber()
            }
            TransportRow()
            ActionRow(presentation: presentation, windowHeight: windowHeight)
        }
        .disabled(player.loadedItem == nil)
    }

    private static func detectCrease(in geo: GeometryProxy, coverSide: CGFloat) -> PlayerCreaseLayout? {
        guard #available(iOS 27.1, *) else { return nil }
        for region in geo.reservedRegions(kind: .division) where region.isActive {
            if let crease = PlayerCreaseLayout(
                division: region.frame,
                leadingMargin: region.margins.leading,
                trailingMargin: region.margins.trailing,
                stage: geo.size,
                coverSide: coverSide
            ) {
                return crease
            }
        }
        return nil
    }
}

private struct PlayerKeyResponderBridge: View {
    let presentation: PlayerPresentation
    let onEscape: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        PlayerKeyResponderHost(
            focusRevision: (presentation.panel?.hashValue ?? 0)
                &+ (presentation.popover?.hashValue ?? 0)
                &+ (model.isPlayerLocked ? 100 : 0)
                &+ (player.loadedItem != nil ? 200 : 0),
            canHandleArrows: !model.isPlayerLocked && player.loadedItem != nil,
            onEscape: onEscape,
            onArrow: { forward in
                AppCommandController(model: model).handlePlayerArrow(forward: forward)
            }
        )
    }
}

/// First-responder `UIViewController` inside `PlayerView` that intercepts
/// unmodified `Esc` (two-step inspector/popover → player dismissal) and, while
/// unlocked with a loaded book, unmodified `←` / `→` skip keys without
/// hijacking `UIFocusSystem` / Full Keyboard Access navigation, yielding
/// whenever a `UITextInput` control holds first responder.
struct PlayerKeyResponderHost: UIViewControllerRepresentable {
    let focusRevision: Int
    let canHandleArrows: Bool
    let onEscape: () -> Void
    let onArrow: (Bool) -> Bool

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.canHandleArrows = canHandleArrows
        controller.onEscape = onEscape
        controller.onArrow = onArrow
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.canHandleArrows = canHandleArrows
        controller.onEscape = onEscape
        controller.onArrow = onArrow
        controller.claimFirstResponderIfIdle()
    }

    final class Controller: UIViewController {
        var canHandleArrows = false
        var onEscape: () -> Void = {}
        var onArrow: (Bool) -> Bool = { _ in false }
        nonisolated(unsafe) private var focusObserver: NSObjectProtocol?

        override var canBecomeFirstResponder: Bool {
            !KeyboardInputMonitor.isTextInputActive()
        }

        override func loadView() {
            let passthrough = PassthroughView()
            passthrough.backgroundColor = .clear
            passthrough.isAccessibilityElement = false
            passthrough.onWindowMove = { [weak self] in
                self?.claimFirstResponderIfIdle()
            }
            view = passthrough
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            claimFirstResponderIfIdle()
            if focusObserver == nil {
                focusObserver = NotificationCenter.default.addObserver(
                    forName: UIFocusSystem.didUpdateNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.claimFirstResponderIfIdle()
                    }
                }
            }
        }

        deinit {
            if let focusObserver {
                NotificationCenter.default.removeObserver(focusObserver)
            }
        }

        func claimFirstResponderIfIdle() {
            if view.window != nil, !isFirstResponder, presentedViewController == nil, !KeyboardInputMonitor.isTextInputActive() {
                _ = becomeFirstResponder()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.view.window != nil,
                      !self.isFirstResponder,
                      self.presentedViewController == nil,
                      !KeyboardInputMonitor.isTextInputActive() else { return }
                _ = self.becomeFirstResponder()
            }
        }

        override var keyCommands: [UIKeyCommand]? {
            guard !KeyboardInputMonitor.isTextInputActive() else { return [] }
            let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleEscapeCommand))
            escape.wantsPriorityOverSystemBehavior = true
            guard canHandleArrows else { return [escape] }
            let left = UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handleLeftCommand))
            left.wantsPriorityOverSystemBehavior = false
            let right = UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleRightCommand))
            right.wantsPriorityOverSystemBehavior = false
            return [escape, left, right]
        }

        @objc private func handleEscapeCommand() { onEscape() }
        @objc private func handleLeftCommand() {
            guard canHandleArrows else { return }
            _ = onArrow(false)
        }
        @objc private func handleRightCommand() {
            guard canHandleArrows else { return }
            _ = onArrow(true)
        }
    }

    final class PassthroughView: UIView {
        var onWindowMove: (() -> Void)?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onWindowMove?() }
        }
    }
}

private struct InspectorPanel: View {
    let panel: PlayerPanel
    let keepsOpenOnSelect: Bool
    let onClose: () -> Void

    var body: some View {
        switch panel {
        case .chapters:
            ChaptersSheet(keepsOpenOnSelect: keepsOpenOnSelect, onClose: onClose)
        case .bookmarks:
            // At half height in compact width a sheet is glass, and this one
            // sits over the cover: a thicker material keeps a list of notes
            // readable whatever the cover's colours.
            BookmarksSheet(keepsOpenOnSelect: keepsOpenOnSelect, onClose: onClose)
                .presentationBackground(.thickMaterial)
        case .history:
            PositionHistorySheet(keepsOpenOnSelect: keepsOpenOnSelect, onClose: onClose)
        }
    }
}

private struct PlayerTopBar: View {
    let horizontalPadding: CGFloat
    let onHistory: () -> Void
    let dismiss: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        HStack {
            Button(action: dismiss) {
                Image(systemName: "chevron.down").font(.title3.weight(.semibold)).hitTarget()
            }
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(.highlight)
            .accessibilityLabel("Close player")
            .accessibilityIdentifier("player.dismiss")
            Spacer()
            LockButton()
            RoutePicker()
                .frame(width: 44, height: 44)
                .accessibilityLabel("Audio output")
            Menu {
                Button("Position History", systemImage: "clock.arrow.circlepath", action: onHistory)
                if let item = player.loadedItem {
                    PlayedMenuItems(item: item)
                    Button("Go to Book", systemImage: "book") { model.goToBook(item.id) }
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).hitTarget()
            }
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(.highlight, isEnabled: !model.isPlayerLocked)
            .accessibilityLabel("More")
            .accessibilityIdentifier("player.more")
            .disabled(model.isPlayerLocked)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, horizontalPadding)
        .padding(.top, Spacing.s)
    }
}

/// Player Lock: a tap locks. While locked only play/pause works, here and
/// on every remote, and the button spells out how to undo it: touch and
/// hold. A tap while locked repeats that as a toast.
private struct LockButton: View {
    @Environment(AppModel.self) private var model

    /// How long the hold to unlock is.
    static let holdDuration = 0.5

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: model.isPlayerLocked ? "lock.fill" : "lock.open")
                .font(.title3)
            if model.isPlayerLocked {
                Text("Hold to unlock")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .transition(.opacity)
            }
        }
        .foregroundStyle(model.isPlayerLocked ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .padding(.horizontal, model.isPlayerLocked ? Spacing.m : 0)
        .hitTarget()
        .background {
            if model.isPlayerLocked { Capsule().fill(.tint.opacity(0.15)) }
        }
        // Circle when unlocked (44×44), Capsule when locked ("Hold to unlock").
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
        // One gesture, so the tap and the hold cannot both fire or starve
        // each other: a hold wins, anything shorter is a tap.
        .gesture(
            LongPressGesture(minimumDuration: Self.holdDuration)
                .onEnded { _ in if model.isPlayerLocked { setLocked(false) } }
                .exclusively(before: TapGesture().onEnded {
                    if model.isPlayerLocked {
                        model.showToast("Touch and hold the lock to unlock")
                    } else {
                        setLocked(true)
                    }
                })
        )
        .accessibilityElement()
        .accessibilityLabel(model.isPlayerLocked ? "Player locked" : "Lock player")
        .accessibilityHint(model.isPlayerLocked ? "Touch and hold to unlock" : "Disables every control except play and pause")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { setLocked(!model.isPlayerLocked) }
        .accessibilityIdentifier("player.lock")
    }

    private func setLocked(_ locked: Bool) {
        withAnimation(.easeOut(duration: 0.2)) { model.isPlayerLocked = locked }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}

private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        return view
    }

    /// The picker draws itself in UIKit, so it is given the theme's
    /// colours here: the accent while routed elsewhere, the text colour
    /// otherwise.
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        let theme = context.environment.theme
        uiView.activeTintColor = theme.map { UIColor($0.accent.color) } ?? UIColor.tintColor
        uiView.tintColor = theme.map { UIColor($0.text.color) } ?? UIColor.label
    }
}

private struct PlayerCover: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CoverImage(url: player.coverURL, title: player.loadedItem?.title ?? "", cornerRadius: Radius.coverLarge)
            .shadow(color: .black.opacity(0.25), radius: 18, y: 10)
            .scaleEffect(player.isPlaying || reduceMotion ? 1 : 0.94)
            .animation(reduceMotion ? nil : .spring(duration: 0.4), value: player.isPlaying)
    }
}

private struct PlayerTitles: View {
    let leadingAligned: Bool
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        VStack(alignment: leadingAligned ? .leading : .center, spacing: Spacing.xs) {
            Text(player.loadedItem?.title ?? "")
                .font((leadingAligned ? Font.title2 : Font.title3).weight(.bold))
                .multilineTextAlignment(leadingAligned ? .leading : .center)
                .lineLimit(3)
            ChapterTitle(leadingAligned: leadingAligned)
        }
        .themedText()
        .frame(maxWidth: .infinity, alignment: leadingAligned ? .leading : .center)
        .accessibilityElement(children: .combine)
    }
}

/// Reads `currentTime` via the chapter, so it is its own leaf.
private struct ChapterTitle: View {
    let leadingAligned: Bool
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        Text(player.currentChapter?.title ?? player.loadedItem?.authorName ?? "")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(leadingAligned ? .leading : .center)
            .lineLimit(2)
    }
}

/// Shown whenever loading or streaming fails, cleared on retry or switching books.
private struct PlaybackErrorBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        if let error = player.lastError {
            HStack(spacing: Spacing.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let item = player.loadedItem {
                    Button("Retry") {
                        model.play(item)
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("player.retry")
                }
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.s)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.orange.opacity(0.14))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("player.error")
            .onAppear {
                UIAccessibility.post(notification: .announcement, argument: "Playback failed. \(error)")
            }
        }
    }
}

/// "Back to 3:12:04" for 15 seconds after a jump.
private struct UndoChip: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(PositionHistory.self) private var history

    var body: some View {
        if let offer = history.undoOffer, offer.itemID == player.loadedItem?.id {
            Button {
                player.undo(offer)
            } label: {
                Label("Back to \(TimeFormat.clock(offer.from))", systemImage: "arrow.uturn.backward")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.s)
            }
            .buttonStyle(.glass)
            .transition(.scale.combined(with: .opacity))
            .accessibilityHint("Returns to where you were before the \(offer.cause.label.lowercased())")
            .accessibilityIdentifier("player.undo")
            .onAppear {
                UIAccessibility.post(notification: .announcement, argument: "Jumped. Back to \(TimeFormat.clock(offer.from)) is available.")
            }
        }
    }
}

private struct TransportRow: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        HStack(spacing: Spacing.xxl) {
            let skipEnabled = !model.isPlayerLocked && player.state != .loading
            skipButton(
                label: "Skip back",
                symbolBase: "gobackward",
                seconds: Int(player.skipBackInterval),
                identifier: "player.skipBack",
                enabled: skipEnabled
            ) { player.skipBackward() }

            PlayPauseButton(size: .large)

            skipButton(
                label: "Skip forward",
                symbolBase: "goforward",
                seconds: Int(player.skipForwardInterval),
                identifier: "player.skipForward",
                enabled: skipEnabled
            ) { player.skipForward() }
        }
        .buttonStyle(.plain)
    }

    private func skipButton(
        label: String,
        symbolBase: String,
        seconds: Int,
        identifier: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: Self.symbol(symbolBase, seconds))
                .font(.system(size: 34, weight: .medium))
                .frame(width: 64, height: 64)
                .contentShape(.interaction, Rectangle())
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight, isEnabled: enabled)
        }
        .accessibilityLabel("\(label) \(seconds) seconds")
        .accessibilityIdentifier(identifier)
        .disabled(!enabled)
    }

    /// The numbered symbol when SF Symbols has one for the interval.
    static func symbol(_ base: String, _ seconds: Int) -> String {
        [5, 10, 15, 30, 45, 60, 75, 90].contains(seconds) ? "\(base).\(seconds)" : base
    }
}

/// Speed, sleep timer, chapters, bookmark. Stacks two by two at the
/// largest text sizes.
private struct ActionRow: View {
    @Bindable var presentation: PlayerPresentation
    let windowHeight: CGFloat
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    private func isOpen(_ target: PlayerPopover) -> Binding<Bool> {
        Binding(
            get: { presentation.popover == target },
            set: { if !$0, presentation.popover == target { presentation.popover = nil } }
        )
    }

    @ViewBuilder
    private func popoverContent<Content: View>(_ size: CGSize?, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: size?.width, height: size?.height)
            .presentationCompactAdaptation(horizontal: .sheet, vertical: .sheet)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .themed()
    }

    var body: some View {
        let isRegular = sizeClass == .regular
        let columns = typeSize.isAccessibilitySize ? 2 : 4

        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.s), count: columns), spacing: Spacing.m) {
            ActionButton(
                title: TimeFormat.speed(player.rate),
                systemImage: "gauge.with.dots.needle.50percent",
                identifier: "player.speed",
                isActive: presentation.popover == .speed
            ) {
                presentation.toggle(.speed)
            }
            .accessibilityLabel("Speed")
            .accessibilityValue(TimeFormat.speed(player.rate))
            .popover(isPresented: isOpen(.speed)) {
                popoverContent(PlayerPopover.speed.size(isRegular: isRegular, windowHeight: windowHeight)) {
                    SpeedSheet()
                }
            }

            SleepButton(isPopoverOpen: presentation.popover == .sleep) {
                presentation.toggle(.sleep)
            }
            .popover(isPresented: isOpen(.sleep)) {
                popoverContent(PlayerPopover.sleep.size(isRegular: isRegular, windowHeight: windowHeight)) {
                    SleepTimerSheet()
                }
            }

            ActionButton(
                title: "Chapters",
                systemImage: "list.bullet",
                identifier: "player.chapters",
                isActive: presentation.panel == .chapters
            ) {
                presentation.toggle(.chapters)
            }
            .disabled(player.chapters.isEmpty)

            BookmarksButton(isActive: presentation.panel == .bookmarks) {
                presentation.toggle(.bookmarks)
            }
        }
        .disabled(model.isPlayerLocked)
    }
}

/// Tap shows the bookmarks, where Add Bookmark is; touch and hold adds one
/// at once, as a shortcut for something the sheet always offers.
///
/// The touch is read by UIKit's own tap and long-press recognisers
/// (`TapOrHold`). Three ways of doing it in SwiftUI each failed in use: a
/// `Button` also fires when a long press is let go; the tap and long-press
/// gestures side by side make the long press wait for the tap to give up,
/// so a hold of 0.6 to 0.7 seconds opened the sheet; and a drag gesture
/// timing the touch kept a drag that began here from scrolling the player
/// or swiping it away. The recognisers do what the system's own controls
/// do: the hold fires while the finger is still down, a tap is a tap, and
/// a finger that moves hands the touch to the scroll view.
private struct BookmarksButton: View {
    let isActive: Bool
    let show: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.isEnabled) private var isEnabled
    @State private var isPressed = false

    var body: some View {
        VStack(spacing: Spacing.xs) {
            Image(systemName: isActive ? "bookmark.fill" : "bookmark").font(.title3)
            Text("Bookmarks").font(.caption.monospacedDigit()).multilineTextAlignment(.center)
        }
        .playerActionPill(isActive: isActive)
        // Dimmed while pressed, as the plain buttons beside it are.
        .opacity(isPressed ? 0.5 : (isEnabled ? 1 : 0.4))
        .overlay {
            TapOrHold(
                isEnabled: isEnabled,
                onTap: show,
                onHold: { model.addBookmarkHere() },
                onPressing: { isPressed = $0 }
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Bookmarks")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows this book's bookmarks. Touch and hold to add one now.")
        .accessibilityAction { if isEnabled { show() } }
        .accessibilityAction(named: "Add bookmark now") { if isEnabled { model.addBookmarkHere() } }
        .accessibilityIdentifier("player.bookmark")
    }
}

/// A clear view that tells a tap from a hold with UIKit's recognisers.
/// The hold fires once, half a second in, while the finger is down.
struct TapOrHold: UIViewRepresentable {
    let isEnabled: Bool
    let onTap: () -> Void
    let onHold: () -> Void
    let onPressing: (Bool) -> Void

    static func hoverStyle(isEnabled: Bool) -> UIHoverStyle {
        let style = UIHoverStyle(effect: .highlight, shape: .rect(cornerRadius: 12))
        style.isEnabled = isEnabled
        return style
    }

    func makeUIView(context: Context) -> Catcher {
        let view = Catcher()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.hoverStyle = Self.hoverStyle(isEnabled: isEnabled)
        let tap = UITapGestureRecognizer(target: view, action: #selector(Catcher.tapped))
        let hold = UILongPressGestureRecognizer(target: view, action: #selector(Catcher.held(_:)))
        hold.minimumPressDuration = 0.5
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(hold)
        return view
    }

    func updateUIView(_ view: Catcher, context: Context) {
        view.isUserInteractionEnabled = isEnabled
        view.hoverStyle = Self.hoverStyle(isEnabled: isEnabled)
        view.onTap = onTap
        view.onHold = onHold
        view.onPressing = onPressing
    }

    final class Catcher: UIView {
        var onTap: () -> Void = {}
        var onHold: () -> Void = {}
        var onPressing: (Bool) -> Void = { _ in }

        @objc func tapped() { onTap() }
        @objc func held(_ recogniser: UILongPressGestureRecognizer) {
            if recogniser.state == .began { onHold() }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesBegan(touches, with: event)
            onPressing(true)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesEnded(touches, with: event)
            onPressing(false)
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesCancelled(touches, with: event)
            onPressing(false)
        }
    }
}

private struct SleepButton: View {
    let isPopoverOpen: Bool
    let action: () -> Void
    @Environment(SleepTimer.self) private var timer

    var body: some View {
        let _ = timer.tickCount
        let label = timer.remaining.map { TimeFormat.clock($0) } ?? "Sleep"
        ActionButton(
            title: label,
            systemImage: timer.isActive ? "moon.zzz.fill" : "moon.zzz",
            identifier: "player.sleep",
            isActive: isPopoverOpen || timer.isActive,
            action: action
        )
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(timer.remaining.map { "\(TimeFormat.spoken($0)) left" } ?? "Off")
    }
}

private struct ActionButton: View {
    let title: String
    let systemImage: String
    let identifier: String
    let isActive: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: Spacing.xs) {
                Image(systemName: systemImage).font(.title3)
                Text(title).font(.caption.monospacedDigit()).multilineTextAlignment(.center)
            }
            .playerActionPill(isActive: isActive)
            .contentShape(.interaction, Rectangle())
            .contentShape(.hoverEffect, .rect(cornerRadius: 12))
            .hoverEffect(.highlight, isEnabled: isEnabled)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

private extension View {
    /// Shared active-pill styling for `ActionButton` and `BookmarksButton`.
    func playerActionPill(isActive: Bool) -> some View {
        foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .frame(maxWidth: .infinity, minHeight: 56)
            .background {
                if isActive {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.tint.opacity(0.14))
                }
            }
    }
}

/// "Up next: Title" with a ten-second countdown and Cancel; or why the
/// next book can't play.
private struct UpNextBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let countdown = model.upNextCountdown {
                HStack(spacing: Spacing.m) {
                    VStack(alignment: .leading) {
                        Text("Up next").font(.caption).foregroundStyle(.secondary)
                        Text(countdown.item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    Spacer()
                    Text(timerInterval: Date()...countdown.deadline, countsDown: true)
                        .font(.subheadline.monospacedDigit())
                        .frame(width: 44)
                    Button { model.playUpNextNow() } label: { Text("Play").onAccentLabel() }.buttonStyle(.glassProminent)
                    Button("Cancel") { model.cancelUpNextCountdown() }.buttonStyle(.glass)
                        .accessibilityIdentifier("player.upNextCancel")
                }
            } else if let message = model.upNextMessage {
                HStack {
                    Text(message).font(.subheadline)
                    Spacer()
                    Button("OK") { model.cancelUpNextCountdown() }.buttonStyle(.glass)
                }
            }
        }
        .padding(Spacing.l)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.card))
        .padding()
        .opacity(model.upNextCountdown == nil && model.upNextMessage == nil ? 0 : 1)
    }
}
