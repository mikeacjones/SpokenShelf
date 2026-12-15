import AppIntents
import SwiftUI
import UIKit
import WidgetKit

@main
struct SpokenShelfWidgets: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        PlayPauseControl()
        ResumeWithSleepTimerControl()
    }
}

struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(
            date: .now,
            snapshot: WidgetSnapshot(
                itemID: "preview-pride",
                title: "Pride and Prejudice",
                author: "Jane Austen",
                progress: 0.4,
                timeLeft: 5400,
                isPlaying: false,
                updatedAt: .now,
                chapterTitle: "Chapter 12",
                canSkip: true,
                skipBackSeconds: 15,
                skipForwardSeconds: 30,
                secondaryKind: .upNext,
                secondaryBooks: [
                    .init(id: "preview-emma", title: "Emma", author: "Jane Austen", progress: 0.25, timeLeft: 9900, hasCover: false),
                    .init(id: "preview-sense", title: "Sense and Sensibility", author: "Jane Austen", progress: 0, timeLeft: 14400, hasCover: false),
                    .init(id: "preview-persuasion", title: "Persuasion", author: "Jane Austen", progress: 0, timeLeft: 10800, hasCover: false),
                    .init(id: "preview-mansfield", title: "Mansfield Park", author: "Jane Austen", progress: 0, timeLeft: 18000, hasCover: false),
                ]
            )
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : NowPlayingEntry(date: .now, snapshot: WidgetSnapshot.load().at(.now)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        // The app reloads the timeline when the book, play state, chapter,
        // speed, controls, or queue changes. During steady playback, count
        // forward minute-by-minute without waking the widget extension.
        let snapshot = WidgetSnapshot.load()
        let now = Date()
        let entries = snapshot.moments(from: now).map { NowPlayingEntry(date: $0, snapshot: snapshot.at($0)) }
        completion(Timeline(entries: entries, policy: snapshot.isPlaying ? .atEnd : .never))
    }
}

/// The current book, playback controls, and prioritized Up Next / Continue /
/// Upcoming Chapters rows across small, medium, large, and iPad extra-large.
struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.widgetKind, provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Now Listening")
        .description("Your current book, playback controls, and what’s up next.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
    }
}

struct NowPlayingWidgetView: View {
    let entry: NowPlayingEntry
    @Environment(\.widgetFamily) private var family

    private var snapshot: WidgetSnapshot { entry.snapshot }

    private var heroWidgetURL: URL {
        if family == .systemSmall, snapshot.itemID == nil, let first = snapshot.secondaryBooks.first {
            return WidgetSnapshot.bookDeepLink(id: first.id)
        }
        return WidgetSnapshot.playerDeepLink
    }

    var body: some View {
        Group {
            if snapshot.isNothingPlaying {
                nothingPlayingView
            } else if snapshot.isReadyToResume {
                readyToResumeView
            } else {
                switch family {
                case .systemSmall:
                    smallActiveView
                case .systemMedium:
                    mediumActiveView
                case .systemLarge:
                    largeActiveView
                case .systemExtraLarge:
                    extraLargeActiveView
                default:
                    mediumActiveView
                }
            }
        }
        .widgetURL(heroWidgetURL)
    }

    // MARK: - Empty & Idle Ready to Resume

