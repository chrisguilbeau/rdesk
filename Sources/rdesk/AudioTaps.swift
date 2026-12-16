import CoreAudio
import Foundation

// Core Audio "taps" (macOS 14.2+) let the server reroute sound without installing a driver:
// a tap listens to what processes play and can keep it off the speakers at the same time.

private let systemObject = AudioObjectID(kAudioObjectSystemObject)

private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

/// This process as Core Audio knows it; nil until the process has played some audio.
private func ownProcessObject() -> AudioObjectID? {
    var pid = getpid()
    var process = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
    guard AudioObjectGetPropertyData(systemObject, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process) == noErr,
          process != kAudioObjectUnknown else { return nil }
    return process
}

private func defaultOutputUID() -> String? {
    var output = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var a = address(kAudioHardwarePropertyDefaultOutputDevice)
    guard AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &output) == noErr else { return nil }
    var uid: Unmanaged<CFString>?
    var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    a = address(kAudioDevicePropertyDeviceUID)
    guard AudioObjectGetPropertyData(output, &a, 0, nil, &uidSize, &uid) == noErr else { return nil }
    return uid?.takeRetainedValue() as String?
}

/// Wraps a tap in a device that can be read. A device left behind by a run that did not
/// exit cleanly is removed first, since it would block the new one.
@available(macOS 14.2, *)
private func makeTapDevice(name: String, uid: String, isPrivate: Bool, tap: CATapDescription) -> AudioObjectID? {
    guard let outputUID = defaultOutputUID() else { return nil }
    var stale = AudioObjectID(kAudioObjectUnknown)
    var staleUID = uid as CFString
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var a = address(kAudioHardwarePropertyTranslateUIDToDevice)
    if AudioObjectGetPropertyData(systemObject, &a, UInt32(MemoryLayout<CFString>.size), &staleUID, &size, &stale) == noErr,
       stale != kAudioObjectUnknown {
        AudioHardwareDestroyAggregateDevice(stale)
    }
    let aggregate: [String: Any] = [
        kAudioAggregateDeviceNameKey: name,
        kAudioAggregateDeviceUIDKey: uid,
        kAudioAggregateDeviceIsPrivateKey: isPrivate,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceMainSubDeviceKey: outputUID,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [
            [kAudioSubTapUIDKey: tap.uuid.uuidString, kAudioSubTapDriftCompensationKey: true],
        ],
    ]
    var device = AudioObjectID(kAudioObjectUnknown)
    let status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
    guard status == noErr else {
        print("\(name): could not create the audio device (\(status))")
        return nil
    }
    return device
}

/// A virtual microphone. The server plays the client's microphone like any sound; a tap on
/// the server's own audio keeps it off the speakers and feeds it into a public device,
/// "rdesk Microphone", that other apps can choose as their input. The device exists for as
/// long as this object does.
@available(macOS 14.2, *)
final class TapMicrophone {
    static let name = "rdesk Microphone"
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)

    /// Call once this process has started playing audio; before that Core Audio does not know it.
    init?() {
        guard let process = ownProcessObject() else {
            print("virtual microphone: this process is not known to Core Audio yet")
            return nil
        }
        let description = CATapDescription(monoMixdownOfProcesses: [process])
        description.uuid = UUID()
        description.name = "rdesk microphone tap"
        description.muteBehavior = .muted   // heard through the tap only, not on the speakers
        description.isPrivate = false       // other apps must be able to read it through the device
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else {
            print("virtual microphone: could not tap audio (\(status)); allow rdesk under Privacy & Security > Screen & System Audio Recording")
            return nil
        }
        guard let d = makeTapDevice(name: Self.name, uid: "local.rdesk.microphone", isPrivate: false, tap: description) else {
            AudioHardwareDestroyProcessTap(tap)
            return nil
        }
        device = d
    }

    /// Starts listening to the device from inside the server. The first time, this is what
    /// makes macOS ask for permission to record system audio, which the tap needs before any
    /// app hears sound through it. It can wait on that question, so call it off the main queues.
    /// With `log` it also prints the loudest level heard every few seconds.
    func listen(log: Bool) {
        var proc: AudioDeviceIOProcID?
        var peak: Float = 0
        var count = 0
        AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, _, _ in
            guard log else { return }
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let p = b.mData?.assumingMemoryBound(to: Float32.self) else { continue }
                for i in 0..<Int(b.mDataByteSize) / 4 { peak = max(peak, abs(p[i])) }
            }
            count += 1
            if count % 300 == 0 {
                print(String(format: "virtual microphone level: %.3f", peak))
                peak = 0
            }
        }
        let status = AudioDeviceStart(device, proc)
        if status != noErr { print("virtual microphone: could not start (\(status))") }
    }

    deinit {
        AudioHardwareDestroyAggregateDevice(device)
        AudioHardwareDestroyProcessTap(tap)
    }
}

/// Everything this Mac plays (except rdesk itself), taken off the speakers and handed to
/// `handler` as 48 kHz stereo Int16 PCM for as long as this object exists.
@available(macOS 14.2, *)
final class SystemAudioTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?

    init?(handler: @escaping (Data) -> Void) {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcessObject().map { [$0] } ?? [])
        description.uuid = UUID()
        description.name = "rdesk system audio tap"
        description.muteBehavior = .mutedWhenTapped   // silent on the speakers only while rdesk listens
        description.isPrivate = true
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return nil }

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = address(kAudioTapPropertyFormat)
        guard AudioObjectGetPropertyData(tap, &a, 0, nil, &size, &format) == noErr,
              format.mSampleRate == 48000, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let d = makeTapDevice(name: "rdesk system audio", uid: "local.rdesk.systemaudio", isPrivate: true, tap: description)
        else {
            print("system audio tap: unsupported format (\(format.mSampleRate) Hz)")
            AudioHardwareDestroyProcessTap(tap)
            return nil
        }
        device = d

        AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = buffers.first, let l = first.mData?.assumingMemoryBound(to: Float32.self) else { return }
            let channels = max(1, Int(first.mNumberChannels))
            let n = Int(first.mDataByteSize) / 4 / channels
            // Interleaved in one buffer, or one buffer per channel.
            let r = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float32.self) : nil
            var out = Data(count: n * 4)
            var silent = true
            out.withUnsafeMutableBytes { raw in
                let o = raw.bindMemory(to: Int16.self)
                for i in 0..<n {
                    let left = l[i * channels]
                    let right = r?[i] ?? (channels > 1 ? l[i * channels + 1] : left)
                    if left != 0 || right != 0 { silent = false }
                    o[2 * i] = Int16(max(-1, min(1, left)) * 32767)
                    o[2 * i + 1] = Int16(max(-1, min(1, right)) * 32767)
                }
            }
            if !silent { handler(out) }
        }
    }

    /// Can wait on a permission question the first time, so call it off the main queues.
    func start() {
        let status = AudioDeviceStart(device, proc)
        if status != noErr { print("system audio tap: could not start (\(status))") }
    }

    deinit {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        AudioHardwareDestroyAggregateDevice(device)
        AudioHardwareDestroyProcessTap(tap)
    }
}
