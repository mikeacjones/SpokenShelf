import CoreMotion
import Foundation
import ShelfCore
import ShelfPhoneCore

/// Shake detection from the accelerometer, which keeps delivering while
/// the screen is locked as long as audio keeps the app running.
@MainActor
final class MotionShakeDetector: ShakeDetecting {
    var onShake: (() -> Void)?
    private let manager = CMMotionManager()
    private var lastShake = Date.distantPast
    private var strongSamples: [Date] = []

    func start() {
        guard manager.isAccelerometerAvailable, !manager.isAccelerometerActive else { return }
        manager.accelerometerUpdateInterval = 1.0 / 30
        manager.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let a = data?.acceleration else { return }
            MainActor.assumeIsolated { self.sample(a) }
        }
    }

    func stop() {
        manager.stopAccelerometerUpdates()
        strongSamples.removeAll()
    }

    private func sample(_ a: CMAcceleration) {
        let magnitude = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
        let now = Date()
        // Three readings over 2.3 g within 0.8 s is a shake, not a step.
        guard magnitude > 2.3 else { return }
        strongSamples = strongSamples.filter { now.timeIntervalSince($0) < 0.8 } + [now]
        if strongSamples.count >= 3, now.timeIntervalSince(lastShake) > 1.5 {
            lastShake = now
            strongSamples.removeAll()
            onShake?()
        }
    }
}
