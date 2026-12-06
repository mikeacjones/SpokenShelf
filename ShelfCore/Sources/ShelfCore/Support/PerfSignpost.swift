import Foundation
import os

/// Signposted intervals for the performance budget. They show in
/// Instruments' Points of Interest track and are what the XCTest
/// `XCTOSSignpostMetric` performance tests measure.
public enum PerfSignpost {
    public static let subsystem = "tv.cruzjones.spokenshelf"
    public static let signposter = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)

    public static func begin(_ name: StaticString) -> OSSignpostIntervalState {
        signposter.beginInterval(name, id: signposter.makeSignpostID())
    }

    public static func end(_ name: StaticString, _ state: OSSignpostIntervalState) {
        signposter.endInterval(name, state)
    }

    // Launch to first Home frame, and Resume tap to first audio, span
    // several objects, so they are held here.
    nonisolated(unsafe) private static var launchState: OSSignpostIntervalState?
    nonisolated(unsafe) private static var resumeState: OSSignpostIntervalState?
    private static let lock = NSLock()

    public static func beginLaunch() {
        lock.withLock { launchState = begin("Launch to Home") }
    }

    public static func endLaunch() {
        lock.withLock {
            if let state = launchState { end("Launch to Home", state) }
            launchState = nil
        }
    }

    public static func beginResume() {
        lock.withLock {
            if let state = resumeState { end("Resume to audio", state) }
            resumeState = begin("Resume to audio")
        }
    }

    public static func endResume() {
        lock.withLock {
            if let state = resumeState { end("Resume to audio", state) }
            resumeState = nil
        }
    }
}
