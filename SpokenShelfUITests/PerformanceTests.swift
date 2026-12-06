import XCTest

/// The performance budget, measured on the demo library grown to 2,000
/// books (`-demo-large`), so it needs no server. Baselines live in the
/// scheme's xcbaselines once recorded on the reference device; until then
/// these record without failing.
@MainActor
final class PerformanceTests: XCTestCase {
    private static let subsystem = "tv.cruzjones.spokenshelf"

    private func launchLarge() -> XCUIApplication {
        let app = XCUIApplication.demo(["-demo-large"])
        app.launch()
        XCTAssertTrue(app.element("shelf.continue").waitForExistence(timeout: 60))
        return app
    }

    /// Cold launch to first frame of Home (budget 400 ms on an iPhone
    /// 15-class device).
    func testLaunch() {
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)], options: options) {
            XCUIApplication.demo(["-demo-keep"]).launch()
        }
    }

    /// Launch to Home's first frame, from the app's own signpost.
    func testLaunchToHomeSignpost() {
        _ = launchLarge().terminate()
        let metric = XCTOSSignpostMetric(subsystem: Self.subsystem, category: "PointsOfInterest", name: "Launch to Home")
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [metric], options: options) {
            XCUIApplication.demo(["-demo-keep", "-demo-large"]).launch()
        }
    }

    /// Library grid fling: hitches under 1% of frames.
    func testLibraryGridScrollHitches() {
        let app = launchLarge()
        app.tab("Library").tap()
        let grid = app.element("library.grid")
        XCTAssertTrue(grid.waitForExistence(timeout: 30))
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        options.iterationCount = 3
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric, XCTMemoryMetric(application: app)], options: options) {
            for _ in 0..<4 { grid.swipeUp(velocity: .fast) }
            stopMeasuring()
            for _ in 0..<4 { grid.swipeDown(velocity: .fast) }
        }
    }

    /// Search-as-you-type over the 2,000-book cache (budget 50 ms a
    /// keystroke).
    func testSearchKeystrokes() {
        let app = launchLarge()
        app.tab("Search").tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let metric = XCTOSSignpostMetric(subsystem: Self.subsystem, category: "PointsOfInterest", name: "Search query")
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        options.iterationCount = 3
        measure(metrics: [metric], options: options) {
            field.typeText("sherl")
            stopMeasuring()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        }
    }

    /// Resume tap to first audio (budget 300 ms downloaded, 1.5 s
    /// streaming on Wi-Fi; the demo streams from the bundle).
    func testResumeToAudio() {
        let app = launchLarge()
        let metric = XCTOSSignpostMetric(subsystem: Self.subsystem, category: "PointsOfInterest", name: "Resume to audio")
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStop]
        options.iterationCount = 3
        // Load the book once; each measured resume is then the mini
        // player's button, which is how a listener resumes.
        app.playFromHome()
        _ = app.element("mini.playPause").waitForLabel("Pause", timeout: 10)
        app.element("mini.playPause").tap()
        _ = app.element("mini.playPause").waitForLabel("Play", timeout: 5)
        measure(metrics: [metric], options: options) {
            app.element("mini.playPause").tap()
            _ = app.element("mini.playPause").waitForLabel("Pause", timeout: 10)
            stopMeasuring()
            app.element("mini.playPause").tap()
            _ = app.element("mini.playPause").waitForLabel("Play", timeout: 5)
        }
    }
}