    private var nothingPlayingView: some View {
        VStack(spacing: 6) {
            Image(systemName: "books.vertical").font(.title2)
            Text("Nothing playing").font(.caption)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var readyToResumeView: some View {
        let books = snapshot.secondaryBooks
        switch family {
        case .systemSmall:
            if let first = books.first {
                VStack(alignment: .leading, spacing: 6) {
                    sectionHeader("Ready to resume")
                    queueCover(at: 0, hasCover: first.hasCover, cornerRadius: 8)
                        .frame(width: 48, height: 48)
                    Spacer(minLength: 0)
                    Text(first.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(2)
                    if first.progress > 0 {
                        ProgressView(value: first.progress).tint(Color.accentColor)
                    } else if first.timeLeft > 0 {
                        Text(WidgetSnapshot.shortDurationText(first.timeLeft))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        case .systemMedium:
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("Ready to resume")
                ViewThatFits(in: .vertical) {
                    if books.count >= 2 {
                        bookRowSlice(0..<2, coverSize: 38)
                    }
                    bookRowSlice(0..<min(1, books.count), coverSize: 38)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .systemExtraLarge:
            VStack(alignment: .leading, spacing: 10) {
                sectionHeader("Ready to resume")
                if books.count >= 2 {
                    let split = (books.count + 1) / 2
                    HStack(alignment: .top, spacing: 20) {
                        bookRowSlice(0..<split, coverSize: 42)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        Divider()
                        bookRowSlice(split..<books.count, coverSize: 42)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    bookRowSlice(0..<books.count, coverSize: 42)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        default:
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("Ready to resume")
                ViewThatFits(in: .vertical) {
                    if books.count >= 4 {
                        bookRowSlice(0..<4, coverSize: 38)
                    }
                    if books.count >= 3 {
                        bookRowSlice(0..<3, coverSize: 38)
                    }
                    bookRowSlice(0..<min(2, books.count), coverSize: 38)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: - Small & Medium Active

    private var smallActiveView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                primaryCover(cornerRadius: 8).frame(width: 56, height: 56)
                Spacer()
                playButton(size: 44, font: .title3)
            }
            Spacer(minLength: 0)
            Text(snapshot.title).font(.caption.weight(.semibold)).lineLimit(2)
            ProgressView(value: snapshot.progress).tint(Color.accentColor)
        }
    }

    private var mediumActiveView: some View {
        HStack(spacing: 14) {
            primaryCover(cornerRadius: 8).frame(width: 110, height: 110)
            VStack(alignment: .leading, spacing: 6) {
                Text(snapshot.title).font(.headline).lineLimit(2)
                Text(snapshot.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                ProgressView(value: snapshot.progress).tint(Color.accentColor)
                HStack {
                    Text(WidgetSnapshot.leftText(snapshot.timeLeft))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    playButton(size: 44, font: .title3)
                }
            }
        }
    }

    // MARK: - Large (.systemLarge) & Extra-Large (.systemExtraLarge) Active

    private var largeActiveView: some View {
        VStack(alignment: .leading, spacing: 8) {
            activeHeroHeader(coverSize: 72, cornerRadius: 10, spacing: 12, textSpacing: 2,
                             titleFont: .subheadline.weight(.semibold), authorFont: .caption, chapterFont: .caption2, chapterLineLimit: 1)
            activeProgressFooter(spacing: 5, rowSpacing: 8, buttonSize: 34, playFont: .body.weight(.semibold), skipFont: .subheadline)
            if snapshot.hasSecondaryItems {
                Divider()
                secondarySection(spacing: 6, maxRows: 3, coverSize: 34)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var extraLargeActiveView: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                activeHeroHeader(coverSize: 104, cornerRadius: 12, spacing: 14, textSpacing: 4,
                                 titleFont: .headline, authorFont: .subheadline, chapterFont: .caption, chapterLineLimit: 2)
                Spacer(minLength: 0)
                activeProgressFooter(spacing: 8, rowSpacing: 10, buttonSize: 40, playFont: .title3.weight(.semibold), skipFont: .body)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if snapshot.hasSecondaryItems {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    secondarySection(spacing: 8, maxRows: 4, coverSize: 38)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func activeHeroHeader(coverSize: CGFloat, cornerRadius: CGFloat, spacing: CGFloat, textSpacing: CGFloat,
                                  titleFont: Font, authorFont: Font, chapterFont: Font, chapterLineLimit: Int) -> some View {
        HStack(alignment: .top, spacing: spacing) {
            primaryCover(cornerRadius: cornerRadius).frame(width: coverSize, height: coverSize)
            VStack(alignment: .leading, spacing: textSpacing) {
                Text(snapshot.title).font(titleFont).lineLimit(2)
                if !snapshot.author.isEmpty {
                    Text(snapshot.author).font(authorFont).foregroundStyle(.secondary).lineLimit(1)
                }
                if let chapter = snapshot.chapterTitle, !chapter.isEmpty {
                    Text(chapter).font(chapterFont).foregroundStyle(.secondary).lineLimit(chapterLineLimit)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func activeProgressFooter(spacing: CGFloat, rowSpacing: CGFloat, buttonSize: CGFloat, playFont: Font, skipFont: Font) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            ProgressView(value: snapshot.progress).tint(Color.accentColor)
            HStack(spacing: rowSpacing) {
                Text(WidgetSnapshot.leftText(snapshot.timeLeft))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                transportRow(buttonSize: buttonSize, playFont: playFont, skipFont: skipFont)
            }
        }
    }

    private func secondarySection(spacing: CGFloat, maxRows: Int, coverSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            if let heading = snapshot.secondaryHeading { sectionHeader(heading) }
            ViewThatFits(in: .vertical) {
                if maxRows >= 4, snapshot.secondaryItemCount >= 4 { secondaryList(limit: 4, coverSize: coverSize) }
                if maxRows >= 3, snapshot.secondaryItemCount >= 3 { secondaryList(limit: 3, coverSize: coverSize) }
                secondaryList(limit: min(2, snapshot.secondaryItemCount), coverSize: coverSize)
            }
        }
    }

    // MARK: - Secondary Rows

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    @ViewBuilder
    private func secondaryList(limit: Int, coverSize: CGFloat) -> some View {
        if snapshot.secondaryKind == .upcomingChapters {
            chapterRowSlice(0..<min(limit, snapshot.upcomingChapters.count))
        } else {
            bookRowSlice(0..<min(limit, snapshot.secondaryBooks.count), coverSize: coverSize)
        }
    }

    private func bookRowSlice(_ range: Range<Int>, coverSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(range), id: \.self) { index in
                let book = snapshot.secondaryBooks[index]
                Link(destination: WidgetSnapshot.bookDeepLink(id: book.id)) {
                    HStack(spacing: 10) {
                        queueCover(at: index, hasCover: book.hasCover, cornerRadius: 6)
                            .frame(width: coverSize, height: coverSize)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(book.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !book.author.isEmpty {
                                Text(book.author)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        VStack(alignment: .trailing, spacing: 3) {
                            if book.timeLeft > 0 {
                                Text(
                                    book.progress > 0
                                        ? WidgetSnapshot.leftText(book.timeLeft)
                                        : WidgetSnapshot.shortDurationText(book.timeLeft)
                                )
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            if book.progress > 0 {
                                ProgressView(value: book.progress)
                                    .tint(Color.accentColor)
                                    .frame(width: 36)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func chapterRowSlice(_ range: Range<Int>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(range), id: \.self) { index in
                let chapter = snapshot.upcomingChapters[index]
                Link(destination: WidgetSnapshot.playerChaptersDeepLink) {
                    HStack(spacing: 8) {
                        Image(systemName: "list.bullet")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(chapter.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        if chapter.duration > 0 {
                            Text(WidgetSnapshot.shortDurationText(chapter.duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Covers & Transport

    private func primaryCover(cornerRadius: CGFloat) -> some View {
        coverThumbnail(url: WidgetSnapshot.coverURL, isPresent: true, cornerRadius: cornerRadius)
    }

    private func queueCover(at index: Int, hasCover: Bool, cornerRadius: CGFloat) -> some View {
        coverThumbnail(url: WidgetSnapshot.queueCoverURL(at: index), isPresent: hasCover, cornerRadius: cornerRadius)
    }

    private func coverThumbnail(url: URL?, isPresent: Bool, cornerRadius: CGFloat) -> some View {
        Group {
            if isPresent, let url, let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .widgetAccentedRenderingMode(.accentedDesaturated)
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.quaternary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
    }

    private func transportRow(buttonSize: CGFloat, playFont: Font, skipFont: Font) -> some View {
        HStack(spacing: 6) {
            if snapshot.canSkip {
                Button(intent: SkipBackIntent()) {
                    Image(systemName: WidgetSnapshot.skipSymbol(forward: false, seconds: snapshot.skipBackSeconds))
                        .font(skipFont)
                        .frame(width: buttonSize, height: buttonSize)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip back \(snapshot.skipBackSeconds) seconds")
            }

            playButton(size: buttonSize, font: playFont)

            if snapshot.canSkip {
                Button(intent: SkipForwardIntent()) {
                    Image(systemName: WidgetSnapshot.skipSymbol(forward: true, seconds: snapshot.skipForwardSeconds))
                        .font(skipFont)
                        .frame(width: buttonSize, height: buttonSize)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip forward \(snapshot.skipForwardSeconds) seconds")
            }
        }
    }

    private func playButton(size: CGFloat, font: Font) -> some View {
        Button(intent: TogglePlaybackIntent()) {
            Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
                .font(font)
                .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(snapshot.isPlaying ? "Pause" : "Play")
    }
}

/// Control Center and Action button: play/pause.
struct PlayPauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "tv.cruzjones.spokenshelf.control.playpause") {
            let isPlaying = WidgetSnapshot.load().isPlaying
            ControlWidgetButton(action: TogglePlaybackIntent()) {
                Label(isPlaying ? "Pause" : "Resume Listening",
                      systemImage: isPlaying ? "pause.fill" : "play.fill")
            }
        }
        .displayName("Play or Pause Audiobook")
    }
}

/// Bedtime: resume and start the default sleep timer.
struct ResumeWithSleepTimerControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "tv.cruzjones.spokenshelf.control.sleep") {
            ControlWidgetButton(action: ResumeWithSleepTimerIntent()) {
                Label("Resume with Sleep Timer", systemImage: "moon.zzz.fill")
            }
        }
        .displayName("Resume with Sleep Timer")
    }
}
