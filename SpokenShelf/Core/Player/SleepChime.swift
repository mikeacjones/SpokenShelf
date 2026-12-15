import Foundation

/// Synthesizes the sleep timer's two-note bell chime lazily on demand into the
/// temporary directory, matching `scripts/make_chime.py`, so the app bundle
/// carries no audio asset for it.
enum SleepChime {
    private static let sampleRate: Double = 44_100
    private static let length: Double = 2.2
    private static let peak: Double = 0.32
    /// E5 then B4, the second a moment later.
    private static let notes: [(frequency: Double, start: Double)] = [
        (659.25, 0.0),
        (493.88, 0.28),
    ]

    static var fileURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sleep-chime.wav")
    }

    /// Returns the synthesized WAV URL, generating it on first use (or if the
    /// system has cleared the temporary directory).
    static func url() -> URL? {
        let destination = fileURL
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        do {
            try wavData().write(to: destination, options: .atomic)
            return destination
        } catch {
            return nil
        }
    }

    static func wavData() -> Data {
        let sampleCount = Int(sampleRate * length)
        let dataSize = UInt32(sampleCount * 2)
        let riffSize = UInt32(36) + dataSize
        let rate = UInt32(sampleRate)
        let byteRate = rate * 2
        let blockAlign: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let channels: UInt16 = 1
        let pcmFormat: UInt16 = 1
        let fmtChunkSize: UInt32 = 16

        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(fmtChunkSize)
        appendLE(pcmFormat)
        appendLE(channels)
        appendLE(rate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        let invCount = 1.0 / Double(notes.count)
        for i in 0..<sampleCount {
            let t = Double(i) / sampleRate
            var value = 0.0
            for (freq, start) in notes {
                let local = t - start
                if local < 0 { continue }
                let attack = min(local / 0.012, 1.0)
                let decay = exp(-local * 2.6)
                let phase = 2.0 * Double.pi * freq * local
                // Fundamental with two faint overtones reads as a bell, not a beep.
                let tone = sin(phase)
                    + 0.28 * sin(phase * 2.01) * exp(-local * 4.0)
                    + 0.10 * sin(phase * 3.02) * exp(-local * 7.0)
                value += attack * decay * tone
            }
            let fadeOut = min((length - t) / 0.15, 1.0)
            let sample = max(-1.0, min(1.0, value * invCount * peak * fadeOut))
            appendLE(Int16(sample * 32767.0))
        }
        return data
    }
}
