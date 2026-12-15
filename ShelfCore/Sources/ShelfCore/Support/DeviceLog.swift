import Foundation
import Observation

/// A timestamped record of what the device did while downloading and
/// playing: transfer speeds, audio route changes, interruptions, whether
/// the server could be reached and how. It exists to answer the questions
/// about a real watch that a simulator cannot, and stays as a diagnostics
/// trail afterwards. Lines never contain tokens, addresses or user names:
/// callers pass descriptions, and each line goes through
/// `DiagnosticsLog.redact`.
@Observable
@MainActor
public final class DeviceLog {
    public struct Entry: Identifiable, Hashable, Sendable {
        public let id: Int
        public let date: Date
        public let text: String
    }

    public private(set) var entries: [Entry] = []
    /// Also receives each line as it is written (the watch forwards them
    /// to the phone's diagnostics export).
    @ObservationIgnored public var onLine: ((String) -> Void)?

    @ObservationIgnored private let file: URL?
    @ObservationIgnored private let capacity: Int
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var diskLines = 0

    /// - Parameter file: Where lines are appended so they survive a
    ///   relaunch; nil keeps them in memory only.
    public init(file: URL? = nil, capacity: Int = 300, now: @escaping () -> Date = Date.init) {
        self.file = file
        self.capacity = capacity
        self.now = now
        if let file, let saved = try? String(contentsOf: file, encoding: .utf8) {
            let lines = saved.split(separator: "\n")
            diskLines = lines.count
            for line in lines.suffix(capacity) {
                let parts = line.split(separator: "\t", maxSplits: 1)
                guard parts.count == 2, let seconds = Double(parts[0]) else { continue }
                append(Entry(id: nextID, date: Date(timeIntervalSince1970: seconds), text: String(parts[1])))
            }
            if diskLines > capacity * 2 {
                rewriteDisk(to: file)
            }
        }
    }

    public func record(_ text: String) {
        let entry = Entry(id: nextID, date: now(), text: DiagnosticsLog.redact(text))
        append(entry)
        onLine?(entry.text)
        guard let file else { return }
        if diskLines >= capacity * 2 {
            rewriteDisk(to: file)
            return
        }
        let line = formatLine(entry)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: file, options: .atomic)
        }
        diskLines += 1
    }

    public func clear() {
        entries = []
        diskLines = 0
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    private func formatLine(_ entry: Entry) -> String {
        "\(entry.date.timeIntervalSince1970)\t\(entry.text.replacingOccurrences(of: "\n", with: " "))\n"
    }

    private func rewriteDisk(to file: URL) {
        let content = entries.map(formatLine).joined()
        try? Data(content.utf8).write(to: file, options: .atomic)
        diskLines = entries.count
    }

    private func append(_ entry: Entry) {
        nextID += 1
        entries.append(entry)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }
}
