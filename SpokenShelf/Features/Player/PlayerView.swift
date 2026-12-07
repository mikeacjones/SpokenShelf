import ShelfCore
import SwiftUI
import AVKit

/// The player. Only the scrubber and the time labels read `currentTime`,
/// so the rest of the screen doesn't re-render twice a second.
struct PlayerView: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var sheet: PlayerSheet?

    var body: some View {
        GeometryReader { geo in
            let wide = sizeClass == .regular || geo.size.width / max(geo.size.height, 1) > 0.8
            VStack(spacing: 0) {
                PlayerTopBar(sheet: $sheet, dismiss: { dismiss() })
                if wide {
                    HStack(alignment: .center, spacing: Spacing.xxl) {
                        PlayerCover()
                            .frame(maxWidth: min(geo.size.width * 0.42, geo.size.height * 0.8))
                        controls
                            .frame(maxWidth: 520)
                    }
                    .padding(.horizontal, Spacing.xl)
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: Spacing.xl) {
                            // Sized to leave room for the controls on short
                            // or near-square screens (iPhone Duo folded).
                            PlayerCover()
                                .frame(maxWidth: min(geo.size.width - 2 * Spacing.xl, CoverSize.player, max(geo.size.height - 520, 140)))
                                .padding(.top, Spacing.m)
                            controls
                        }
                        .padding(.horizontal, Spacing.xl)
                        .padding(.bottom, Spacing.xl)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .themedOpaqueBackground()
        .overlay(alignment: .bottom) { UpNextBanner() }
        // The shell's toast is underneath this cover, so the player shows
        // its own, below the top bar: over it, the toast would sit on the
        // lock it is telling the user to hold.
        .overlay(alignment: .top) { ToastView().padding(.top, 60) }
        .sheet(item: $sheet) { which in
            Group {
                switch which {
                case .speed: SpeedSheet().presentationDetents([.medium, .large])
                case .sleep: SleepTimerSheet().presentationDetents([.medium, .large])
                case .chapters: ChaptersSheet()
                case .bookmarks:
                    // At half height a sheet is glass, and this one sits over
                    // the cover: a thicker material keeps a list of notes
                    // readable whatever the cover's colours.
                    BookmarksSheet()
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                        .presentationBackground(.thickMaterial)
                case .history: PositionHistorySheet()
                }
            }
            .themed()
        }
    }

    private var controls: some View {
        VStack(spacing: Spacing.xl) {
            PlayerTitles()
            PlaybackErrorBanner()
            VStack(spacing: Spacing.s) {
                UndoChip()
                PlayerScrubber()
            }
            TransportRow()
            ActionRow(sheet: $sheet)
        }
        .disabled(player.loadedItem == nil)
    }
}

enum PlayerSheet: String, Identifiable {
    case speed, sleep, chapters, bookmarks, history
    var id: String { rawValue }
}

private struct PlayerTopBar: View {
    @Binding var sheet: PlayerSheet?
    let dismiss: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        HStack {
            Button(action: dismiss) {
                Image(systemName: "chevron.down").font(.title3.weight(.semibold)).hitTarget()
            }
            .accessibilityLabel("Close player")
            .accessibilityIdentifier("player.dismiss")
            Spacer()
            LockButton()
            RoutePicker()
                .frame(width: 44, height: 44)
                .accessibilityLabel("Audio output")
            Menu {
                Button("Position History", systemImage: "clock.arrow.circlepath") { sheet = .history }
                if let item = player.loadedItem {
                    PlayedMenuItems(item: item)
                    Button("Go to Book", systemImage: "book") { model.goToBook(item.id) }
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).hitTarget()
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("player.more")
            .disabled(model.isPlayerLocked)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Spacing.m)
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
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        VStack(spacing: Spacing.xs) {
            Text(player.loadedItem?.title ?? "")
                .font(.title3.weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(3)
            ChapterTitle()
        }
        .themedText()
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Reads `currentTime` via the chapter, so it is its own leaf.
private struct ChapterTitle: View {
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        Text(player.currentChapter?.title ?? player.loadedItem?.authorName ?? "")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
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
            Button {
                player.skipBackward()
            } label: {
                Image(systemName: Self.symbol("gobackward", Int(player.skipBackInterval)))
                    .font(.system(size: 34, weight: .medium))
                    .frame(width: 64, height: 64)
            }
            .accessibilityLabel("Skip back \(Int(player.skipBackInterval)) seconds")
            .accessibilityIdentifier("player.skipBack")
            .disabled(model.isPlayerLocked || player.state == .loading)

            PlayPauseButton(size: .large)

            Button {
                player.skipForward()
            } label: {
                Image(systemName: Self.symbol("goforward", Int(player.skipForwardInterval)))
                    .font(.system(size: 34, weight: .medium))
                    .frame(width: 64, height: 64)
            }
            .accessibilityLabel("Skip forward \(Int(player.skipForwardInterval)) seconds")
            .accessibilityIdentifier("player.skipForward")
            .disabled(model.isPlayerLocked || player.state == .loading)
        }
        .buttonStyle(.plain)
    }

    /// The numbered symbol when SF Symbols has one for the interval.
    static func symbol(_ base: String, _ seconds: Int) -> String {
        [5, 10, 15, 30, 45, 60, 75, 90].contains(seconds) ? "\(base).\(seconds)" : base
    }
}

/// Speed, sleep timer, chapters, bookmark. Stacks two by two at the
/// largest text sizes.
private struct ActionRow: View {
    @Binding var sheet: PlayerSheet?
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = typeSize.isAccessibilitySize ? 2 : 4
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.s), count: columns), spacing: Spacing.m) {
            ActionButton(title: TimeFormat.speed(player.rate), systemImage: "gauge.with.dots.needle.50percent", identifier: "player.speed") {
                sheet = .speed
            }
            .accessibilityLabel("Speed")
            .accessibilityValue(TimeFormat.speed(player.rate))

            SleepButton { sheet = .sleep }

            ActionButton(title: "Chapters", systemImage: "list.bullet", identifier: "player.chapters") { sheet = .chapters }
                .disabled(player.chapters.isEmpty)

            BookmarksButton { sheet = .bookmarks }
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
    let show: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.isEnabled) private var isEnabled
    @State private var isPressed = false

    var body: some View {
        VStack(spacing: Spacing.xs) {
            Image(systemName: "bookmark").font(.title3)
            Text("Bookmarks").font(.caption.monospacedDigit()).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 56)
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
private struct TapOrHold: UIViewRepresentable {
    let isEnabled: Bool
    let onTap: () -> Void
    let onHold: () -> Void
    let onPressing: (Bool) -> Void

    func makeUIView(context: Context) -> Catcher {
        let view = Catcher()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        let tap = UITapGestureRecognizer(target: view, action: #selector(Catcher.tapped))
        let hold = UILongPressGestureRecognizer(target: view, action: #selector(Catcher.held(_:)))
        hold.minimumPressDuration = 0.5
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(hold)
        return view
    }

    func updateUIView(_ view: Catcher, context: Context) {
        view.isUserInteractionEnabled = isEnabled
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
    let action: () -> Void
    @Environment(SleepTimer.self) private var timer

    var body: some View {
        let _ = timer.tickCount
        let label = timer.remaining.map { TimeFormat.clock($0) } ?? "Sleep"
        ActionButton(title: label, systemImage: timer.isActive ? "moon.zzz.fill" : "moon.zzz", identifier: "player.sleep", action: action)
            .accessibilityLabel("Sleep timer")
            .accessibilityValue(timer.remaining.map { "\(TimeFormat.spoken($0)) left" } ?? "Off")
    }
}

private struct ActionButton: View {
    let title: String
    let systemImage: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: Spacing.xs) {
                Image(systemName: systemImage).font(.title3)
                Text(title).font(.caption.monospacedDigit()).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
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
