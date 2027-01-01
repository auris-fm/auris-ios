import AVFoundation

/// Read-side of the episode audio the fingerprint stream decodes. A thin
/// protocol over `AVAudioFile` so the decode loop's failure handling can be
/// exercised with a reader that misbehaves on cue; production wraps a plain
/// `AVAudioFile`.
protocol FingerprintAudioReading: AnyObject {
    var length: AVAudioFramePosition { get }
    var processingFormat: AVAudioFormat { get }
    var framePosition: AVAudioFramePosition { get set }
    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws
}

/// The production reader: an `AVAudioFile` opened for reading as non-interleaved
/// Float32 PCM, the format the fingerprint stream decodes in.
final class AVAudioFileReading: FingerprintAudioReading {
    private let file: AVAudioFile

    init(url: URL) throws {
        file = try AVAudioFile(
            forReading: url,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    var length: AVAudioFramePosition { file.length }
    var processingFormat: AVAudioFormat { file.processingFormat }
    var framePosition: AVAudioFramePosition {
        get { file.framePosition }
        set { file.framePosition = newValue }
    }

    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {
        try file.read(into: buffer, frameCount: frameCount)
    }
}
