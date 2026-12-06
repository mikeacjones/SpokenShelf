import AVFoundation
#if canImport(MediaToolbox)
import MediaToolbox
#endif

/// Voice boost: raises quiet narration with an audio processing tap that
/// applies gain and a soft limiter, so loud passages don't clip.
///
/// A tap rather than an `AVAudioMix` volume ramp, because mix volume can
/// only attenuate (it is capped at 1.0). The tap works on files and
/// progressive streams; HLS transcodes are skipped by the caller.
///
/// watchOS has no MediaToolbox, so there is no tap there: `audioMix`
/// answers nil and the book plays unboosted.
public enum VoiceBoost {
    /// About +7.5 dB before limiting.
    public static let gain: Float = 2.4

    #if canImport(MediaToolbox)
    public static func audioMix(for asset: AVAsset) async -> AVAudioMix? {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: nil,
            init: tapInit,
            finalize: tapFinalize,
            prepare: tapPrepare,
            unprepare: nil,
            process: tapProcess
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else { return nil }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }
    #else
    public static func audioMix(for asset: AVAsset) async -> AVAudioMix? { nil }
    #endif

    /// Gain then a smooth limiter: linear up to the knee, then compressed
    /// towards 1.0 so the output never exceeds full scale.
    @inline(__always)
    public static func process(_ sample: Float) -> Float {
        let boosted = sample * gain
        let knee: Float = 0.7
        let magnitude = abs(boosted)
        guard magnitude > knee else { return boosted }
        let over = (magnitude - knee) / (1 - knee)
        let limited = knee + (1 - knee) * (over / (1 + over))
        return boosted < 0 ? -limited : limited
    }
}

#if canImport(MediaToolbox)
/// Per-tap state: whether the processing format is 32-bit float.
private final class TapState {
    var isFloat = false
}

private let tapInit: MTAudioProcessingTapInitCallback = { _, _, storageOut in
    storageOut.pointee = Unmanaged.passRetained(TapState()).toOpaque()
}

private let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}

private let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, format in
    let state = Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let asbd = format.pointee
    state.isFloat = asbd.mFormatID == kAudioFormatLinearPCM
        && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        && asbd.mBitsPerChannel == 32
}

private let tapProcess: MTAudioProcessingTapProcessCallback = { tap, frameCount, _, bufferList, framesOut, flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(tap, frameCount, bufferList, flagsOut, nil, framesOut)
    guard status == noErr else { return }
    let state = Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    guard state.isFloat else { return }
    for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
        guard let data = buffer.mData else { continue }
        let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        let samples = data.bindMemory(to: Float.self, capacity: count)
        for i in 0..<count {
            samples[i] = VoiceBoost.process(samples[i])
        }
    }
}
#endif
