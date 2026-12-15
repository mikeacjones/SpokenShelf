import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// The system bottom accessory while a book is loaded: cover, title, a
/// thin progress line and play/pause; in the inline placement (tab bar
/// minimised) just cover, title and play/pause. After a jump it briefly
/// offers the undo, as a button beside the title.
struct MiniPlayer: View {
    let transition: Namespace.ID

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(PositionHistory.self) private var history
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        HStack(spacing: Spacing.m) {
            CoverImage(url: player.coverURL, title: player.loadedItem?.title ?? "", cornerRadius: 6)
                .frame(width: placement == .inline ? 28 : 36, height: placement == .inline ? 28 : 36)
                .matchedTransitionSource(id: "player-cover", in: transition)

            VStack(alignment: .leading, spacing: 2) {
                Text(player.loadedItem?.title ?? "")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if placement != .inline {
                    MiniStatusLine()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // After a jump, the way back is a button of its own beside the
            // title, drawn as one: the rest of the bar still opens the
            // player, so a tap never does one thing or the other by luck.
            if let offer = history.undoOffer, offer.itemID == player.loadedItem?.id, !model.isPlayerPresented {
                Button {
                    player.undo(offer)
                } label: {
                    Label(TimeFormat.clock(offer.from), systemImage: "arrow.uturn.backward")
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .padding(.horizontal, Spacing.s)
                        .frame(minHeight: 32)
                        .background(Capsule().fill(Color.secondary.opacity(0.18)))
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .frame(minHeight: 44)
                        .contentShape(.interaction, Rectangle())
                        // The time is the point of it: the title gives
                        // way, never this.
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .accessibilityShowsLargeContentViewer {
                    Label("Back to \(TimeFormat.clock(offer.from))", systemImage: "arrow.uturn.backward")
                }
                .accessibilityLabel("Back to \(TimeFormat.clock(offer.from))")
                .accessibilityIdentifier("mini.undo")
            }

            PlayPauseButton(size: .mini)
        }
        .padding(.horizontal, Spacing.m)
        // The bar is the system's and does not grow, as a tab bar does
        // not: its text stops growing where it would no longer fit, and
        // the largest sizes get the large content viewer on a long press.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .overlay(alignment: .bottom) {
            if placement != .inline {
                MiniProgressLine().padding(.horizontal, Spacing.l)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { model.isPlayerPresented = true }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Open player") { model.isPlayerPresented = true }
        .accessibilityIdentifier("mini.player")
    }
}

/// Playback error, download progress, sleep timer or author, under the title.
private struct MiniStatusLine: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(DownloadStore.self) private var downloads
    @Environment(SleepTimer.self) private var sleepTimer

    var body: some View {
        Group {
            if let error = player.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("mini.error")
            } else if let item = player.loadedItem, let record = downloads.record(for: item.id), record.isActive {
                Text("Downloading \(Int(record.progress * 100))%")
                    .foregroundStyle(.secondary)
            } else if sleepTimer.isActive, let remaining = sleepTimer.remaining {
                let _ = sleepTimer.tickCount
                Label(TimeFormat.clock(remaining), systemImage: "moon.zzz")
                    .foregroundStyle(.secondary)
            } else {
                Text(player.loadedItem?.authorName ?? "")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .lineLimit(1)
    }
}

/// Reads `currentTime`, so only this leaf re-renders twice a second. Covers
/// the chapter or the whole book, as the player's bar does.
private struct MiniProgressLine: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        let range = ScrubberRange.make(scope: settings.scrubberScope, chapter: player.currentChapter, duration: player.duration)
        GeometryReader { geo in
            Capsule()
                .fill(.tint)
                .frame(width: geo.size.width * range.fraction(of: player.currentTime), height: 2)
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}

/// Play/pause/retry wherever it appears. Reads only `state` and `lastError`.
struct PlayPauseButton: View {
    enum Size { case mini, large }
    let size: Size

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    private var isFailed: Bool {
        if case .failed = player.state { return true }
        return false
    }

    var body: some View {
        Button {
            model.togglePlayPause()
        } label: {
            Group {
                if player.state == .loading {
                    ProgressView()
                } else if isFailed {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(.orange)
                        .contentTransition(.symbolEffect(.replace))
                } else {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .font(size == .mini ? .title3 : .system(size: 44, weight: .semibold))
            .frame(width: size == .mini ? 44 : 88, height: size == .mini ? 44 : 88)
            .contentShape(.interaction, Rectangle())
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(size == .mini ? .highlight : .lift, isEnabled: player.state != .loading)
        }
        .buttonStyle(.plain)
        .disabled(player.state == .loading)
        .accessibilityLabel(player.isPlaying ? "Pause" : (isFailed ? "Retry playback" : "Play"))
        .accessibilityValue(player.lastError ?? player.loadedItem?.title ?? "")
        .accessibilityIdentifier(size == .mini ? "mini.playPause" : "player.playPause")
    }
}
