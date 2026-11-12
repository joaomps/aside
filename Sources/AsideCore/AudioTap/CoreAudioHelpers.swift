import AudioToolbox
import CoreAudio

/// Minimal Core Audio property-read helpers for the system-audio tap.
/// Only the three reads the global tap needs — not AudioCap's full process-list surface.
extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = kAudioObjectUnknown

    var isValid: Bool { self != Self.unknown && self != 0 }

    /// Generic POD reader (scalars, structs like AudioStreamBasicDescription).
    func read<T>(_ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                 defaultValue: T) throws -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size = UInt32(MemoryLayout<T>.stride)
        var value = defaultValue
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        guard status == noErr else {
            throw AsideError("AudioObjectGetPropertyData(\(selector)) failed: \(status)")
        }
        return value
    }

    /// CFString reader (device UID etc.). The property returns a +1 CFString.
    func readString(_ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) throws -> String {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size = UInt32(MemoryLayout<CFString?>.stride)
        var value: CFString?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else {
            throw AsideError("AudioObjectGetPropertyData(\(selector)) string failed: \(status)")
        }
        return value as String
    }

    static func readDefaultSystemOutputDevice() throws -> AudioObjectID {
        let id: AudioObjectID = try AudioObjectID.system.read(
            kAudioHardwarePropertyDefaultSystemOutputDevice, defaultValue: AudioObjectID.unknown)
        guard id.isValid else { throw AsideError("no default system output device") }
        return id
    }

    func readDeviceUID() throws -> String {
        try readString(kAudioDevicePropertyDeviceUID)
    }

    /// The device's actual clock rate — what IO callbacks are really paced at.
    func readNominalSampleRate() throws -> Double {
        try read(kAudioDevicePropertyNominalSampleRate, defaultValue: Double(0))
    }

    @available(macOS 14.2, *)
    func readAudioTapStreamBasicDescription() throws -> AudioStreamBasicDescription {
        try read(kAudioTapPropertyFormat, defaultValue: AudioStreamBasicDescription())
    }
}
