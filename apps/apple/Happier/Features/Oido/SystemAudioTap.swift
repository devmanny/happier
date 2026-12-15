#if os(macOS)
import AudioToolbox
import AVFoundation
import CoreAudio
import os

/// What the Mac plays, a call's other side included, through a Core Audio process tap (macOS
/// 14.2+): a private stereo tap on every process but Happier (so reading aloud isn't heard), in a
/// private aggregate device whose input delivers it. macOS asks once for "System Audio Recording"
/// (`NSAudioCaptureUsageDescription`); refused, the tap delivers silence, not an error.
final class SystemAudioTap: @unchecked Sendable {
    struct Failure: LocalizedError {
        let step: String
        let status: OSStatus
        var errorDescription: String? {
            String(localized: "The Mac's audio couldn't be captured (\(step), \(status)).")
        }
    }

    private static let log = Logger(subsystem: "dev.happier.apple", category: "oido")
    private let ioQueue = DispatchQueue(label: "dev.happier.oido.system-audio", qos: .userInitiated)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    /// Starts delivering what the Mac plays; each buffer is a copy the caller may keep.
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObject().map { [$0] } ?? [])
        description.uuid = UUID()
        description.name = "Happier Oído"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check("tap", AudioHardwareCreateProcessTap(description, &tapID))

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check("format", AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format))
        guard let avFormat = AVAudioFormat(streamDescription: &format) else { throw Failure(step: "format", status: -1) }

        var device: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Happier Oído",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        // The output device keeps the aggregate's clock, as Apple's sample does.
        if let output = Self.defaultOutputUID() {
            device[kAudioAggregateDeviceMainSubDeviceKey] = output
            device[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: output]]
        }
        do {
            try check("device", AudioHardwareCreateAggregateDevice(device as CFDictionary, &aggregateID))
            try check("callback", AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { _, input, _, _, _ in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: avFormat, bufferListNoCopy: input, deallocator: nil),
                      buffer.frameLength > 0, let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
                onBuffer(copy)
            })
            try check("start", AudioDeviceStart(aggregateID, procID))
        } catch {
            stop()
            throw error
        }
        Self.log.notice("oido system audio tap started: \(avFormat.sampleRate, privacy: .public) Hz, \(avFormat.channelCount, privacy: .public) ch")
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func check(_ step: String, _ status: OSStatus) throws {
        guard status == noErr else {
            Self.log.error("oido system audio \(step, privacy: .public): \(status, privacy: .public)")
            throw Failure(step: step, status: status)
        }
    }

    /// Happier's own audio object, to leave out of the tap (none until it has played something).
    private static func ownProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputUID() -> String? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return nil }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }
}
#endif
