#if canImport(AVFoundation)
import AVFoundation
import os

/// Any audio (a microphone's buffers, a recorded file's) as Oído's 16 kHz mono floats. Feed one
/// stream through one resampler: the converter keeps its state between buffers, and is remade when
/// the input's format changes (AirPods, another microphone).
public final class OidoResampler {
    private static let log = Logger(subsystem: "dev.happier.apple", category: "oido")
    public static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Oido.sampleRate), channels: 1, interleaved: false)!

    private var converter: AVAudioConverter?

    public init() {}

    public func samples(from buffer: AVAudioPCMBuffer) -> [Float]? {
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: Self.format) }
        guard let converter else { return nil }
        let ratio = Self.format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let channel = output.floatChannelData?[0] else {
            Self.log.error("oido conversion failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}

extension OidoPipeline {
    /// A finished recording (an Apple Watch piece) as one stream from `startedAt`: chunked and queued
    /// like the microphone's, `final` marking the end of the recording. Returns the manifests queued.
    public func ingest(_ url: URL, startedAt: Date, final: Bool) throws -> [URL] {
        let file = try AVAudioFile(forReading: url)
        let resampler = OidoResampler()
        let piece: AVAudioFrameCount = 16_384
        begin(at: startedAt)
        var queued: [URL] = []
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: piece) else {
                throw CocoaError(.fileReadUnknown)
            }
            try file.read(into: buffer, frameCount: piece)
            guard buffer.frameLength > 0 else { break }
            if let samples = resampler.samples(from: buffer) { queued += try append(samples) }
        }
        queued += try end(final: final)
        return queued
    }
}
#endif
