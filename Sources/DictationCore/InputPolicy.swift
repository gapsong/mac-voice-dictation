import CoreAudio

/// One input-capable Core Audio device as the policy sees it.
public struct InputDevice: Equatable, Sendable {
    public let id: UInt32
    public let transport: Transport

    public enum Transport: Sendable {
        case usb, wired, builtIn, bluetooth
        /// Virtual, aggregate, AirPlay, wireless Continuity or unknown: never chosen in
        /// place of the default, because it may be a loopback rather than a microphone.
        case other

        /// `kAudioDevicePropertyTransportType`.
        public init(coreAudio type: UInt32) {
            switch type {
            case kAudioDeviceTransportTypeUSB: self = .usb
            case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: self = .bluetooth
            case kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeThunderbolt,
                 kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeHDMI,
                 kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeAVB:
                self = .wired
            default: self = .other
            }
        }
    }

    public init(id: UInt32, transport: Transport) {
        self.id = id
        self.transport = transport
    }
}

/// The app picks its own capture device and never changes the system default.
/// Bluetooth headsets switch to the low-quality call profile when their mic opens.
public enum InputPolicy: Equatable, Sendable {
    case systemDefault
    case avoidBluetooth

    public enum Reason: String, Sendable {
        case systemDefault = "system_default"
        case bluetoothAvoided = "bluetooth_avoided"
        case onlyBluetooth = "only_bluetooth"

        /// Voice processing follows the system default, so it needs to know.
        public var isSystemDefault: Bool {
            switch self {
            case .systemDefault, .onlyBluetooth: return true
            case .bluetoothAvoided: return false
            }
        }
    }

    public enum Choice: Equatable, Sendable {
        case unavailable
        case device(UInt32, Reason)

        public var id: UInt32? {
            guard case .device(let id, _) = self else { return nil }
            return id
        }

        /// Decides the in-hold silence guard. An unlisted device counts as `.other`.
        public func transport(in inputs: [InputDevice]) -> InputDevice.Transport? {
            guard case .device(let id, _) = self else { return nil }
            return inputs.first { $0.id == id }?.transport ?? .other
        }

        /// The capture mode's view of this choice. `nil` when no device is available.
        public func route(in inputs: [InputDevice]) -> CaptureRoute? {
            guard case .device(_, let reason) = self, let transport = transport(in: inputs) else { return nil }
            return CaptureRoute(transport: transport, isSystemDefault: reason.isSystemDefault)
        }
    }

    /// Preferred replacements for a Bluetooth default, best first.
    static let replacements: [InputDevice.Transport] = [.usb, .wired, .builtIn]

    public func resolve(defaultID: UInt32?, inputs: [InputDevice]) -> Choice {
        guard let id = defaultID, id != 0 else { return .unavailable }
        let transport = inputs.first { $0.id == id }?.transport ?? .other
        let replacement = Self.replacements.lazy.compactMap { kind in inputs.first { $0.transport == kind } }.first
        switch (self, transport, replacement) {
        case (.avoidBluetooth, .bluetooth, .some(let other)): return .device(other.id, .bluetoothAvoided)
        case (.avoidBluetooth, .bluetooth, .none): return .device(id, .onlyBluetooth)
        case (.avoidBluetooth, _, _), (.systemDefault, _, _): return .device(id, .systemDefault)
        }
    }
}
