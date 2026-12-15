import ShelfCore
import UIKit
import ShelfPhoneCore

/// What depends on whether SpokenShelf is running on an iPad or an iPhone
/// (including iPhone Duo, whose idiom is `.phone`): hardware features an
/// iPad lacks and the device noun in user-facing copy and session reports.
struct AppDevice: Equatable, Sendable {
    let idiom: UIUserInterfaceIdiom
    let pretendsWatch: Bool

    init(idiom: UIUserInterfaceIdiom, arguments: [String] = ProcessInfo.processInfo.arguments) {
        self.idiom = idiom
        self.pretendsWatch = idiom != .pad && arguments.contains("-pretendWatch")
    }

    @MainActor
    static var current: AppDevice {
        AppDevice(idiom: UIDevice.current.userInterfaceIdiom)
    }

    var isPad: Bool { idiom == .pad }

    /// "iPad" on iPad; "iPhone" on iPhone and iPhone Duo.
    var name: String { isPad ? "iPad" : "iPhone" }

    var supportsCarPlay: Bool { !isPad }

    /// Nil on iPad, so `CMMotionManager` is never created or polled there.
    @MainActor
    func makeShakeDetector() -> ShakeDetecting? {
        isPad ? nil : MotionShakeDetector()
    }
}
