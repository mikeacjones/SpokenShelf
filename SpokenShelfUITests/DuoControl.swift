import Foundation
import XCTest

/// Folds, unfolds and turns an iPhone Duo simulator from inside a UI test.
///
/// The posture itself is changed by a helper on the Mac that runs the tests,
/// not by the test: the test only sends it a request over the loopback
/// address in `DUO_CONTROL_URL` (passed to the test runner as
/// `TEST_RUNNER_DUO_CONTROL_URL`). Without that variable `fromEnvironment`
/// is nil and the tests that need it skip, so the suite builds and passes
/// with nothing but the public SDK.
struct DuoControl {
    let baseURL: URL

    static var fromEnvironment: DuoControl? {
        guard let raw = ProcessInfo.processInfo.environment["DUO_CONTROL_URL"], !raw.isEmpty,
              let url = URL(string: raw) else { return nil }
        return DuoControl(baseURL: url)
    }

    /// Hinge postures and enclosure orientations the helper accepts.
    enum Command: String {
        case closed, partial, open
        case portrait = "orient:portrait"
        case landscapeLeft = "orient:landscape-left"
        case landscapeRight = "orient:landscape-right"
    }

    /// Sends one command and waits for the helper to confirm the device
    /// received it.
    func send(_ command: Command, file: StaticString = #filePath, line: UInt = #line) {
        var request = URLRequest(url: baseURL.appendingPathComponent(command.rawValue))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        let done = XCTestExpectation(description: "duo_control \(command.rawValue)")
        nonisolated(unsafe) var status = 0
        nonisolated(unsafe) var failure: String?
        URLSession.shared.dataTask(with: request) { data, response, error in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                failure = error.localizedDescription
            } else if status != 200 {
                failure = data.flatMap { String(data: $0, encoding: .utf8) } ?? "HTTP \(status)"
            }
            done.fulfill()
        }.resume()
        let result = XCTWaiter().wait(for: [done], timeout: 35)
        XCTAssertEqual(result, .completed, "duo_control did not answer \(command.rawValue)", file: file, line: line)
        XCTAssertNil(failure, "duo_control \(command.rawValue): \(failure ?? "")", file: file, line: line)
    }
}

extension XCUIApplication {
    /// Waits until the app's window is `width` points wide, give or take a
    /// point, as it is once a fold, unfold or turn has settled.
    @discardableResult
    func waitForWindowWidth(_ width: CGFloat, timeout: TimeInterval = 30) -> Bool {
        let window = windows.firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var settledOnce = false
        while Date() < deadline {
            if window.exists {
                let frame = window.frame
                let originSettled = abs(frame.origin.x) < 1 && abs(frame.origin.y) < 1
                if originSettled, abs(frame.width - width) <= 1 {
                    if settledOnce { return true }
                    settledOnce = true
                } else {
                    settledOnce = false
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return false
    }
}
