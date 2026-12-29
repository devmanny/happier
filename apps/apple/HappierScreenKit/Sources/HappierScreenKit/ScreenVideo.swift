import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
@preconcurrency import WebRTC
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Draws the Mac's frames. An `AVSampleBufferDisplayLayer` holds the decoded picture and Core
/// Animation scales it, so a zoomed view stays sharp without a drawable the size of the zoomed
/// picture (a Metal view would need one, past the GPU's texture limit at high zoom).
public final class ScreenVideoRenderer: @unchecked Sendable {
    /// Placed and sized on the main actor; frames go to its renderer from WebRTC's thread.
    nonisolated(unsafe) public let layer: AVSampleBufferDisplayLayer
    /// Takes buffers from any one queue at a time; `queue` is that queue.
    nonisolated(unsafe) private let videoRenderer: AVSampleBufferVideoRenderer
    private let queue = DispatchQueue(label: "dev.happier.screen.render", qos: .userInteractive)
    private let lock = NSLock()
    private var shown = 0
    var framesShown: Int { lock.withLock { shown } }

    @MainActor
    public init() {
        layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resize
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        videoRenderer = layer.sampleBufferRenderer
    }

    /// Shows one frame now (no timing: the newest frame is always the one to show).
    func display(_ pixelBuffer: CVPixelBuffer) {
        guard let built = Self.sampleBuffer(pixelBuffer) else { return }
        lock.withLock { shown += 1 }
        nonisolated(unsafe) let sample = built
        nonisolated(unsafe) let renderer = videoRenderer
        queue.async {
            if renderer.status == .failed { renderer.flush() }
            renderer.enqueue(sample)
        }
    }

    private static func sampleBuffer(_ pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// The one renderer on the remote track for the whole session; views come and go behind it.
final class ScreenFrameRelay: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var target: ScreenVideoRenderer?
    /// For a view that comes later: a screen where nothing moves sends no more frames.
    private var last: CVPixelBuffer?
    private var size = CGSize.zero
    private var frames = 0
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private let onSize: @Sendable (CGSize) -> Void

    init(onSize: @escaping @Sendable (CGSize) -> Void) {
        self.onSize = onSize
    }

    var framesReceived: Int { lock.withLock { frames } }

    func attach(_ renderer: ScreenVideoRenderer?) {
        let last = lock.withLock {
            target = renderer
            return self.last
        }
        if let renderer, let last { renderer.display(last) }
    }

    /// Only if it's still the one: the next view may be there before this one goes.
    func detach(_ renderer: ScreenVideoRenderer) {
        lock.withLock { if target === renderer { target = nil } }
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let frameSize = CGSize(width: Int(frame.width), height: Int(frame.height))
        let (target, sizeChanged) = lock.withLock { () -> (ScreenVideoRenderer?, Bool) in
            frames += 1
            let changed = size != frameSize
            size = frameSize
            return (self.target, changed)
        }
        if sizeChanged { onSize(frameSize) }
        guard let pixelBuffer = pixelBuffer(of: frame.buffer) else { return }
        lock.withLock { last = pixelBuffer }
        target?.display(pixelBuffer)
    }

    /// VideoToolbox hands over a pixel buffer; a software decoder's I420 is copied into NV12.
    private func pixelBuffer(of buffer: any RTCVideoFrameBuffer) -> CVPixelBuffer? {
        if let native = buffer as? RTCCVPixelBuffer { return native.pixelBuffer }
        let i420 = buffer.toI420()
        let width = Int(i420.width), height = Int(i420.height)
        guard let output = makeBuffer(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let yPlane = CVPixelBufferGetBaseAddressOfPlane(output, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvPlane = CVPixelBufferGetBaseAddressOfPlane(output, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(output, 0), uvStride = CVPixelBufferGetBytesPerRowOfPlane(output, 1)
        for row in 0..<height {
            (yPlane + row * yStride).update(from: i420.dataY + row * Int(i420.strideY), count: width)
        }
        let chromaWidth = Int(i420.chromaWidth)
        for row in 0..<Int(i420.chromaHeight) {
            let u = i420.dataU + row * Int(i420.strideU), v = i420.dataV + row * Int(i420.strideV)
            let out = uvPlane + row * uvStride
            for column in 0..<chromaWidth {
                out[column * 2] = u[column]
                out[column * 2 + 1] = v[column]
            }
        }
        return output
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let size = CGSize(width: width, height: height)
        if pool == nil || poolSize != size {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolSize = size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}

#if os(iOS)
public typealias ScreenPlatformView = UIView
#else
public typealias ScreenPlatformView = NSView
#endif

/// The view the Mac's picture is drawn in: black around it, the picture at `contentRect` (view
/// points, origin top left), which the viewer moves to zoom and pan.
@MainActor
public final class ScreenVideoSurface: ScreenPlatformView {
    public let renderer = ScreenVideoRenderer()

    public var contentRect: CGRect = .zero {
        didSet { if contentRect != oldValue { placeVideo() } }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(iOS)
        backgroundColor = .black
        clipsToBounds = true
        layer.addSublayer(renderer.layer)
        #else
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer?.masksToBounds = true
        layer?.addSublayer(renderer.layer)
        #endif
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    #if os(iOS)
    public override func layoutSubviews() {
        super.layoutSubviews()
        placeVideo()
    }
    #else
    public override func layout() {
        super.layout()
        placeVideo()
    }
    #endif

    private func placeVideo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        #if os(iOS)
        renderer.layer.frame = contentRect
        #else
        // AppKit layers count from the bottom.
        renderer.layer.frame = CGRect(x: contentRect.minX, y: bounds.height - contentRect.maxY,
                                      width: contentRect.width, height: contentRect.height)
        #endif
        CATransaction.commit()
    }
}

/// The Mac's side of the video: frames pushed here go out on the session's track.
public final class ScreenFrameSink: @unchecked Sendable {
    let source: RTCVideoSource
    let track: RTCVideoTrack
    private let capturer: RTCVideoCapturer
    private let lock = NSLock()
    private var count = 0

    public init() {
        let factory = ScreenPeerFactory.shared.factory
        source = factory.videoSource(forScreenCast: true)
        capturer = RTCVideoCapturer(delegate: source)
        track = factory.videoTrack(with: source, trackId: "screen")
    }

    public var framesPushed: Int { lock.withLock { count } }

    /// One captured frame (NV12 from ScreenCaptureKit), stamped with a monotonic clock.
    public func push(_ pixelBuffer: CVPixelBuffer) {
        lock.withLock { count += 1 }
        let timestamp = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        source.capturer(capturer, didCapture: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixelBuffer), rotation: ._0, timeStampNs: timestamp))
    }
}
