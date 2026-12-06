import Foundation

/// A stable per-install device identifier used when starting playback sessions.
/// Stored in UserDefaults (not Keychain) because the server treats this as a
/// device fingerprint, not a secret.
public enum DeviceID {
    private static let key = "abs.deviceID"

    public static var current: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString
        defaults.set(generated, forKey: key)
        return generated
    }
}
