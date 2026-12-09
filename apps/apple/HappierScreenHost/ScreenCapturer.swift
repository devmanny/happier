import CoreMedia
import CoreVideo
import Foundation
import HappierKit
import HappierScreenKit
@preconcurrency import ScreenCaptureKit

/// One display through ScreenCaptureKit, as NV12 at its pixel size (up to 4096 wide, H.264 level
/// 5.2's limit), cursor included, up to 60 fps. ScreenCaptureKit sends nothing while the screen is
/// still, so the last frame is sent again every second: a viewer that lost a keyframe, or just
/// arrived, gets a picture without waiting for something to move.
final class ScreenCapturer: NSObject, ScreenFrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let maxWidth = 4096
    static let repeatInterval: DispatchTimeInterval = .seconds(1)

    private let queue = DispatchQueue(label: "dev.happier.screen.capture", qos: .userInteractive)
    private let log: @Sendable (String) -> Void
    private var stream: SCStream?
    private var sink: ScreenFrameSink?
    private var last: CVPixelBuffer?
    private var lastAt = DispatchTime.now()
    private var repeater: DispatchSourceTimer?

    init(log: @escaping @Sendable (String) -> Void) {
        self.log = log
    }

    func start(display: RemoteScreenDisplay, into sink: ScreenFrameSink) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
            throw HostError("Display \(display.id) isn't available to capture")
        }
        let config = SCStreamConfiguration()
        let pixels = display.pixelSize
        let shrink = min(1, Double(Self.maxWidth) / max(pixels.width, 1))
        // Even sizes: the encoder's chroma planes are half size.
        config.width = Int(pixels.width * shrink) & ~1
        config.height = Int(pixels.height * shrink) & ~1
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 6
        let stream = SCStream(filter: SCContentFilter(display: target, excludingWindows: []), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync {
            self.sink = sink
            self.stream = stream
        }
        try await stream.startCapture()
        startRepeating()
        log("capturing display \(display.id) at \(config.width)×\(config.height)")
    }

    func stop() async {
        let stream = queue.sync { () -> SCStream? in
            repeater?.cancel()
            repeater = nil
            sink = nil
            last = nil
            defer { self.stream = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, Self.isComplete(sampleBuffer), let pixelBuffer = sampleBuffer.imageBuffer else { return }
        last = pixelBuffer
        lastAt = .now()
        sink?.push(pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        log("capture stopped: \(error)")
    }

    private func startRepeating() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.repeatInterval, repeating: Self.repeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self, let last, let sink, DispatchTime.now() > lastAt + Self.repeatInterval else { return }
            sink.push(last)
        }
        queue.sync { repeater = timer }
        timer.resume()
    }

    /// Only frames with new content (idle and blank frames carry no picture).
    private static func isComplete(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }
}
