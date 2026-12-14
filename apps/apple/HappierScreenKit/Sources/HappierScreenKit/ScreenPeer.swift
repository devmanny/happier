import Foundation
import HappierKit
@preconcurrency import WebRTC

public enum ScreenPeerState: String, Sendable, Equatable {
    case new, connecting, connected, disconnected, failed, closed
}

public struct ScreenPeerError: Error, CustomStringConvertible, Sendable {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// One process-wide WebRTC factory (SSL and WebRTC's threads start once), with H.264 announced at
/// level 5.2 on both sides. WebRTC 158 on Apple platforms announces level 3.1, and with it the
/// encoder produces no frames at all at 3440×1440, silently (Phase 0). With
/// `level-asymmetry-allowed` the sender keeps to the level the receiver announces, so the encoder
/// and the decoder factories both raise it.
final class ScreenPeerFactory: @unchecked Sendable {
    static let shared = ScreenPeerFactory()

    let factory: RTCPeerConnectionFactory

    private init() {
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory(encoderFactory: HighLevelEncoderFactory(), decoderFactory: HighLevelDecoderFactory())
    }

    /// `profile-level-id` = profile (4 hex digits) + level; 0x34 is level 5.2 (up to 4096×2304).
    static func raisingLevel(_ codec: RTCVideoCodecInfo) -> RTCVideoCodecInfo {
        guard codec.name == kRTCVideoCodecH264Name, let level = codec.parameters["profile-level-id"], level.count == 6 else { return codec }
        var parameters = codec.parameters
        parameters["profile-level-id"] = String(level.prefix(4)) + "34"
        return RTCVideoCodecInfo(name: codec.name, parameters: parameters)
    }
}

private final class HighLevelEncoderFactory: NSObject, RTCVideoEncoderFactory, @unchecked Sendable {
    private let base = RTCDefaultVideoEncoderFactory()
    func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? { base.createEncoder(info) }
    func supportedCodecs() -> [RTCVideoCodecInfo] { base.supportedCodecs().map(ScreenPeerFactory.raisingLevel) }
}

private final class HighLevelDecoderFactory: NSObject, RTCVideoDecoderFactory, @unchecked Sendable {
    private let base = RTCDefaultVideoDecoderFactory()
    func createDecoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoDecoder)? { base.createDecoder(info) }
    func supportedCodecs() -> [RTCVideoCodecInfo] { base.supportedCodecs().map(ScreenPeerFactory.raisingLevel) }
}

/// Either end of a remote-screen link (plan §3–5): a one-round negotiation (each side gathers all
/// its ICE candidates, 2 s at most, then sends a complete SDP through the relay), the screen's
/// video track, and the `control` and `puntero` data channels. The viewer offers and opens the
/// channels; the Mac answers and sends video. Without ICE servers the devices reach each other on
/// the same network or over Tailscale; with the relay's STUN and TURN (Phase 3) from anywhere.
///
/// WebRTC calls back on its own threads; the mutable state here is guarded by `lock`, and the
/// handlers must be quick and thread-safe.
///
/// How far an ICE candidate reaches: the device's own addresses, the public address a STUN server
/// saw, or an address on the TURN relay.
enum ScreenCandidateKind: String, CaseIterable, Sendable {
    case host
    case reflexive = "srflx"
    case relay

    /// The kinds among the candidates of a description (or of one candidate line), nearest first.
    static func kinds(in sdp: String) -> [ScreenCandidateKind] {
        allCases.filter { sdp.contains(" typ \($0.rawValue)") }
    }
}

final class ScreenPeer: NSObject, @unchecked Sendable {
    struct Handlers: Sendable {
        var control: @Sendable (Data) -> Void = { _ in }
        var pointer: @Sendable (Data) -> Void = { _ in }
        var state: @Sendable (ScreenPeerState) -> Void = { _ in }
        /// Both channels open (once).
        var channelsOpen: @Sendable () -> Void = {}
        /// A channel closed after opening: the other end went away.
        var channelClosed: @Sendable () -> Void = {}
    }

    static let gatheringLimit: Duration = .seconds(2)

    /// Whether a local description can be sent. WebRTC calls gathering complete only once every
    /// network interface has heard from every server or given up, about 40 s later, and an
    /// interface that can't reach them is common (a VPN's, a phone's mobile data while on Wi-Fi).
    /// So with servers set up the description goes out as soon as it carries a candidate of the
    /// furthest-reaching kind they give: a relayed one with TURN, the public address with STUN alone.
    static func isReadyToSend(gatheringComplete: Bool, gathered: Set<ScreenCandidateKind>, servers: [RemoteScreenIceServer]) -> Bool {
        if gatheringComplete { return true }
        if servers.contains(where: \.isRelay) { return gathered.contains(.relay) }
        return !servers.isEmpty && gathered.contains(.reflexive)
    }

