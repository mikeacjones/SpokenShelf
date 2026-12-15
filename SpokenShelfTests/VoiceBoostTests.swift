import AVFoundation
import XCTest
@testable import ShelfWatchCore
@testable import ShelfPhoneCore
@testable import SpokenShelf
@testable import ShelfCore

final class VoiceBoostTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// The tap itself, on recordings: a second of a tone at a given peak,
    /// read back through the audio mix the player uses.
    func test_aQuietRecordingIsRaisedAndALoudOneIsNotClipped() async throws {
        let quiet = try await peakThroughTheBoost(ofAToneAt: 0.1)
        XCTAssertEqual(quiet, 0.24, accuracy: 0.02)
        let loud = try await peakThroughTheBoost(ofAToneAt: 0.9)
        XCTAssertGreaterThan(loud, 0.9)
        XCTAssertLessThanOrEqual(loud, 1)
    }

    private func peakThroughTheBoost(ofAToneAt peak: Float) async throws -> Float {
        let url = tempDir.appendingPathComponent("tone-\(peak).caf")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
            buffer.frameLength = 44_100
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for i in 0..<44_100 { samples[i] = peak * sin(2 * .pi * 440 * Float(i) / 44_100) }
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        }

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        let boost = await VoiceBoost.audioMix(for: asset)
        output.audioMix = try XCTUnwrap(boost)
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var loudest: Float = 0
        while let sample = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sample) {
            var floats = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
            let status = floats.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            XCTAssertEqual(status, kCMBlockBufferNoErr)
            loudest = max(loudest, floats.map(abs).max() ?? 0)
        }
        XCTAssertEqual(reader.status, .completed)
        return loudest
    }
}
