import ShelfCore
import SwiftUI

/// Where a book stands as a download, in the corner of its cover or
/// beside its status: nothing when it is not on the device, a circle
/// filling as it downloads, and the arrow once it is all here. The
/// circle sits where the arrow will be.
struct DownloadBadge: View {
    let itemID: String
    /// On a cover the badge needs a ground to be seen against.
    let onCover: Bool
    @Environment(DownloadStore.self) private var downloads
    @ScaledMetric(relativeTo: .callout) private var size: CGFloat = 18

    var body: some View {
        if let record = downloads.record(for: itemID) {
            switch record.status {
            case .completed:
                if onCover {
                    Image(systemName: "arrow.down.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .tint)
                        .font(.callout)
                } else {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
                }
            case .queued, .downloading:
                ZStack {
                    if onCover { Circle().fill(.white) }
                    Circle().stroke(Color.accentColor.opacity(0.3), lineWidth: 2.5).padding(2)
                    // A sliver from the start, so a download that has only
                    // been asked for is already seen to be under way.
                    Circle().trim(from: 0, to: max(record.progress, 0.03))
                        .stroke(.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(2)
                        .animation(.easeOut(duration: 0.3), value: record.progress)
                }
                .frame(width: size, height: size)
                .accessibilityIdentifier("download.progress")
            case .paused:
                // On a cover, a white disc like a download's: a grey one,
                // see-through, was lost on a grey cover with no art.
                Image(systemName: "pause.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(onCover ? Color.gray : .white, onCover ? Color.white : .secondary)
                    .font(.callout)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .orange)
                    .font(.callout)
            }
        }
    }

    /// The same, in words.
    @MainActor
    static func spoken(_ record: DownloadRecord?) -> String? {
        guard let record else { return nil }
        switch record.status {
        case .completed: return "downloaded"
        case .queued, .downloading: return "downloading, \(Int(record.progress * 100)) percent"
        case .paused: return "download paused"
        case .failed: return "download failed"
        }
    }
}
