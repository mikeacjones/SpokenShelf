import ShelfCore
import SwiftUI

/// The downloads that are not finished yet, as one thing to show: how far
/// along they are together, and what state they are in.
struct DownloadsInProgress: Equatable {
    enum State: Equatable {
        /// At least one is transferring or waiting its turn.
        case downloading
        /// None is moving and at least one has failed.
        case failed
        /// None is moving; all are paused.
        case paused
    }

    let records: [DownloadRecord]

    /// Every download that is not complete, oldest first.
    init(_ all: [DownloadRecord]) {
        records = all.filter { $0.status != .completed }.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }

    var isEmpty: Bool { records.isEmpty }

    var state: State {
        if records.contains(where: \.isActive) { return .downloading }
        return records.contains { $0.status == .failed } ? .failed : .paused
    }

    /// Through all of them together, 0 to 1: by size where every size is
    /// known, so a large book counts for more than a small one; else the
    /// average of each one's own progress.
    var progress: Double {
        guard !records.isEmpty else { return 0 }
        let sizes = records.compactMap(\.totalBytes)
        if sizes.count == records.count, sizes.allSatisfy({ $0 > 0 }) {
            let total = sizes.reduce(0, +)
            let done = records.reduce(Int64(0)) { $0 + min($1.downloadedBytes, $1.totalBytes ?? 0) }
            return min(max(Double(done) / Double(total), 0), 1)
        }
        return min(max(records.reduce(0) { $0 + $1.progress } / Double(records.count), 0), 1)
    }

    /// "2 downloading", "1 paused", "1 failed", for VoiceOver.
    var spoken: String {
        let count = records.count
        switch state {
        case .downloading: return "\(count) downloading, \(Int((progress * 100).rounded())) percent"
        case .failed: return count == 1 ? "1 download failed" : "\(count) downloads not finished, some failed"
        case .paused: return count == 1 ? "1 download paused" : "\(count) downloads paused"
        }
    }

    /// How long a transfer may bring nothing in before its line says so.
    static let quietTime: TimeInterval = 20

    /// One download's line under its title.
    ///
    /// - Parameter quietFor: how long it has been since anything came
    ///   in, for one that is transferring. A server that cannot be
    ///   reached fails nothing for minutes: the system keeps waiting.
    static func detail(_ record: DownloadRecord, quietFor: TimeInterval = 0) -> String {
        let done = ByteCountFormatter.string(fromByteCount: record.downloadedBytes, countStyle: .file)
        let size = record.totalBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let amount = size.map { "\(done) of \($0)" } ?? done
        switch record.status {
        case .queued:
            // Waiting to try again says why; waiting its turn does not need to.
            if let reason = record.lastError, !reason.isEmpty { return "Trying again · \(reason)" }
            return record.downloadedBytes > 0 ? "Waiting · \(amount)" : "Waiting"
        case .downloading:
            // Every file is with the system from the start, which runs a
            // few at a time: a book with nothing in yet is waiting its turn.
            if record.downloadedBytes == 0 { return "Waiting" }
            return quietFor >= quietTime ? "Nothing coming in · \(amount)" : amount
        case .paused: return "Paused · \(amount)"
        case .failed: return record.lastError.map { "Failed: \($0)" } ?? "Failed"
        case .completed: return size ?? done
        }
    }
}

/// Home's sign that books are downloading: a ring filling as they come
/// in. A tap opens the list of them. The list is presented by the
/// screen, not from here: this goes away when the last download ends,
/// and would take an open list with it.
struct DownloadsIndicator: View {
    @Environment(DownloadStore.self) private var downloads
    @Binding var isShowingList: Bool

    var body: some View {
        let inProgress = DownloadsInProgress(Array(downloads.records.values))
        if !inProgress.isEmpty {
            Button { isShowingList = true } label: {
                ZStack {
                    Circle().stroke(Color.accentColor.opacity(0.25), lineWidth: 2.5)
                    Circle().trim(from: 0, to: max(inProgress.progress, 0.03))
                        .stroke(inProgress.state == .failed ? Color.orange : Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.3), value: inProgress.progress)
                    Image(systemName: glyph(inProgress.state))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(inProgress.state == .failed ? Color.orange : Color.accentColor)
                }
                .frame(width: 24, height: 24)
            }
            .accessibilityLabel("Downloads")
            .accessibilityValue(inProgress.spoken)
            .accessibilityIdentifier("home.downloads")
        }
    }

    private func glyph(_ state: DownloadsInProgress.State) -> String {
        switch state {
        case .downloading: "arrow.down"
        case .paused: "pause.fill"
        case .failed: "exclamationmark"
        }
    }
}

/// What is downloading: each book with how far it is, and a way to hold
/// it, carry on, or give it up.
struct DownloadsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(DownloadStore.self) private var downloads
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let inProgress = DownloadsInProgress(Array(downloads.records.values))
        NavigationStack {
            ThemedList {
                if inProgress.isEmpty {
                    ContentUnavailableView("Nothing Downloading", systemImage: "checkmark.circle",
                                           description: Text("Downloaded books are in the Library, under Downloads."))
                }
                ForEach(inProgress.records) { record in
                    DownloadRow(record: record)
                }
                .onDelete { offsets in offsets.map { inProgress.records[$0].id }.forEach(model.cancelDownload) }
            }
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !inProgress.isEmpty {
                        if inProgress.state == .downloading {
                            Button("Pause All") { model.pauseAllDownloads() }
                                .accessibilityIdentifier("downloads.pauseAll")
                        } else {
                            Button("Resume All") { model.resumeAllDownloads() }
                                .accessibilityIdentifier("downloads.resumeAll")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("downloads.sheet")
    }
}

private struct DownloadRow: View {
    let record: DownloadRecord
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    /// When anything last came in for this book, as seen from here.
    @State private var lastMoved = Date()

    var body: some View {
        // At the accessibility sizes the text needs the row's whole
        // width, so the buttons go beneath it.
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s)) : AnyLayout(HStackLayout(spacing: Spacing.m))
        layout {
            VStack(alignment: .leading, spacing: 4) {
                Text(record.title).lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                ProgressView(value: record.progress)
                    .tint(record.status == .failed ? .orange : .accentColor)
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    Text(DownloadsInProgress.detail(record, quietFor: context.date.timeIntervalSince(lastMoved)))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(record.status == .failed ? Color.orange : Color.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? 5 : 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityValue("\(Int((record.progress * 100).rounded())) percent")
            HStack(spacing: Spacing.m) {
                Button {
                    if record.isActive { model.pauseDownload(id: record.id) } else { model.resumeDownload(id: record.id) }
                } label: {
                    Image(systemName: record.isActive ? "pause.circle" : (record.status == .failed ? "arrow.clockwise.circle" : "play.circle"))
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(record.isActive ? "Pause \(record.title)" : (record.status == .failed ? "Try \(record.title) again" : "Resume \(record.title)"))
                .accessibilityIdentifier("downloads.toggle")
                Button(role: .destructive) { model.cancelDownload(record.id) } label: {
                    Image(systemName: "xmark.circle")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel \(record.title)")
                .accessibilityIdentifier("downloads.cancel")
            }
            // The glyphs stay the size of their frames.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .onChange(of: record.downloadedBytes) { lastMoved = Date() }
        .onChange(of: record.status) { lastMoved = Date() }
    }
}