    private let lock = NSLock()
    private let handlers: Handlers
    private let renderer: (any RTCVideoRenderer)?
    private let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    private var connection: RTCPeerConnection?
    private var channels: [String: RTCDataChannel] = [:]
    private var gathering: RTCIceGatheringState = .new
    private var gathered: Set<ScreenCandidateKind> = []
    private let iceServers: [RemoteScreenIceServer]
    private var announcedOpen = false
    /// `RTCRtpReceiver.track` makes a new wrapper on each call, and a wrapper takes its renderers
    /// with it when released (Phase 0): the first one is kept for the whole session.
    private var remoteVideo: RTCVideoTrack?

    /// `renderer` gets the remote video (viewer side). `relayOnly` sends everything through TURN,
    /// to check that path between two peers that could also reach each other directly.
    init(renderer: (any RTCVideoRenderer)? = nil, iceServers: [RemoteScreenIceServer] = [], relayOnly: Bool = false,
         handlers: Handlers) throws {
        self.handlers = handlers
        self.renderer = renderer
        self.iceServers = iceServers
        super.init()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = iceServers.map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) }
        if relayOnly { config.iceTransportPolicy = .relay }
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        guard let connection = ScreenPeerFactory.shared.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw ScreenPeerError("WebRTC couldn't create a peer connection")
        }
        self.connection = connection
    }

    private var pc: RTCPeerConnection {
        get throws {
            guard let connection = lock.withLock({ connection }) else { throw ScreenPeerError("The connection is closed") }
            return connection
        }
    }

    /// The video arriving from the Mac (viewer side).
    var remoteVideoTrack: RTCVideoTrack? { lock.withLock { remoteVideo } }

    // MARK: Viewer

    /// Opens both channels and a receive-only video transceiver, and returns the complete offer.
    func makeOffer() async throws -> String {
        let pc = try pc
        let control = RTCDataChannelConfiguration()
        control.isOrdered = true
        let pointer = RTCDataChannelConfiguration()
        pointer.isOrdered = false
        pointer.maxRetransmits = 0
        guard let controlChannel = pc.dataChannel(forLabel: RemoteScreenChannel.control, configuration: control),
              let pointerChannel = pc.dataChannel(forLabel: RemoteScreenChannel.pointer, configuration: pointer) else {
            throw ScreenPeerError("WebRTC couldn't open the data channels")
        }
        adopt(controlChannel)
        adopt(pointerChannel)
        let receiveOnly = RTCRtpTransceiverInit()
        receiveOnly.direction = .recvOnly
        guard let transceiver = pc.addTransceiver(of: .video, init: receiveOnly) else {
            throw ScreenPeerError("WebRTC couldn't add the video receiver")
        }
        preferH264(transceiver, capabilities: ScreenPeerFactory.shared.factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindVideo))
        if let track = transceiver.receiver.track as? RTCVideoTrack { keep(track) }
        let offer = try await pc.offer(for: constraints)
        try await pc.setLocalDescription(offer)
        return try await completeLocalDescription()
    }

    func accept(answer sdp: String) async throws {
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
    }

    // MARK: Mac

    /// Sends `track` on the viewer's video transceiver and returns the complete answer.
    func answer(offer sdp: String, sending track: RTCVideoTrack) async throws -> String {
        let pc = try pc
        try await pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp))
        guard let transceiver = pc.transceivers.first(where: { $0.mediaType == .video }) else {
            throw ScreenPeerError("The offer has no video")
        }
        transceiver.sender.track = track
        transceiver.sender.streamIds = ["screen"]
        var error: NSError?
        transceiver.setDirection(.sendOnly, error: &error)
        if let error { throw error }
        preferH264(transceiver, capabilities: ScreenPeerFactory.shared.factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo))
        let answer = try await pc.answer(for: constraints)
        try await pc.setLocalDescription(answer)
        return try await completeLocalDescription()
    }

    /// Caps the video sent: bitrate and frame rate; resolution is kept when the link is short of
    /// bandwidth (text stays sharp, the frame rate drops).
    func limitVideo(maxKbps: Int, maxFramerate: Int) {
        guard let sender = (try? pc)?.transceivers.first(where: { $0.mediaType == .video })?.sender else { return }
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            encoding.maxBitrateBps = NSNumber(value: maxKbps * 1000)
            encoding.maxFramerate = NSNumber(value: maxFramerate)
        }
        parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        sender.parameters = parameters
    }

    // MARK: Both

    @discardableResult
    func send(_ data: Data, on label: String) -> Bool {
        guard let channel = lock.withLock({ channels[label] }), channel.readyState == .open else { return false }
        return channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func close() {
        let (connection, channels, track) = lock.withLock {
            defer {
                self.connection = nil
                self.channels = [:]
                self.remoteVideo = nil
            }
            return (self.connection, Array(self.channels.values), self.remoteVideo)
        }
        if let track, let renderer { track.remove(renderer) }
        for channel in channels {
            channel.delegate = nil
            channel.close()
        }
        connection?.close()
    }

    /// The local description once it can be sent (`isReadyToSend`), or after 2 s with what was found.
    private func completeLocalDescription() async throws -> String {
        let deadline = ContinuousClock.now + Self.gatheringLimit
        while ContinuousClock.now < deadline,
              !lock.withLock({ Self.isReadyToSend(gatheringComplete: gathering == .complete, gathered: gathered, servers: iceServers) }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let sdp = try pc.localDescription?.sdp else { throw ScreenPeerError("No local description") }
        return sdp
    }

    /// H.264 first (VideoToolbox in hardware on both ends), the rest after it as a fallback.
    private func preferH264(_ transceiver: RTCRtpTransceiver, capabilities: RTCRtpCapabilities) {
        let codecs = capabilities.codecs
        let preferred = codecs.filter { $0.name == kRTCVideoCodecH264Name } + codecs.filter { $0.name != kRTCVideoCodecH264Name }
        guard preferred.contains(where: { $0.name == kRTCVideoCodecH264Name }) else { return }
        // WebRTC 158 imports `setCodecPreferences:error:` and its deprecated twin under one Swift
        // name and Swift picks the twin (a deprecation warning); it applies the same list (Phase 0).
        transceiver.setCodecPreferences(preferred)
    }

    private func adopt(_ channel: RTCDataChannel) {
        channel.delegate = self
        lock.withLock { channels[channel.label] = channel }
        announceIfOpen()
    }

    private func keep(_ track: RTCVideoTrack) {
        let first = lock.withLock { () -> Bool in
            guard remoteVideo == nil else { return false }
            remoteVideo = track
            return true
        }
        if first, let renderer { track.add(renderer) }
    }

    private func announceIfOpen() {
        let open = lock.withLock { () -> Bool in
            guard !announcedOpen,
                  channels[RemoteScreenChannel.control]?.readyState == .open,
                  channels[RemoteScreenChannel.pointer]?.readyState == .open else { return false }
            announcedOpen = true
            return true
        }
        if open { handlers.channelsOpen() }
    }
}

extension ScreenPeer: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard let kind = ScreenCandidateKind.kinds(in: candidate.sdp).first else { return }
        lock.withLock { _ = gathered.insert(kind) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let state: ScreenPeerState = switch newState {
        case .new: .new
        case .checking: .connecting
        case .connected, .completed: .connected
        case .disconnected: .disconnected
        case .failed: .failed
        case .closed: .closed
        case .count: .failed
        @unknown default: .failed
        }
        handlers.state(state)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        lock.withLock { gathering = newState }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        adopt(dataChannel)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCVideoTrack { keep(track) }
    }
}

extension ScreenPeer: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closed || dataChannel.readyState == .closing {
            if lock.withLock({ announcedOpen }) { handlers.channelClosed() }
            return
        }
        announceIfOpen()
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        switch dataChannel.label {
        case RemoteScreenChannel.control: handlers.control(buffer.data)
        case RemoteScreenChannel.pointer: handlers.pointer(buffer.data)
        default: break
        }
    }
}

/// For the helper's `--self-test`: WebRTC loads, and H.264 is announced at the raised level.
public enum ScreenSelfCheck {
    /// The `profile-level-id`s the encoder announces for H.264.
    public static func h264Levels() -> [String] {
        let encoder = RTCDefaultVideoEncoderFactory()
        return encoder.supportedCodecs().map(ScreenPeerFactory.raisingLevel)
            .filter { $0.name == kRTCVideoCodecH264Name }
            .compactMap { $0.parameters["profile-level-id"] }
    }
}
