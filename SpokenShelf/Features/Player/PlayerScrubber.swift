import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// Scoped to the current chapter by default, with a thin whole-book line
/// and "time left in book" beneath. The two-segment control between the
/// times says which the bar covers and switches it (the same setting as in
/// Settings); a segmented control, because a button naming the current
/// scope read as an action. Dragging shows a large readout and seeks once,
/// on release.
struct PlayerScrubber: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.listeningTime) private var time
    @State private var dragFraction: Double?
    @State private var isHovering = false
    private static let scopeWidth: CGFloat = 168

    /// Capsule height: 6pt idle, 8pt on pointer hover when interactive
    /// (unlocked and not loading), 10pt while actively dragging.
    static func trackHeight(isDragging: Bool, isHovering: Bool, isInteractive: Bool) -> CGFloat {
        if isDragging { return 10 }
        if isInteractive && isHovering { return 8 }
        return 6
    }

    var body: some View {
        let range = ScrubberRange.make(scope: settings.scrubberScope, chapter: player.currentChapter, duration: player.duration)
        let position = dragFraction.map { range.time(at: $0) } ?? player.currentTime
        let fraction = range.fraction(of: position)
        let partOfBook = range.isPartOfBook(duration: player.duration)
        let hasScope = player.currentChapter != nil
        // At the accessibility text sizes the two times need the whole
        // row, so the scope control goes on a row of its own beneath.
        let stacked = typeSize.isAccessibilitySize
        // Elapsed is a position and stays in book time; what is left is a
        // duration and follows the time setting.
        let itemID = player.loadedItem?.id
        let left = time.duration(max(range.end - position, 0), itemID: itemID)

        VStack(spacing: Spacing.s) {
            if let dragFraction {
                Text(TimeFormat.clock(range.time(at: dragFraction)))
                    .font(.system(.largeTitle, design: .rounded).monospacedDigit().weight(.semibold))
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
            VStack(spacing: Spacing.s) {
                let isInteractive = !model.isPlayerLocked && player.state != .loading
                let trackHeight = Self.trackHeight(
                    isDragging: dragFraction != nil,
                    isHovering: isHovering,
                    isInteractive: isInteractive
                )
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.25)).frame(height: trackHeight)
                        Capsule().fill(.tint).frame(width: max(geo.size.width * fraction, 6), height: trackHeight)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        let hovering: Bool
                        switch phase {
                        case .active: hovering = isInteractive
                        case .ended: hovering = false
                        }
                        if hovering != isHovering {
                            withAnimation(.easeOut(duration: 0.12)) { isHovering = hovering }
                        }
                    }
                    .onChange(of: isInteractive) { _, interactive in
                        if !interactive, isHovering { isHovering = false }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard isInteractive else { return }
                                withAnimation(.easeOut(duration: 0.1)) {
                                    dragFraction = min(max(value.location.x / max(geo.size.width, 1), 0), 1)
                                }
                            }
                            .onEnded { _ in
                                guard let final = dragFraction else { return }
                                // Exactly one seek, on release.
                                player.seek(to: range.time(at: final), cause: .scrub)
                                withAnimation(.easeOut(duration: 0.15)) { dragFraction = nil }
                            }
                    )
                }
                .frame(height: 32)

                HStack(spacing: 0) {
                    Text(TimeFormat.clock(position - range.start))
                        .fixedSize()
                    Spacer(minLength: Spacing.xs)
                    // Room for the scope control, which is laid over this row so
                    // that it stays a control of its own for assistive tech.
                    if hasScope, !stacked { Color.clear.frame(width: Self.scopeWidth, height: 44) }
                    Spacer(minLength: Spacing.xs)
                    Text(TimeFormat.remaining(left))
                        .fixedSize()
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                // A time is never broken across lines.
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                // A drag that misses the bar by a few points and starts on
                // the times must not reach the player's own dismiss gesture
                // and close it.
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 6))
                if hasScope, stacked { Color.clear.frame(height: 44) }
            }
            // The bar and its two times are one adjustable element.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(partOfBook ? "Chapter position" : "Position")
            // Time left in the book is read by the line beneath when the
            // bar covers a chapter, and is the bar's own remainder when it
            // covers the book: said once either way.
            .accessibilityValue("\(TimeFormat.spoken(position - range.start)) in, \(TimeFormat.spoken(left)) left\(time.note(for: itemID).map { " \($0)" } ?? "")")
            .accessibilityAdjustableAction { direction in
                guard !model.isPlayerLocked, player.state != .loading else { return }
                switch direction {
                case .increment: player.seek(to: range.clamp(player.currentTime + player.skipForwardInterval), cause: .scrub)
                case .decrement: player.seek(to: range.clamp(player.currentTime - player.skipBackInterval), cause: .scrub)
                @unknown default: break
                }
            }
            .accessibilityAction(named: settings.scrubberScope == .chapter ? "Show whole book" : "Show chapter") { toggleScope() }
            .accessibilityIdentifier("player.scrubber")
            .overlay(alignment: .bottom) {
                // Only a book with chapters has two things to show.
                if hasScope {
                    Picker("Progress bar shows", selection: scopeBinding) {
                        Text("Chapter").tag(ScrubberScope.chapter)
                        Text("Book").tag(ScrubberScope.book)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: stacked ? 320 : Self.scopeWidth)
                    .frame(minHeight: 44)
                    .disabled(model.isPlayerLocked)
                    .accessibilityLabel("Progress bar shows")
                    .accessibilityIdentifier("player.scope")
                }
            }

            if partOfBook {
                BookProgressLine()
            } else if let note = time.note(for: itemID) {
                // With no book line to carry it, say that the time left is
                // not book time.
                Text("Time left \(note)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var scopeBinding: Binding<ScrubberScope> {
        Binding(get: { settings.scrubberScope }, set: { new in
            guard !model.isPlayerLocked else { return }
            withAnimation(.easeOut(duration: 0.2)) { settings.scrubberScope = new }
        })
    }

    private func toggleScope() {
        guard !model.isPlayerLocked else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            settings.scrubberScope = settings.scrubberScope == .chapter ? .book : .chapter
        }
    }
}

private struct BookProgressLine: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(\.listeningTime) private var time

    var body: some View {
        VStack(spacing: Spacing.xs) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(Color.secondary.opacity(0.7)).frame(width: geo.size.width * player.progress)
                }
            }
            .frame(height: 2)
            let itemID = player.loadedItem?.id
            let left = time.duration(player.bookTimeLeft, itemID: itemID)
            let note = time.note(for: itemID).map { " \($0)" } ?? ""
            Text(TimeFormat.left(left) + " in book" + note)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("\(TimeFormat.spoken(left)) left in book\(note)")
        }
        .padding(.top, Spacing.xs)
    }
}
