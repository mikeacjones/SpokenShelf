import AppIntents
import SwiftUI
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
        NowPlayingEntry(date: .now, snapshot: WidgetSnapshot(itemID: "x", title: "Pride and Prejudice", author: "Jane Austen",
                                                              progress: 0.4, timeLeft: 5400, isPlaying: false, updatedAt: .now))
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : NowPlayingEntry(date: .now, snapshot: .load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        // The app reloads the timeline when the book or play state changes.
        completion(Timeline(entries: [NowPlayingEntry(date: .now, snapshot: .load())], policy: .never))
    }
}

/// The current book, its progress and a play/pause button. Small and
/// medium.
struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.widgetKind, provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Now Listening")
        .description("Your current book, with play and pause.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct NowPlayingWidgetView: View {
    let entry: NowPlayingEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let s = entry.snapshot
        if s.itemID == nil {
            VStack(spacing: 6) {
                Image(systemName: "books.vertical").font(.title2)
                Text("Nothing playing").font(.caption)
            }
            .foregroundStyle(.secondary)
        } else if family == .systemSmall {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    cover.frame(width: 56, height: 56)
                    Spacer()
                    playButton
                }
                Spacer(minLength: 0)
                Text(s.title).font(.caption.weight(.semibold)).lineLimit(2)
                ProgressView(value: s.progress).tint(Color.accentColor)
            }
        } else {
            HStack(spacing: 14) {
                cover.frame(width: 110, height: 110)
                VStack(alignment: .leading, spacing: 6) {
                    Text(s.title).font(.headline).lineLimit(2)
                    Text(s.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    ProgressView(value: s.progress).tint(Color.accentColor)
                    HStack {
                        Text(Self.left(s.timeLeft)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        playButton
                    }
                }
            }
        }
    }

    private var cover: some View {
        Group {
            if let url = WidgetSnapshot.coverURL, let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .widgetAccentedRenderingMode(.accentedDesaturated)
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    private var playButton: some View {
        Button(intent: TogglePlaybackIntent()) {
            Image(systemName: entry.snapshot.isPlaying ? "pause.fill" : "play.fill")
                .font(.title3)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.snapshot.isPlaying ? "Pause" : "Play")
    }

    static func left(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(minutes)m left"
    }
}

/// Control Center and Action button: play/pause.
struct PlayPauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "tv.cruzjones.spokenshelf.control.playpause") {
            ControlWidgetButton(action: TogglePlaybackIntent()) {
                Label(WidgetSnapshot.load().isPlaying ? "Pause" : "Resume Listening",
                      systemImage: WidgetSnapshot.load().isPlaying ? "pause.fill" : "play.fill")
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
