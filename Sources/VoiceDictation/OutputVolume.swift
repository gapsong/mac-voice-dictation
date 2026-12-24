import AudioToolbox
import CoreAudio
import DictationCore
import os

/// `OutputVolumeControl` over `kAudioHardwareServiceDeviceProperty_VirtualMainVolume` on
/// the output scope: the same main volume the menu-bar slider moves. Read through the
/// `AudioObject` calls; the `AudioHardwareService` wrappers are deprecated and return the
/// same value. Input volume is never touched.
struct CoreAudioOutputVolume: OutputVolumeControl {
    struct Failure: Error {
        let operation: String
        let status: OSStatus
    }

    private let log = Logger(subsystem: "com.firstmate.VoiceDictation", category: "OutputDuck")

    private static var mainVolume: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    func defaultOutputUID() -> String? {
        AudioCapture.device(AudioCapture.defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice)).uid
    }

    func volume(uid: String) -> OutputVolume {
        do {
            let id = try Self.device(uid: uid)
            return try Self.isSettable(id) ? .level(try Self.read(id)) : .unsupported
        } catch {
            log.error("Reading output volume failed: \(String(describing: error), privacy: .public)")
            return .unsupported
        }
    }

    func setVolume(_ volume: Float32, uid: String) throws {
        let id = try Self.device(uid: uid)
        var address = Self.mainVolume
        var value = max(0, min(1, volume))
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        guard status == noErr else { throw Failure(operation: "set volume", status: status) }
    }

    /// A device without the property (HDMI, many interfaces) is not an error.
    private static func isSettable(_ id: AudioObjectID) throws -> Bool {
        var address = mainVolume
        guard AudioObjectHasProperty(id, &address) else { return false }
        var settable = DarwinBoolean(false)
        let status = AudioObjectIsPropertySettable(id, &address, &settable)
        guard status == noErr else { throw Failure(operation: "settable", status: status) }
        return settable.boolValue
    }

    private static func read(_ id: AudioObjectID) throws -> Float32 {
        var address = mainVolume
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr else { throw Failure(operation: "get volume", status: status) }
        return value
    }

    /// The device for a UID, also when it is no longer the default output.
    private static func device(uid: String) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var qualifier = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), pointer, &size, &id)
        }
        guard status == noErr else { throw Failure(operation: "translate UID", status: status) }
        guard id != kAudioObjectUnknown else { throw Failure(operation: "device gone", status: noErr) }
        return id
    }
}
