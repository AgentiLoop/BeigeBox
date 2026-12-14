/// A full-speed USB mass-storage function: the default control pipe (endpoint 0, 64-byte
/// packets) and the Bulk-Only Transport pipes bulk IN 1 / bulk OUT 2 (USBMassStorage).
/// References: USB 1.1 specification chapter 9 (standard requests, descriptors, device
/// states); USB Mass Storage Class Bulk-Only Transport 1.0 sections 3.1-3.2 (class requests)
/// and 4 (descriptors; interface class 8, subclass 6 SCSI transparent, protocol 0x50).
/// Vendor 0x1209 / product 0x0001 is the pid.codes test identifier: this is not a real product.
final class USBStorageDevice {
    typealias Packet = USBMassStorage.Packet
    enum Token { case setup, input, output }

    let storage: USBMassStorage
    private(set) var address: UInt8 = 0
    private(set) var configuration: UInt8 = 0
    private var pendingAddress: UInt8?

    private enum Control { case idle, dataIn([UInt8], Int), statusIn, statusOut, stalled }
    private var control: Control = .idle

    init(storage: USBMassStorage) { self.storage = storage }

    /// USB bus reset (port reset): back to the Default state; the storage engine forgets
    /// any command in progress and its endpoints are no longer halted.
    func busReset() {
        address = 0; configuration = 0; pendingAddress = nil; control = .idle
        storage.bulkOnlyReset()
        storage.clearHalt(input: true); storage.clearHalt(input: false)
    }

    func transfer(endpoint: Int, _ token: Token, _ data: [UInt8]) -> Packet {
        if endpoint == 0 { return controlTransfer(token, data) }
        guard configuration != 0 else { return .stall }
        switch (endpoint, token) {
        case (1, .input): return storage.bulkIn()
        case (2, .output): return storage.bulkOut(data)
        default: return .stall
        }
    }

    private func controlTransfer(_ token: Token, _ data: [UInt8]) -> Packet {
        switch (token, control) {
        case (.setup, _):
            guard data.count == 8 else { control = .stalled; return .ack }
            control = request(data)
            return .ack
        case (.input, .dataIn(let bytes, let index)):
            // A short (or zero-length) packet ends the data stage; after a full one the host
            // either has wLength bytes and moves to the status stage or asks again.
            let end = min(index + 64, bytes.count)
            control = end - index < 64 ? .statusOut : .dataIn(bytes, end)
            return .data(Array(bytes[index..<end]))
        case (.output, .dataIn), (.output, .statusOut):
            // Status stage of a read (or the host ending the data stage early).
            guard data.isEmpty else { control = .stalled; return .stall }
            control = .idle
            return .ack
        case (.input, .statusIn):
            control = .idle
            if let next = pendingAddress { address = next; pendingAddress = nil }
            return .data([])
        default:
            control = .stalled
            return .stall
        }
    }

    /// Decode one SETUP packet. Unsupported requests stall the following stage
    /// (a protocol stall, cleared by the next SETUP).
    private func request(_ setup: [UInt8]) -> Control {
        let type = setup[0], request = setup[1]
        let value = Int(setup[2]) | Int(setup[3]) << 8
        let index = Int(setup[4]) | Int(setup[5]) << 8
        let length = Int(setup[6]) | Int(setup[7]) << 8
        func reply(_ bytes: [UInt8]) -> Control { .dataIn(Array(bytes.prefix(length)), 0) }
        switch (type, request) {
        case (0x80, 6):
            guard let descriptor = descriptor(type: value >> 8, index: value & 0xFF) else { return .stalled }
            return reply(descriptor)
        case (0x00, 5) where value < 128 && length == 0:
            pendingAddress = UInt8(value)
            return .statusIn
        case (0x00, 9) where value <= 1 && length == 0:
            guard address != 0 else { return .stalled }
            configuration = UInt8(value)
            storage.clearHalt(input: true); storage.clearHalt(input: false)
            return .statusIn
        case (0x80, 8): return reply([configuration])
        case (0x80, 0): return reply([0, 0])          // bus powered, no remote wakeup
        case (0x81, 0) where index == 0: return reply([0, 0])
        case (0x82, 0):
            let halted = index == 0x81 ? storage.inputHalted : index == 0x02 ? storage.outputHalted : false
            guard [0x00, 0x80, 0x81, 0x02].contains(index) else { return .stalled }
            return reply([halted ? 1 : 0, 0])
        case (0x00, 1) where value == 1, (0x00, 3) where value == 1:
            return .statusIn                            // DEVICE_REMOTE_WAKEUP: accepted, never used
        case (0x02, 1) where value == 0:             // CLEAR_FEATURE(ENDPOINT_HALT)
            switch index {
            case 0x81: storage.clearHalt(input: true)
            case 0x02: storage.clearHalt(input: false)
            case 0x00, 0x80: break
            default: return .stalled
            }
            return .statusIn
        case (0x81, 10) where index == 0 && configuration != 0: return reply([0])
        case (0x01, 11) where index == 0 && value == 0 && configuration != 0: return .statusIn
        case (0x21, 0xFF) where index == 0 && value == 0 && length == 0: // Bulk-Only Mass Storage Reset
            storage.bulkOnlyReset()
            return .statusIn
        case (0xA1, 0xFE) where index == 0 && value == 0 && length == 1: // Get Max LUN
            return reply([0])
        default:
            return .stalled
        }
    }

    private func descriptor(type: Int, index: Int) -> [UInt8]? {
        switch (type, index) {
        case (1, 0):
            return [18, 1, 0x10, 0x01, 0, 0, 0, 64, 0x09, 0x12, 0x01, 0x00, 0x00, 0x01, 1, 2, 3, 1]
        case (2, 0):
            return [9, 2, 32, 0, 1, 1, 0, 0x80, 50,
                    9, 4, 0, 0, 2, 8, 6, 0x50, 0,
                    7, 5, 0x81, 2, 64, 0, 0,
                    7, 5, 0x02, 2, 64, 0, 0]
        case (3, 0): return [4, 3, 0x09, 0x04]
        case (3, 1): return Self.string("BeigeBox")
        case (3, 2): return Self.string("USB Storage")
        case (3, 3): return Self.string("BB0000000001") // BOT 4.1.1: at least 12 hex digits
        default: return nil
        }
    }

    private static func string(_ text: String) -> [UInt8] {
        let units = Array(text.utf16)
        return [UInt8(2 + units.count * 2), 3] + units.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }
}
