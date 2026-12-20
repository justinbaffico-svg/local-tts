import CoreAudio
import Foundation
import os

public struct AudioOutputDeviceSnapshot: Sendable, Equatable {
    public let deviceID: AudioDeviceID
    public let deviceName: String
    public let sampleRate: Double
}

public struct AudioDeviceSnapshot: Sendable, Equatable {
    public let outputDeviceID: AudioDeviceID
    public let outputDeviceName: String
    public let outputSampleRate: Double
    public let inputDeviceID: AudioDeviceID
    public let inputDeviceName: String
    public let inputSampleRate: Double
}

public final class AudioDeviceMonitor: Sendable {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let outputSelector = kAudioHardwarePropertyDefaultOutputDevice
    private let queue = DispatchQueue(label: "com.localtts.devices")
    private let listener = OSAllocatedUnfairLock(uncheckedState: Optional<AudioObjectPropertyListenerBlock>.none)

    public init() {}

    public static func currentOutputDevice() -> AudioOutputDeviceSnapshot {
        let output = defaultOutputDeviceID()
        return AudioOutputDeviceSnapshot(deviceID: output, deviceName: deviceName(for: output),
                                         sampleRate: deviceNominalSampleRate(for: output))
    }

    public static func currentSnapshot() -> AudioDeviceSnapshot {
        let output = defaultOutputDeviceID()
        let input = defaultInputDeviceID()
        return AudioDeviceSnapshot(outputDeviceID: output, outputDeviceName: deviceName(for: output),
                                   outputSampleRate: deviceNominalSampleRate(for: output),
                                   inputDeviceID: input, inputDeviceName: deviceName(for: input),
                                   inputSampleRate: deviceNominalSampleRate(for: input))
    }

    public static func defaultOutputDeviceID() -> AudioDeviceID {
        read(system, outputSelector, default: AudioDeviceID(kAudioObjectUnknown))
    }

    public static func defaultInputDeviceID() -> AudioDeviceID {
        read(system, kAudioHardwarePropertyDefaultInputDevice, default: AudioDeviceID(kAudioObjectUnknown))
    }

    public static func deviceName(for device: AudioDeviceID) -> String {
        guard device != kAudioObjectUnknown else { return "Unavailable" }
        var property = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: name))
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &name) == noErr,
              let name else { return "Unknown device" }
        return name.takeRetainedValue() as String
    }

    public static func deviceNominalSampleRate(for device: AudioDeviceID) -> Double {
        read(device, kAudioDevicePropertyNominalSampleRate, default: 0.0)
    }

    public static func isDeviceRunningSomewhere(_ device: AudioDeviceID) -> Bool {
        read(device, kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0)) != 0
    }

    public func startMonitoring(_ onChange: @escaping @Sendable (AudioDeviceSnapshot) -> Void) {
        listener.withLockUnchecked { listener in
            guard listener == nil else { return }
            var property = Self.address(Self.outputSelector)
            let block: AudioObjectPropertyListenerBlock = { _, _ in onChange(Self.currentSnapshot()) }
            if AudioObjectAddPropertyListenerBlock(Self.system, &property, queue, block) == noErr {
                listener = block
            }
        }
    }

    public func startMonitoringOutput(_ onChange: @escaping @Sendable (AudioOutputDeviceSnapshot) -> Void) {
        listener.withLockUnchecked { listener in
            guard listener == nil else { return }
            var property = Self.address(Self.outputSelector)
            let block: AudioObjectPropertyListenerBlock = { _, _ in onChange(Self.currentOutputDevice()) }
            if AudioObjectAddPropertyListenerBlock(Self.system, &property, queue, block) == noErr {
                listener = block
            }
        }
    }

    public func stopMonitoring() {
        listener.withLockUnchecked { listener in
            guard let block = listener else { return }
            var property = Self.address(Self.outputSelector)
            AudioObjectRemovePropertyListenerBlock(Self.system, &property, queue, block)
            listener = nil
        }
    }

    deinit { stopMonitoring() }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                                 default fallback: T) -> T {
        guard object != kAudioObjectUnknown else { return fallback }
        var property = address(selector)
        var result = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &property, 0, nil, &size, &result)
        return status == noErr ? result : fallback
    }
}
