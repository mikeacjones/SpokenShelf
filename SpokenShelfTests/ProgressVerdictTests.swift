import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import ShelfCore

/// Each situation that the rule for whose place in a book stands tells
/// apart.
final class ProgressVerdictTests: XCTestCase {
    private static let earlier: Int64 = 1_000
    private static let later: Int64 = 2_000

    private static func ours(_ place: Double, at stamp: Int64 = earlier, sent: Bool = true) -> PlaybackProgressRecord {
        PlaybackProgressRecord(itemId: "b", duration: 600, currentTime: place, progress: place / 600, isFinished: false,
                               updatedAt: stamp, pendingSync: !sent)
    }

    private static func theirs(_ place: Double, at stamp: Int64? = later) -> MediaProgress {
        MediaProgress(id: "p", libraryItemId: "b", episodeId: nil, duration: 600, progress: place / 600, currentTime: place,
                      isFinished: false, lastUpdate: stamp)
    }

    private struct Row {
        let situation: String
        let verdict: ProgressVerdict
        let expected: ProgressVerdict
    }

    private static let rows: [Row] = [
        Row(situation: "first play here of a book heard elsewhere",
            verdict: .init(ours: nil, theirs: theirs(112)), expected: .theirs),
        Row(situation: "heard here, the server has nothing yet",
            verdict: .init(ours: ours(40, sent: false), theirs: nil), expected: .ours(send: true)),
        Row(situation: "another device moved the book on, finished it or marked it unplayed since this device last sent",
            verdict: .init(ours: ours(20), theirs: theirs(112)), expected: .theirs),
        Row(situation: "the server's copy is older than what was sent from here",
            verdict: .init(ours: ours(20, at: later), theirs: theirs(10, at: earlier)), expected: .ours(send: false)),
        Row(situation: "the server's copy is stamped the same moment as this device's place",
            verdict: .init(ours: ours(20, at: later), theirs: theirs(20, at: later)), expected: .ours(send: false)),
        Row(situation: "a copy with no time is the oldest there is",
            verdict: .init(ours: ours(20), theirs: theirs(112, at: nil)), expected: .ours(send: false)),
        Row(situation: "listened offline, another device later: shown until it is sent",
            verdict: .init(ours: ours(700, sent: false), theirs: theirs(10)), expected: .ours(send: true)),
        Row(situation: "listened offline, another device later: at the send the later copy wins",
            verdict: .init(ours: ours(40, sent: false), theirs: theirs(70), sending: true), expected: .theirs),
        Row(situation: "sent from here, then another place read from the server: this device's clock runs fast",
            verdict: .init(ours: ours(20, at: later), theirs: theirs(112, at: earlier), readAfterSending: true), expected: .theirs),
        Row(situation: "not yet sent, the server read since has an older stamp: still this device's",
            verdict: .init(ours: ours(40, at: later, sent: false), theirs: theirs(10, at: earlier), readAfterSending: true),
            expected: .ours(send: true)),
        Row(situation: "this device's own word arriving late after its newer place was sent: sent again over it",
            verdict: .init(ours: ours(300), theirs: theirs(120), isLateWord: true, readAfterSending: true), expected: .ours(send: true)),
    ]

    func test_eachSituationHasItsVerdict() {
        for row in Self.rows {
            XCTAssertEqual(row.verdict, row.expected, row.situation)
        }
    }
}
