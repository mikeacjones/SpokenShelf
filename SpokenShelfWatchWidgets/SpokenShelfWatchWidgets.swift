import SwiftUI
import WidgetKit

/// The watch's widget: the book being listened to, on the Smart Stack
/// and as a complication. A tap opens the app and carries on listening.
@main
struct SpokenShelfWatchWidgets: WidgetBundle {
    var body: some Widget {
        NowListeningWidget()
    }
}

struct NowListeningEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchWidgetSnapshot
    var relevance: TimelineEntryRelevance? {
        // Up the Smart Stack while a book is playing; present, lower
        // down, when one is waiting; out of the way with nothing loaded.
        guard snapshot.bookID != nil else { return TimelineEntryRelevance(score: 0) }
        return TimelineEntryRelevance(score: snapshot.isPlaying ? 100 : 20)
    }
}

struct NowListeningProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowListeningEntry {
        NowListeningEntry(date: .now, snapshot: WatchWidgetSnapshot(bookID: "x", title: "Pride and Prejudice", author: "Jane Austen",
                                                                    progress: 0.4, timeLeft: 5400, isPlaying: false))
    }

    func getSnapshot(in context: Context, completion: @escaping (NowListeningEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : NowListeningEntry(date: .now, snapshot: WatchWidgetSnapshot.load().at(.now)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowListeningEntry>) -> Void) {
        // The app writes a new snapshot and reloads the timeline when
        // the book changes, starts, stops or jumps. In between, a
        // playing book is counted forward here, a minute at a time: the
        // app may not be running, and a player is quiet while it plays.
        let snapshot = WatchWidgetSnapshot.load()
        let now = Date()
        let entries = snapshot.moments(from: now).map { NowListeningEntry(date: $0, snapshot: snapshot.at($0)) }
        completion(Timeline(entries: entries, policy: snapshot.isPlaying ? .atEnd : .never))
    }
}

struct NowListeningWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetSnapshot.kind, provider: NowListeningProvider()) { entry in
            NowListeningView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(WatchWidgetSnapshot.resumeURL)
        }
        .configurationDisplayName("Now Listening")
        .description("Your current book. Tap to carry on listening.")
        .supportedFamilies([.accessoryRectangular, .accessoryCircular, .accessoryCorner, .accessoryInline])
    }
}

struct NowListeningView: View {
    let snapshot: WatchWidgetSnapshot
    @Environment(\.widgetFamily) private var family

    private var glyph: String { snapshot.isPlaying ? "pause.fill" : "play.fill" }

    /// "2h 5m left", "12m left".
    private var left: String {
        let minutes = Int((snapshot.timeLeft / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(max(minutes, 1))m left"
    }

    private var spoken: String {
        snapshot.bookID == nil ? "SpokenShelf, nothing playing" : "\(snapshot.title), \(left), \(snapshot.isPlaying ? "playing" : "paused")"
    }

    var body: some View {
        Group {
            if snapshot.bookID == nil {
                empty
            } else {
                switch family {
                case .accessoryRectangular: rectangular
                case .accessoryCircular: circular
                case .accessoryCorner: corner
                default: Text("\(Image(systemName: glyph)) \(snapshot.title)")
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    @ViewBuilder private var empty: some View {
        switch family {
        case .accessoryRectangular:
            Label("Nothing playing", systemImage: "books.vertical")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .accessoryInline:
            Text("SpokenShelf")
        default:
            Image(systemName: "books.vertical")
                .widgetAccentable()
        }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: glyph)
                    .font(.caption2)
                    .widgetAccentable()
                Text(snapshot.title)
                    .font(.headline)
                    .lineLimit(1)
            }
            Text(left)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            ProgressView(value: snapshot.progress)
                .tint(.accentColor)
                .widgetAccentable()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var circular: some View {
        Gauge(value: snapshot.progress) {
            Image(systemName: glyph)
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .widgetAccentable()
    }

    private var corner: some View {
        Image(systemName: glyph)
            .font(.title3)
            .widgetAccentable()
            .widgetLabel {
                ProgressView(value: snapshot.progress)
            }
    }
}
