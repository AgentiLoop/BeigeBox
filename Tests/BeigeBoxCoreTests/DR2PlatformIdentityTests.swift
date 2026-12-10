import Foundation
import XCTest
@testable import BeigeBoxCore

final class DR2PlatformIdentityTests: XCTestCase {
    func testLocalGossamerIdentityTrace() throws {
        try traceIdentity(propertyName: "compatible")
    }

    func testLocalGossamerModelOnlyTrace() throws {
        try traceIdentity(propertyName: "model")
    }

    func testLocalGossamerDBDMAWithoutRegistersTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true)
    }

    func testLocalGossamerAAPLAddressTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address")
    }

    func testLocalGossamerAssignedAddressesTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "assigned-addresses")
    }

    func testLocalGossamerMissingHammerheadTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true)
    }

    func testLocalGossamerDMARegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true)
    }

    func testLocalGossamerDMARegisterAssignedBaseTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "assigned-addresses", followHammerhead: true, dmaRegisters: true)
    }

    func testLocalGossamerMissingESCCTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true)
    }

    func testLocalGossamerESCCWithoutRegistersTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true)
    }

    func testLocalGossamerMESHWithoutRegistersTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true)
    }

    func testLocalGossamerMESHRegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true)
    }

    func testLocalGossamerMissing53C94Trace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true)
    }

    func testLocalGossamerDAVBUSWithoutRegistersTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus")
    }

    func testLocalGossamerDAVBUSRegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true)
    }

    func testLocalGossamerSoundRegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "sound", audioRegisters: true)
    }

    func testLocalGossamerFloppyWithoutRegistersTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "floppy")
    }

    func testLocalGossamerFloppyRegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "floppy", floppyRegisters: true)
    }

    func testLocalGossamerSWIMRegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "swim", floppyRegisters: true)
    }

    func testLocalGossamerCUDAWithoutRegistersTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "floppy", floppyRegisters: true, viaType: "cuda")
    }

    func testLocalGossamerCUDARegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "floppy", floppyRegisters: true, viaType: "cuda", viaRegisters: true)
    }

    func testLocalGossamerPMURegisterTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "floppy", floppyRegisters: true, viaType: "pmu", viaRegisters: true)
    }

    func testLocalGossamerMissingATATrace() throws {
        try traceATA()
    }

    func testLocalGossamerIDEWithoutRegistersTrace() throws {
        try traceATA(type: "ide")
    }

    func testLocalGossamerIDERegisterTrace() throws {
        try traceATA(type: "ide", registers: true)
    }

    func testLocalGossamerATARegisterTrace() throws {
        try traceATA(type: "ata", registers: true)
    }

    func testLocalGossamerUppercaseATARegisterTrace() throws {
        try traceATA(type: "ATA", registers: true)
    }

    func testLocalGossamerMappedHeathrowTrace() throws {
        try traceATA(type: "ide", registers: true, mappedIO: true)
    }

    func testLocalGossamerKernelWindowHeathrowTrace() throws {
        try traceATA(type: "ide", registers: true, mappedIO: true, ioBase: 0xF3000000)
    }

    func testLocalGossamerSerialInitializationTrace() throws {
        try traceATA(type: "ide", registers: true, mappedIO: true, ioBase: 0xF3000000, followSerial: true)
    }

    func testLocalGossamerPostSerialStartupTrace() throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "floppy", floppyRegisters: true, viaType: "cuda", viaRegisters: true, followATA: true, ataType: "ide", ataRegisters: true, mappedIO: true, ioBase: 0xF3000000, followSerial: true, followStartup: true)
    }

    private func traceATA(type: String? = nil, registers: Bool = false, mappedIO: Bool = false, ioBase: UInt32 = 0x80800000, followSerial: Bool = false) throws {
        try traceIdentity(propertyName: "compatible", dbdmaNode: true, addressProperty: "AAPL,address", followHammerhead: true, dmaRegisters: true, followESCC: true, esccNode: true, meshNode: true, meshRegisters: true, follow53C94: true, audioType: "davbus", audioRegisters: true, floppyConnector: "floppy", floppyRegisters: true, viaType: "cuda", viaRegisters: true, followATA: true, ataType: type, ataRegisters: registers, mappedIO: mappedIO, ioBase: ioBase, followSerial: followSerial)
    }

    private func traceIdentity(propertyName: String, dbdmaNode: Bool = false, addressProperty: String? = nil,
                               followHammerhead: Bool = false, dmaRegisters: Bool = false,
                               followESCC: Bool = false, esccNode: Bool = false,
                               meshNode: Bool = false, meshRegisters: Bool = false,
                               follow53C94: Bool = false, audioType: String? = nil,
                               audioRegisters: Bool = false, floppyConnector: String? = nil,
                               floppyRegisters: Bool = false, viaType: String? = nil,
                               viaRegisters: Bool = false, followATA: Bool = false,
                               ataType: String? = nil, ataRegisters: Bool = false, mappedIO: Bool = false,
                               ioBase: UInt32 = 0x80800000, followSerial: Bool = false, followStartup: Bool = false) throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: URL(fileURLWithPath: path), mode: .flat)
        let cpu = machine.cpu
        func string(_ address: UInt32) -> String {
            guard Int(address) < machine.bus.ramSize else { return "<outside RAM>" }
            return String(decoding: machine.bus.ram[Int(address)..<min(Int(address) + 160, machine.bus.ramSize)].prefix { $0 != 0 }, as: UTF8.self)
        }
        // Counterfactual at the CI boundary: the real loader serializes the added data.
        // No production tree, mapping, guest instruction or media byte is changed.
        let model = Array("AAPL,Gossamer".utf8) + [UInt8(0)]
        var supplied = 0
        var nodeProperties: [String] = []
        var esccProperties: [String] = []
        var meshProperties: [String] = []
        var audioProperties: [String] = []
        var floppyProperties: [String] = []
        var viaProperties: [String] = []
        var ataProperties: [String] = []
        // Sentinel cells test consumption. mappedIO instead uses existing Heathrow decodes;
        // its BAR allocation is diagnostic, not a proposed production firmware contract.
        let addressWords: [UInt32] = [mappedIO ? ioBase : 0x12340000, 0x23450000, 0x34560000, 0x45670000, 0x56780000]
        let addressBytes = addressWords.prefix(addressProperty == "AAPL,address" ? 1 : 5).flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        let registerWords: [UInt32] = mappedIO ? [0x8000, 0xD00, 0] : [0x00012000, 0x00023000, 0x00034000]
        let registerBytes = registerWords.flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        let meshWords: [UInt32] = mappedIO ? [0x10000, 0x100, 0x8000] : [0x00045000, 0x00056000, 0x00067000]
        let meshBytes = meshWords.flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        let audioWords: [UInt32] = mappedIO ? [0x14000, 0x100, 0] : [0x00078000, 0x00089000, 0x0009A000]
        let audioBytes = audioWords.flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        let floppyWords: [UInt32] = mappedIO ? [0x15000, 0x1000, 0] : [0x000AB000, 0x000BC000, 0x000CD000]
        let floppyBytes = floppyWords.flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        let viaWords: [UInt32] = mappedIO ? [0x16000, 0x2000, 0] : [0x000DE000, 0x000EF000, 0x000F1000]
        let viaBytes = viaWords.flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        let ataWords: [UInt32] = mappedIO ? [0x20000, 0x1000, 0x21000, 0x1000, 0, 0] : [0x00123000, 0x00145000, 0x00167000, 0x00189000, 0x001AB000, 0x001CD000]
        let ataBytes = ataWords.flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        var interfaceError: Error?
        cpu.hostCall = { processor in
            do {
                let array = processor.gpr[3]
                let service = string(try machine.bus.read(array))
                let package = try machine.bus.read(array + 12)
                let property = string(try machine.bus.read(array + 16))
                client.handle(processor)
                if let ataType {
                    if service == "peer" && package == 11 {
                        try machine.bus.write(array + 16, value: 12)
                    } else if service == "parent" && package == 12 {
                        try machine.bus.write(array + 16, value: 1)
                    } else if package == 12 && service == "nextprop" {
                        let next = property.isEmpty ? "device_type" : (property == "device_type" ? "name" : (property == "name" && ataRegisters ? "reg" : ""))
                        let buffer = try machine.bus.read(array + 20)
                        for (offset, byte) in (Array(next.utf8) + [0]).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        try machine.bus.write(array + 24, value: next.isEmpty ? 0 : 1)
                    } else if package == 12 && (service == "getprop" || service == "getproplen") && (property == "name" || property == "device_type" || (property == "reg" && ataRegisters)) {
                        let bytes = property == "reg" ? ataBytes : Array(ataType.utf8) + [UInt8(0)]
                        if service == "getprop" {
                            ataProperties.append(property)
                            let buffer = try machine.bus.read(array + 20)
                            let count = try machine.bus.read(array + 24)
                            for (offset, byte) in bytes.prefix(Int(count)).enumerated() {
                                try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                            }
                        }
                        try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(bytes.count))
                    }
                }
                if let viaType {
                    if service == "peer" && package == 10 {
                        try machine.bus.write(array + 16, value: 11)
                    } else if service == "parent" && package == 11 {
                        try machine.bus.write(array + 16, value: 1)
                    } else if package == 11 && service == "nextprop" {
                        let next = property.isEmpty ? "device_type" : (property == "device_type" ? "name" : (property == "name" && viaRegisters ? "reg" : ""))
                        let buffer = try machine.bus.read(array + 20)
                        for (offset, byte) in (Array(next.utf8) + [0]).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        try machine.bus.write(array + 24, value: next.isEmpty ? 0 : 1)
                    } else if package == 11 && (service == "getprop" || service == "getproplen") && (property == "name" || property == "device_type" || (property == "reg" && viaRegisters)) {
                        let bytes = property == "reg" ? viaBytes : Array(viaType.utf8) + [UInt8(0)]
                        if service == "getprop" {
                            viaProperties.append(property)
                            let buffer = try machine.bus.read(array + 20)
                            let count = try machine.bus.read(array + 24)
                            for (offset, byte) in bytes.prefix(Int(count)).enumerated() {
                                try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                            }
                        }
                        try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(bytes.count))
                    }
                }
                if let floppyConnector {
                    if service == "peer" && package == 9 {
                        try machine.bus.write(array + 16, value: 10)
                    } else if service == "parent" && package == 10 {
                        try machine.bus.write(array + 16, value: 1)
                    } else if package == 10 && service == "nextprop" {
                        let next = property.isEmpty ? "AAPL,connector" : (property == "AAPL,connector" ? "name" : (property == "name" && floppyRegisters ? "reg" : ""))
                        let buffer = try machine.bus.read(array + 20)
                        for (offset, byte) in (Array(next.utf8) + [0]).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        try machine.bus.write(array + 24, value: next.isEmpty ? 0 : 1)
                    } else if package == 10 && (service == "getprop" || service == "getproplen") && (property == "name" || property == "AAPL,connector" || (property == "reg" && floppyRegisters)) {
                        let bytes = property == "reg" ? floppyBytes : Array(floppyConnector.utf8) + [UInt8(0)]
                        if service == "getprop" {
                            floppyProperties.append(property)
                            let buffer = try machine.bus.read(array + 20)
                            let count = try machine.bus.read(array + 24)
                            for (offset, byte) in bytes.prefix(Int(count)).enumerated() {
                                try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                            }
                        }
                        try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(bytes.count))
                    }
                }
                if let audioType {
                    if service == "peer" && package == 8 {
                        try machine.bus.write(array + 16, value: 9)
                    } else if service == "parent" && package == 9 {
                        try machine.bus.write(array + 16, value: 1)
                    } else if package == 9 && service == "nextprop" {
                        let next = property.isEmpty ? "device_type" : (property == "device_type" ? "name" : (property == "name" && audioRegisters ? "reg" : ""))
                        let buffer = try machine.bus.read(array + 20)
                        for (offset, byte) in (Array(next.utf8) + [0]).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        try machine.bus.write(array + 24, value: next.isEmpty ? 0 : 1)
                    } else if package == 9 && (service == "getprop" || service == "getproplen") && (property == "name" || property == "device_type" || (property == "reg" && audioRegisters)) {
                        let bytes = property == "reg" ? audioBytes : Array(audioType.utf8) + [UInt8(0)]
                        if service == "getprop" {
                            audioProperties.append(property)
                            let buffer = try machine.bus.read(array + 20)
                            let count = try machine.bus.read(array + 24)
                            for (offset, byte) in bytes.prefix(Int(count)).enumerated() {
                                try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                            }
                        }
                        try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(bytes.count))
                    }
                }
                if meshNode {
                    if service == "peer" && package == 7 {
                        try machine.bus.write(array + 16, value: 8)
                    } else if service == "parent" && package == 8 {
                        try machine.bus.write(array + 16, value: 1)
                    } else if package == 8 && service == "nextprop" {
                        let next = property.isEmpty ? "name" : (property == "name" && meshRegisters ? "reg" : "")
                        let buffer = try machine.bus.read(array + 20)
                        for (offset, byte) in (Array(next.utf8) + [0]).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        try machine.bus.write(array + 24, value: next.isEmpty ? 0 : 1)
                    } else if package == 8 && (service == "getprop" || service == "getproplen") && (property == "name" || (property == "reg" && meshRegisters)) {
                        let bytes = property == "reg" ? meshBytes : Array("mesh".utf8) + [UInt8(0)]
                        if service == "getprop" {
                            meshProperties.append(property)
                            let buffer = try machine.bus.read(array + 20)
                            let count = try machine.bus.read(array + 24)
                            for (offset, byte) in bytes.prefix(Int(count)).enumerated() {
                                try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                            }
                        }
                        try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(bytes.count))
                    }
                }
                if esccNode {
                    if service == "peer" && package == 6 {
                        try machine.bus.write(array + 16, value: 7)
                    } else if service == "parent" && package == 7 {
                        try machine.bus.write(array + 16, value: 1)
                    } else if package == 7 && service == "nextprop" {
                        let next = property.isEmpty ? "device_type" : (property == "device_type" ? "name" : "")
                        let buffer = try machine.bus.read(array + 20)
                        for (offset, byte) in (Array(next.utf8) + [0]).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        try machine.bus.write(array + 24, value: next.isEmpty ? 0 : 1)
                    } else if package == 7 && (service == "getprop" || service == "getproplen") && (property == "name" || property == "device_type") {
                        let bytes = Array("escc".utf8) + [UInt8(0)]
                        if service == "getprop" {
                            esccProperties.append(property)
                            let buffer = try machine.bus.read(array + 20)
                            let count = try machine.bus.read(array + 24)
                            for (offset, byte) in bytes.prefix(Int(count)).enumerated() {
                                try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                            }
                        }
                        try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(bytes.count))
                    }
                }
                if dbdmaNode {
                    if service == "peer" && package == 5 {
                        try machine.bus.write(array + 16, value: 6)
                    } else if service == "parent" && package == 6 {
                        try machine.bus.write(array + 16, value: 1)
                    } else if package == 6 && service == "nextprop" {
                        let next = property.isEmpty ? "device_type" : (property == "device_type" ? "name" : (property == "name" ? addressProperty ?? "" : (property == addressProperty && dmaRegisters ? "reg" : "")))
                        let buffer = try machine.bus.read(array + 20)
                        for (offset, byte) in (Array(next.utf8) + [0]).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        try machine.bus.write(array + 24, value: next.isEmpty ? 0 : 1)
                    } else if package == 6 && (service == "getprop" || service == "getproplen") && (property == "name" || property == "device_type" || property == addressProperty || (property == "reg" && dmaRegisters)) {
                        let bytes = property == "reg" ? registerBytes : property == addressProperty ? addressBytes : Array("dbdma".utf8) + [UInt8(0)]
                        if service == "getprop" {
                            nodeProperties.append(property)
                            let buffer = try machine.bus.read(array + 20)
                            let count = try machine.bus.read(array + 24)
                            for (offset, byte) in bytes.prefix(Int(count)).enumerated() {
                                try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                            }
                        }
                        try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(bytes.count))
                    }
                }
                guard package == 1 else { return }
                if service == "nextprop" && property == "name" {
                    let buffer = try machine.bus.read(array + 20)
                    for (offset, byte) in (Array(propertyName.utf8) + [0]).enumerated() {
                        try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                    }
                    try machine.bus.write(array + 24, value: 1)
                } else if service == "nextprop" && property == propertyName {
                    let buffer = try machine.bus.read(array + 20)
                    try machine.bus.write(buffer, width: 1, value: 0)
                    try machine.bus.write(array + 24, value: 0)
                } else if property == propertyName && (service == "getprop" || service == "getproplen") {
                    if service == "getprop" {
                        let buffer = try machine.bus.read(array + 20)
                        let count = try machine.bus.read(array + 24)
                        for (offset, byte) in model.prefix(Int(count)).enumerated() {
                            try machine.bus.write(buffer + UInt32(offset), width: 1, value: UInt32(byte))
                        }
                        supplied += 1
                    }
                    try machine.bus.write(array + (service == "getprop" ? 28 : 20), value: UInt32(model.count))
                }
            } catch { interfaceError = error }
        }
        cpu.ibat = [0x1FFE, 2, 0, 0, 0, 0, 0, 0]
        cpu.dbat = cpu.ibat
        if mappedIO {
            // Diagnostic firmware allocation, not a measured board reset or production contract.
            try machine.heathrow.write(offset: 0x10, width: 4, value: addressWords[0].byteSwapped)
            try machine.heathrow.write(offset: 4, width: 2, value: 0x0200)
            cpu.dbat[2] = addressWords[0] | 0xE
            cpu.dbat[3] = addressWords[0] | 0x2A
            XCTAssertTrue(machine.pciMemory.claims(addressWords[0] + 0x16000, for: machine.heathrow))
        }
        var fault: (UInt32, UInt32, UInt32)?
        cpu.exceptionHook = { vector, pc, status in fault = (vector, pc, status) }
        try machine.run(42_000_000)
        var ioWrites: [(UInt32, Int, UInt32)] = []
        var serialDelayIterations = 0
        var serialDelayFinal: UInt32?
        if mappedIO {
            machine.bus.accessHook = { [unowned machine] address, width, write, value in
                if write && machine.heathrow.decodes(address) { ioWrites.append((address, width, value)) }
            }
        }
        var entered = false
        var unsupported = false
        var comparisons: [String] = []
        var tail: [String] = []
        var stop = "budget"
        var dispatchCalls = 0
        var messages: [String] = []
        var queries: [String] = []
        var ioSearches = 0
        var ioSearchResult: UInt32?
        var ioNode: UInt32?
        var addressQueries: [String] = []
        var addressResults: [UInt32] = []
        var deviceTypes: [String] = []
        var consumedAddress: UInt32?
        var nextSearch: [String] = []
        var hammerheadResult: UInt32?
        var successorSearches: [[String]] = []
        var successorResults: [UInt32] = []
        var optionalBases: [UInt32] = []
        var dmaRegisterQuery: String?
        var dmaRegisterResult: UInt32?
        var consumedDMAOffset: UInt32?
        var combinedDMABase: UInt32?
        var dmaNextSearch: [String] = []
        var esccResult: UInt32?
        var serialOffset: UInt32?
        var serialBase: UInt32?
        var meshSearch: [String] = []
        var meshResult: UInt32?
        var meshPackage: UInt32?
        var meshRegisterQueries: [String] = []
        var meshRegisterResults: [UInt32] = []
        var meshOffsets: [UInt32] = []
        var meshBases: [UInt32] = []
        var meshSecondSearch: [String] = []
        var meshNextSearch: [String] = []
        var scsiExternalResult: UInt32?
        var scsiExternalOffset: UInt32?
        var scsiExternalBase: UInt32?
        var scsiExternalDestination: UInt32?
        var audioSearches: [[String]] = []
        var audioResults: [UInt32] = []
        var audioPackage: UInt32?
        var audioRegisterQuery: String?
        var audioRegisterResult: UInt32?
        var audioOffset: UInt32?
        var audioBase: UInt32?
        var audioDestination: UInt32?
        var floppySearches: [[String]] = []
        var floppyResults: [UInt32] = []
        var floppyPackage: UInt32?
        var floppyRegisterQuery: String?
        var floppyRegisterResult: UInt32?
        var floppyOffset: UInt32?
        var floppyBase: UInt32?
        var floppyDestination: UInt32?
        var floppySuccessors: [[String]] = []
        var floppySuccessorResults: [UInt32] = []
        var ethernetOffset: UInt32?
        var ethernetBase: UInt32?
        var ethernetDestination: UInt32?
        var viaPackage: UInt32?
        var viaRegisterQuery: String?
        var viaRegisterResult: UInt32?
        var viaOffset: UInt32?
        var viaBase: UInt32?
        var viaDestination: UInt32?
        var viaController: UInt32?
        var nvramSearches: [[String]] = []
        var nvramResults: [UInt32] = []
        var nvramOffsets: [UInt32] = []
        var nvramBases: [UInt32] = []
        var ataArguments: [UInt32] = []
        var ataSearches: [[String]] = []
        var ataResults: [UInt32] = []
        var ataPackages: [UInt32] = []
        var ataRegisterQueries: [String] = []
        var ataRegisterResults: [UInt32] = []
        var ataLoads: [UInt32] = []
        var ataOffsets: [UInt32] = []
        var ataBases: [UInt32] = []
        var ataDestinations: [UInt32] = []
        for _ in 0..<2_000_000 {
            if fault != nil { stop = "CPU exception"; break }
            if client.exited { stop = "client exit"; break }
            if cpu.pc == 0x123730 { entered = true }
            if entered {
                let instruction = try cpu.fetchInstruction()
                if mappedIO && cpu.pc == 0x11E014 {
                    if followSerial {
                        for _ in 0..<25_000_000 {
                            if fault != nil || client.exited || cpu.pc == 0x11DD54 { break }
                            if cpu.pc == 0x91B5C { messages.append(string(cpu.gpr[3])) }
                            if cpu.pc == 0x11DC64 { serialDelayIterations += 1 }
                            if cpu.pc == 0x11DC80 { serialDelayFinal = try machine.bus.read(cpu.gpr[1] + 0x38) }
                            try machine.run(1)
                        }
                    }
                    stop = followSerial ? "serial initialization" : "serial MMIO write"
                    break
                }
                tail.append("pc=\(String(cpu.pc, radix: 16)) op=\(String(instruction, radix: 16)) r3=\(String(cpu.gpr[3], radix: 16)) r4=\(String(cpu.gpr[4], radix: 16))")
                if tail.count > 32 { tail.removeFirst() }
                if followATA {
                    if cpu.pc == 0x1A8DC8 { ataArguments.append(cpu.gpr[3]) }
                    if [0x1A8DF0, 0x1A8E98, 0x1A8F04].contains(cpu.pc) {
                        ataSearches.append([string(cpu.gpr[3]), string(cpu.gpr[4])])
                    }
                    if [0x1A8DF4, 0x1A8E9C, 0x1A8F08].contains(cpu.pc) { ataResults.append(cpu.gpr[3]) }
                    if [0x1A8E10, 0x1A8EB8, 0x1A8F24].contains(cpu.pc) {
                        let package = try machine.bus.read(cpu.gpr[1] + 0x38)
                        XCTAssertEqual(cpu.gpr[3], package)
                        ataPackages.append(package)
                        ataRegisterQueries.append(string(cpu.gpr[4]))
                    }
                    if [0x1A8E14, 0x1A8EBC, 0x1A8F28].contains(cpu.pc) {
                        ataRegisterResults.append(cpu.gpr[3])
                        if ataRegisters {
                            let pointer = try machine.bus.read(cpu.gpr[1] + 0x3C)
                            XCTAssertEqual(try machine.bus.read(cpu.gpr[1] + 0x40), UInt32(ataBytes.count))
                            for (offset, byte) in ataBytes.enumerated() {
                                XCTAssertEqual(try machine.bus.read(pointer + UInt32(offset), width: 1), UInt32(byte))
                            }
                        }
                    }
                    if [0x1A8E20, 0x1A8EC8, 0x1A8F34].contains(cpu.pc) {
                        XCTAssertEqual(instruction, 0x81690000)
                        ataLoads.append(try machine.bus.read(cpu.gpr[9]))
                    }
                    if cpu.pc == 0x1A8E2C { XCTAssertEqual(cpu.gpr[9], 0x1FE) }
                    if cpu.pc == 0x1A813C || cpu.pc == 0x1A8150 { ataOffsets.append(cpu.gpr[3]) }
                    if cpu.pc == 0x1A8144 || cpu.pc == 0x1A8158 {
                        let displacement: UInt32 = cpu.pc == 0x1A8144 ? 0x54 : 0x58
                        XCTAssertEqual(instruction, 0x907D0000 | displacement)
                        ataBases.append(cpu.gpr[3])
                        ataDestinations.append(cpu.gpr[29] + displacement)
                    }
                    // Both offset stores are complete; sentinel addresses must not be used as hardware.
                    if cpu.pc == 0x1A815C && !mappedIO { stop = "ATA offsets"; break }
                }
                if let viaType {
                    if cpu.pc == 0x1A8BF0 || cpu.pc == 0x1A8C20 {
                        XCTAssertEqual(instruction, viaType == "cuda" ? 0x93E90018 : 0x90690018)
                        XCTAssertEqual(cpu.gpr[9] + 0x18, 0x25AA50)
                        viaController = cpu.gpr[viaType == "cuda" ? 31 : 3]
                    }
                    if cpu.pc == 0x1A8C30 { viaPackage = try machine.bus.read(cpu.gpr[1] + 0x38) }
                    if cpu.pc == 0x1A8C44 {
                        XCTAssertEqual(cpu.gpr[3], viaPackage)
                        viaRegisterQuery = string(cpu.gpr[4])
                    }
                    if cpu.pc == 0x1A8C48 {
                        viaRegisterResult = cpu.gpr[3]
                        if viaRegisters {
                            let pointer = try machine.bus.read(cpu.gpr[1] + 0x3C)
                            XCTAssertEqual(try machine.bus.read(cpu.gpr[1] + 0x40), UInt32(viaBytes.count))
                            for (offset, byte) in viaBytes.enumerated() {
                                XCTAssertEqual(try machine.bus.read(pointer + UInt32(offset), width: 1), UInt32(byte))
                            }
                        }
                    }
                    if cpu.pc == 0x1A8C54 { XCTAssertEqual(instruction, 0x80690000) }
                    if cpu.pc == 0x1A8108 { viaOffset = cpu.gpr[3] }
                    if cpu.pc == 0x1A8110 {
                        XCTAssertEqual(instruction, 0x907D0048)
                        viaBase = cpu.gpr[3]
                        viaDestination = cpu.gpr[29] + 0x48
                    }
                    if cpu.pc == 0x1A8CD0 || cpu.pc == 0x1A8D5C {
                        nvramSearches.append([string(cpu.gpr[3]), string(cpu.gpr[4])])
                    }
                    if cpu.pc == 0x1A8CD4 || cpu.pc == 0x1A8D60 { nvramResults.append(cpu.gpr[3]) }
                    if cpu.pc == 0x1A8118 || cpu.pc == 0x1A8128 { nvramOffsets.append(cpu.gpr[3]) }
                    if cpu.pc == 0x1A8120 || cpu.pc == 0x1A8130 {
                        XCTAssertEqual(instruction, cpu.pc == 0x1A8120 ? 0x907D004C : 0x907D0050)
                        nvramBases.append(cpu.gpr[3])
                    }
                    // Stop before any access to the deliberately unmapped sentinel bases.
                    if cpu.pc == 0x1A8134 && !followATA { stop = "VIA and NVRAM offsets"; break }
                }
                if floppyConnector != nil {
                    if cpu.pc == 0x1A8AA8 { floppyPackage = try machine.bus.read(cpu.gpr[1] + 0x38) }
                    if cpu.pc == 0x1A8ABC {
                        XCTAssertEqual(cpu.gpr[3], floppyPackage)
                        floppyRegisterQuery = string(cpu.gpr[4])
                    }
                    if cpu.pc == 0x1A8AC0 {
                        floppyRegisterResult = cpu.gpr[3]
                        if floppyRegisters {
                            let pointer = try machine.bus.read(cpu.gpr[1] + 0x3C)
                            XCTAssertEqual(try machine.bus.read(cpu.gpr[1] + 0x40), UInt32(floppyBytes.count))
                            for (offset, byte) in floppyBytes.enumerated() {
                                XCTAssertEqual(try machine.bus.read(pointer + UInt32(offset), width: 1), UInt32(byte))
                            }
                        }
                    }
                    if cpu.pc == 0x1A8ACC { XCTAssertEqual(instruction, 0x80690000) }
                    if cpu.pc == 0x1A80E8 { floppyOffset = cpu.gpr[3] }
                    if cpu.pc == 0x1A80F0 {
                        XCTAssertEqual(instruction, 0x907D0040)
                        floppyBase = cpu.gpr[3]
                        floppyDestination = cpu.gpr[29] + 0x40
                    }
                    if [0x1A8B48, 0x1A8BDC, 0x1A8C0C].contains(cpu.pc) {
                        floppySuccessors.append([string(cpu.gpr[3]), string(cpu.gpr[4])])
                    }
                    if [0x1A8B4C, 0x1A8BE0, 0x1A8C10].contains(cpu.pc) {
                        floppySuccessorResults.append(cpu.gpr[3])
                    }
                    if cpu.pc == 0x1A80F8 { ethernetOffset = cpu.gpr[3] }
                    if cpu.pc == 0x1A8100 {
                        XCTAssertEqual(instruction, 0x907D0044)
                        ethernetBase = cpu.gpr[3]
                        ethernetDestination = cpu.gpr[29] + 0x44
                    }
                }
                if audioType != nil {
                    if cpu.pc == 0x1A89DC { audioPackage = try machine.bus.read(cpu.gpr[1] + 0x38) }
                    if cpu.pc == 0x1A89F0 {
                        XCTAssertEqual(cpu.gpr[3], audioPackage)
                        audioRegisterQuery = string(cpu.gpr[4])
                    }
                    if cpu.pc == 0x1A89F4 {
                        audioRegisterResult = cpu.gpr[3]
                        if audioRegisters {
                            let pointer = try machine.bus.read(cpu.gpr[1] + 0x3C)
                            XCTAssertEqual(try machine.bus.read(cpu.gpr[1] + 0x40), UInt32(audioBytes.count))
                            for (offset, byte) in audioBytes.enumerated() {
                                XCTAssertEqual(try machine.bus.read(pointer + UInt32(offset), width: 1), UInt32(byte))
                            }
                        }
                    }
                    if cpu.pc == 0x1A8A00 { XCTAssertEqual(instruction, 0x80690000) }
                    if cpu.pc == 0x1A80D8 { audioOffset = cpu.gpr[3] }
                    if cpu.pc == 0x1A80E0 {
                        XCTAssertEqual(instruction, 0x907D003C)
                        audioBase = cpu.gpr[3]
                        audioDestination = cpu.gpr[29] + 0x3C
                    }
                    if cpu.pc == 0x1A8A80 || cpu.pc == 0x1A8A9C {
                        floppySearches.append([string(cpu.gpr[3]), string(cpu.gpr[4])])
                    }
                    if cpu.pc == 0x1A8A84 || cpu.pc == 0x1A8AA0 {
                        floppyResults.append(cpu.gpr[3])
                    }
                }
                if follow53C94 {
                    if cpu.pc == 0x1A8928 { scsiExternalResult = cpu.gpr[3] }
                    if cpu.pc == 0x1A80C8 { scsiExternalOffset = cpu.gpr[3] }
                    if cpu.pc == 0x1A80D0 {
                        XCTAssertEqual(instruction, 0x907D0038)
                        scsiExternalBase = cpu.gpr[3]
                        scsiExternalDestination = cpu.gpr[29] + 0x38
                    }
                    if cpu.pc == 0x1A89B4 || cpu.pc == 0x1A89D0 {
                        audioSearches.append([string(cpu.gpr[3]), string(cpu.gpr[4])])
                    }
                    if cpu.pc == 0x1A89B8 || cpu.pc == 0x1A89D4 {
                        audioResults.append(cpu.gpr[3])
                    }
                }
                if meshNode {
                    if cpu.pc == 0x1A87D8 { meshPackage = try machine.bus.read(cpu.gpr[1] + 0x38) }
                    if cpu.pc == 0x1A887C { meshSecondSearch = [string(cpu.gpr[3]), string(cpu.gpr[4])] }
                    if cpu.pc == 0x1A87F4 || cpu.pc == 0x1A889C {
                        XCTAssertEqual(cpu.gpr[3], meshPackage)
                        meshRegisterQueries.append(string(cpu.gpr[4]))
                    }
                    if cpu.pc == 0x1A87F8 || cpu.pc == 0x1A88A0 {
                        meshRegisterResults.append(cpu.gpr[3])
                        if meshRegisters {
                            let pointer = try machine.bus.read(cpu.gpr[1] + 0x3C)
                            XCTAssertEqual(try machine.bus.read(cpu.gpr[1] + 0x40), UInt32(meshBytes.count))
                            for (offset, byte) in meshBytes.enumerated() {
                                XCTAssertEqual(try machine.bus.read(pointer + UInt32(offset), width: 1), UInt32(byte))
                            }
                        }
                    }
                    if cpu.pc == 0x1A80A8 || cpu.pc == 0x1A80B8 { meshOffsets.append(cpu.gpr[3]) }
                    if cpu.pc == 0x1A80B0 || cpu.pc == 0x1A80C0 { meshBases.append(cpu.gpr[3]) }
                    if cpu.pc == 0x1A8924 {
                        meshNextSearch = [string(cpu.gpr[3]), string(cpu.gpr[4])]
                        if !follow53C94 {
                            stop = "MESH successor"
                            break
                        }
                    }
                }
                if followESCC && cpu.pc == 0x1A8760 { esccResult = cpu.gpr[3] }
                if followESCC {
                    if cpu.pc == 0x1A877C { XCTAssertEqual(instruction, 0x3C600001) }
                    if cpu.pc == 0x1A8780 { XCTAssertEqual(instruction, 0x60632000) }
                    if cpu.pc == 0x1A8098 { serialOffset = cpu.gpr[3] }
                    if cpu.pc == 0x1A80A0 { serialBase = cpu.gpr[3] }
                    if cpu.pc == 0x1A87D4 { meshSearch = [string(cpu.gpr[3]), string(cpu.gpr[4])] }
                    if cpu.pc == 0x1A87D8 { meshResult = cpu.gpr[3] }
                }
                if dmaRegisters {
                    if cpu.pc == 0x1A8088 { consumedDMAOffset = cpu.gpr[3] }
                    if cpu.pc == 0x1A8090 { combinedDMABase = cpu.gpr[3] }
                    if cpu.pc == 0x1A875C {
                        dmaNextSearch = [string(cpu.gpr[3]), string(cpu.gpr[4])]
                        if !followESCC {
                            stop = "DMA successor"
                            break
                        }
                    }
                }
                if followHammerhead && cpu.pc == 0x1A8580 { hammerheadResult = cpu.gpr[3] }
                if followHammerhead {
                    if [0x1A8598, 0x1A8628, 0x1A86B4].contains(cpu.pc) {
                        successorSearches.append([string(cpu.gpr[3]), string(cpu.gpr[4])])
                    }
                    if [0x1A859C, 0x1A862C, 0x1A86B8].contains(cpu.pc) {
                        successorResults.append(cpu.gpr[3])
                    }
                    if cpu.pc == 0x1A8078 || cpu.pc == 0x1A8080 {
                        optionalBases.append(cpu.gpr[3])
                    }
                    if cpu.pc == 0x1A86D4 {
                        XCTAssertEqual(cpu.gpr[3], ioNode)
                        dmaRegisterQuery = string(cpu.gpr[4])
                    }
                    if cpu.pc == 0x1A86D8 {
                        dmaRegisterResult = cpu.gpr[3]
                        if dmaRegisters {
                            let pointer = try machine.bus.read(cpu.gpr[1] + 0x3C)
                            XCTAssertEqual(try machine.bus.read(cpu.gpr[1] + 0x40), UInt32(registerBytes.count))
                            for (offset, byte) in registerBytes.enumerated() {
                                XCTAssertEqual(try machine.bus.read(pointer + UInt32(offset), width: 1), UInt32(byte))
                            }
                        }
                    }
                }
                if addressProperty != nil && cpu.pc == 0x1A805C {
                    consumedAddress = cpu.gpr[3]
                }
                if addressProperty != nil && cpu.pc == 0x1A857C {
                    nextSearch = [string(cpu.gpr[3]), string(cpu.gpr[4])]
                    if !followHammerhead {
                        stop = "next device search"
                        break
                    }
                }
                if cpu.pc == 0x1A84A4 {
                    ioSearches += 1
                    XCTAssertEqual(string(cpu.gpr[3]), "device_type")
                    XCTAssertEqual(string(cpu.gpr[4]), "dbdma")
                }
                if cpu.pc == 0x1A95F4 && nextSearch.isEmpty && deviceTypes.count < 8 {
                    XCTAssertEqual(string(cpu.gpr[4]), "dbdma")
                    deviceTypes.append(string(cpu.gpr[3]))
                }
                if cpu.pc == 0x1A84A8 {
                    ioSearchResult = cpu.gpr[3]
                    if dbdmaNode { ioNode = try machine.bus.read(cpu.gpr[1] + 0x38) }
                }
                if cpu.pc == 0x1A84C4 || cpu.pc == 0x1A84F0 {
                    XCTAssertEqual(cpu.gpr[3], ioNode)
                    addressQueries.append(string(cpu.gpr[4]))
                }
                if cpu.pc == 0x1A84C8 || cpu.pc == 0x1A84F4 {
                    addressResults.append(cpu.gpr[3])
                    if cpu.gpr[3] == 1 {
                        let pointer = try machine.bus.read(cpu.gpr[1] + 0x3C)
                        XCTAssertEqual(try machine.bus.read(cpu.gpr[1] + 0x40), UInt32(addressBytes.count))
                        for (offset, byte) in addressBytes.enumerated() {
                            XCTAssertEqual(try machine.bus.read(pointer + UInt32(offset), width: 1), UInt32(byte))
                        }
                    }
                }
                if cpu.pc == 0x1172A8 && queries.last != string(cpu.gpr[4]) && queries.count < 32 {
                    queries.append(string(cpu.gpr[4]))
                }
                if cpu.pc == 0x6974 && (0x1A9200..<0x1A9480).contains(cpu.lr) {
                    if propertyName == "compatible" {
                        XCTAssertEqual(string(cpu.gpr[3]), "AAPL,Gossamer")
                    } else {
                        XCTAssertEqual(cpu.gpr[3], 0)
                    }
                    comparisons.append(string(cpu.gpr[4]))
                }
                if cpu.pc == 0x1A9488 { unsupported = true }
                if cpu.pc == 0x91B5C { messages.append(string(cpu.gpr[3])) }
                if cpu.pc == 0x123B78 {
                    dispatchCalls += 1
                    if dispatchCalls == 2 { stop = "recursive dispatch"; break }
                }
            }
            do { try machine.run(1) }
            catch { XCTFail("Guest execution failed: \(error)"); stop = String(describing: error); break }
        }
        XCTAssertTrue(entered)
        XCTAssertNil(interfaceError)
        XCTAssertEqual(supplied, 1)
        XCTAssertEqual(unsupported, propertyName == "model")
        XCTAssertEqual(comparisons.last, propertyName == "compatible" ? "AAPL,Gossamer" : "AAPL,3500")
        if mappedIO {
            XCTAssertEqual(cpu.dbat, [0x1FFE, 0x12, 0xF0001FFE, 0xF000003A, 0, 0, 0, 0])
            XCTAssertEqual(try machine.bus.read(0x11E010), 0x7CA321AE)
            XCTAssertEqual(machine.heathrow.baseAddress, ioBase)
            XCTAssertEqual(machine.heathrow.command, 2)
            XCTAssertTrue(machine.pciMemory.claims(ioBase + 0x12000, for: machine.heathrow))
            XCTAssertTrue(machine.heathrow.unmodeledAccesses.isEmpty)
            if ioBase == 0x80800000 {
                XCTAssertEqual(fault?.0, 0x300)
                XCTAssertEqual(fault?.1, 0x11E010)
                XCTAssertEqual(fault?.2, 0)
                XCTAssertEqual(cpu.dar, ioBase + 0x12000)
                XCTAssertEqual(cpu.dsisr, 0x42000000)
                XCTAssertTrue(ioWrites.isEmpty)
            } else {
                XCTAssertNil(fault)
                XCTAssertEqual(cpu.pc, followSerial ? 0x11DD54 : 0x11E014)
                XCTAssertEqual(ioWrites.count, followSerial ? 70 : 1)
                XCTAssertEqual(ioWrites.first?.0, ioBase + 0x12000)
                XCTAssertEqual(ioWrites.first?.1, 1)
                XCTAssertEqual(ioWrites.first?.2, 9)
                if followSerial {
                    // The guest executes the delay itself; no counter, PC or instruction patch.
                    XCTAssertEqual(serialDelayIterations, 1_000_000)
                    XCTAssertEqual(serialDelayFinal, 1_000_000)
                    let delayWords: [UInt32] = [0x80010038, 0x30000001, 0x90010038, 0x80010038, 0x80010038, 0x7C804800, 0x40A5FFE8]
                    for (index, word) in delayWords.enumerated() {
                        XCTAssertEqual(try machine.bus.read(0x11DC64 + UInt32(index * 4)), word)
                    }
                    XCTAssertEqual(try machine.bus.read(0x1CF1E0), 1)
                    let channelB: [UInt32] = [9, 64, 4, 68, 3, 192, 5, 226, 2, 0, 10, 0, 11, 80, 12, 1, 13, 0, 3, 193, 5, 234, 14, 1, 15, 0, 0, 16, 0, 16, 1, 18, 9, 10]
                    var channelA = channelB
                    channelA[1] = 128
                    XCTAssertEqual(ioWrites.map { $0.0 }, Array(repeating: ioBase + 0x12000, count: 36) + Array(repeating: ioBase + 0x12002, count: 34))
                    XCTAssertEqual(ioWrites.map { $0.1 }, Array(repeating: 1, count: 70))
                    XCTAssertEqual(ioWrites.map { $0.2 }, [9, 192] + channelB + channelA)
                    XCTAssertFalse(client.exited)
                }
            }
        } else {
            XCTAssertNil(fault)
        }
        XCTAssertEqual(dispatchCalls, viaRegisters ? 0 : follow53C94 || addressProperty == nil || (followHammerhead && !dmaRegisters) || (followESCC && !meshRegisters) ? 2 : 0)
        XCTAssertEqual(messages, viaRegisters ? [] : floppyRegisters ? ["panic: Uhmmm.. I can't get this machine's via offset\n"] : audioRegisters ? ["panic: Uhmmm.. I can't get this machine's floppy offset\n"] : follow53C94 ? ["panic: Uhmmm.. I can't get this machine's audio offset\n"] : meshRegisters ? [] : followESCC ? [esccNode
            ? "panic: Uhmmm.. I can't get this machine's scsi internal offset\n"
            : "panic: Uhmmm.. I can't get this machine's serial offset\n"] : followHammerhead && !dmaRegisters ? ["panic: Uhmmm.. I can't get this machine's dma offset\n"] : addressProperty != nil ? [] : [propertyName == "compatible"
            ? "panic: Uhmmm.. I can't get this machine's io base address\n"
            : "panic: Unsupported machine\n"])
        XCTAssertEqual(nodeProperties, dbdmaNode ? ["device_type", "name"] + (addressProperty.map { [$0] } ?? []) + (dmaRegisters ? ["reg"] : []) : [])
        XCTAssertEqual(ioSearches, propertyName == "compatible" ? 1 : 0)
        if propertyName == "compatible" {
            XCTAssertEqual(ioSearchResult, dbdmaNode ? 1 : UInt32.max)
            XCTAssertEqual(deviceTypes, dbdmaNode ? ["memory", "block", "dbdma"] : ["memory", "block"])
        }
        if dbdmaNode {
            XCTAssertNotNil(ioNode)
            XCTAssertNotEqual(ioNode, 0)
        }
        XCTAssertEqual(addressQueries, dbdmaNode ? (addressProperty == "AAPL,address" ? ["AAPL,address"] : ["AAPL,address", "assigned-addresses"]) : [])
        XCTAssertEqual(addressResults, dbdmaNode ? (addressProperty == "AAPL,address" ? [1] : [UInt32.max, addressProperty == nil ? UInt32.max : 1]) : [])
        if let addressProperty {
            let expected = addressWords[addressProperty == "AAPL,address" ? 0 : 2]
            XCTAssertEqual(consumedAddress, expected)
            XCTAssertEqual(try machine.bus.read(0x25AA78), expected)
            XCTAssertEqual(try machine.bus.read(0x25AA7C), expected)
            XCTAssertEqual(nextSearch, ["name", "hammerhead"])
            if dmaRegisters {
                XCTAssertEqual(consumedDMAOffset, registerWords[0])
                XCTAssertEqual(combinedDMABase, expected + registerWords[0])
                XCTAssertEqual(try machine.bus.read(0x25AA8C), expected + registerWords[0])
                XCTAssertEqual(dmaNextSearch, ["device_type", "escc"])
                print("DR2 DMA offset=\(String(describing: consumedDMAOffset)) base=\(String(describing: combinedDMABase)) next=\(dmaNextSearch)")
            }
            print("DR2 consumed property=\(addressProperty) base=\(String(expected, radix: 16)) nextSearch=\(nextSearch)")
        }
        print("DR2 io search=\(String(describing: ioSearchResult)) node=\(String(describing: ioNode)) types=\(deviceTypes) addressQueries=\(addressQueries) results=\(addressResults)")
        if followHammerhead {
            XCTAssertEqual(hammerheadResult, UInt32.max)
            XCTAssertEqual(successorSearches, [["name", "fatman"], ["device_type", "open-pic"], ["device_type", "dbdma"]])
            XCTAssertEqual(successorResults, [UInt32.max, UInt32.max, 1])
            XCTAssertEqual(optionalBases, [0, 0])
            XCTAssertEqual(dmaRegisterQuery, "reg")
            XCTAssertEqual(dmaRegisterResult, dmaRegisters ? 1 : UInt32.max)
            if !followESCC { XCTAssertEqual(stop, dmaRegisters ? "DMA successor" : "recursive dispatch") }
            print("DR2 hammerhead absent; successors=\(successorSearches) results=\(successorResults) optionalBases=\(optionalBases) dmaReg=\(String(describing: dmaRegisterResult))")
        }
        print("DR2 Gossamer queries=\(queries)")
        print("DR2 ESCC result=\(String(describing: esccResult))")
        if followESCC {
            XCTAssertEqual(esccResult, esccNode ? 1 : UInt32.max)
            XCTAssertEqual(esccProperties, esccNode ? ["device_type", "name"] : [])
            XCTAssertEqual(stop, mappedIO ? (ioBase == 0x80800000 ? "CPU exception" : followSerial ? "serial initialization" : "serial MMIO write") : followATA ? "ATA offsets" : viaRegisters ? "VIA and NVRAM offsets" : meshRegisters && !follow53C94 ? "MESH successor" : "recursive dispatch")
            XCTAssertEqual(queries, ["compatible", "model", "clock-frequency", "AAPL,address", "reg"])
            XCTAssertEqual(serialOffset, esccNode ? 0x12000 : nil)
            XCTAssertEqual(meshSearch, esccNode ? ["name", "mesh"] : [])
            XCTAssertEqual(meshResult, meshNode ? 1 : esccNode ? UInt32.max : nil)
            if esccNode {
                XCTAssertEqual(serialBase, addressWords[0] + 0x12000)
                XCTAssertEqual(try machine.bus.read(0x25AAA0), addressWords[0] + 0x12000)
            } else {
                XCTAssertNil(serialBase)
            }
            print("DR2 serial offset=\(String(describing: serialOffset)) base=\(String(describing: serialBase)) mesh=\(meshSearch) result=\(String(describing: meshResult))")
        }
        if meshNode {
            XCTAssertNotNil(meshPackage)
            XCTAssertNotEqual(meshPackage, 0)
            XCTAssertEqual(meshProperties, meshRegisters ? ["name", "reg"] : ["name"])
            XCTAssertEqual(meshRegisterQueries, meshRegisters ? ["reg", "reg"] : ["reg"])
            XCTAssertEqual(meshRegisterResults, meshRegisters ? [1, 1] : [UInt32.max])
            XCTAssertEqual(meshOffsets, meshRegisters ? [meshWords[0], meshWords[2]] : [])
            XCTAssertEqual(meshBases, meshRegisters ? [addressWords[0] + meshWords[0], addressWords[0] + meshWords[2]] : [])
            XCTAssertEqual(meshSecondSearch, meshRegisters ? ["name", "mesh"] : [])
            XCTAssertEqual(meshNextSearch, meshRegisters ? ["name", "53c94"] : [])
            if meshRegisters {
                XCTAssertEqual(try machine.bus.read(0x25AAA4), addressWords[0] + meshWords[0])
                XCTAssertEqual(try machine.bus.read(0x25AAA8), addressWords[0] + meshWords[2])
            }
            print("DR2 MESH reg=\(meshRegisterResults) offsets=\(meshOffsets) bases=\(meshBases) next=\(meshNextSearch)")
        }
        if follow53C94 {
            XCTAssertEqual(scsiExternalResult, UInt32.max)
            XCTAssertEqual(scsiExternalOffset, 0)
            XCTAssertEqual(scsiExternalBase, addressWords[0])
            XCTAssertEqual(scsiExternalDestination, 0x25AAAC)
            XCTAssertEqual(try machine.bus.read(0x25AAAC), addressWords[0])
            XCTAssertEqual(audioSearches, audioType == "davbus" ? [["device_type", "davbus"]] : [["device_type", "davbus"], ["device_type", "sound"]])
            XCTAssertEqual(audioResults, audioType == "davbus" ? [1] : [UInt32.max, audioType == "sound" ? 1 : UInt32.max])
            print("DR2 absent 53c94 result=\(String(describing: scsiExternalResult)) offset=\(String(describing: scsiExternalOffset)) base=\(String(describing: scsiExternalBase)) audio=\(audioSearches) results=\(audioResults)")
        }
        if let audioType {
            XCTAssertNotNil(audioPackage)
            XCTAssertNotEqual(audioPackage, 0)
            XCTAssertEqual(audioProperties, ["device_type", "name"] + (audioRegisters ? ["reg"] : []))
            XCTAssertEqual(audioRegisterQuery, "reg")
            XCTAssertEqual(audioRegisterResult, audioRegisters ? 1 : UInt32.max)
            XCTAssertEqual(audioOffset, audioRegisters ? audioWords[0] : nil)
            XCTAssertEqual(audioBase, audioRegisters ? addressWords[0] + audioWords[0] : nil)
            XCTAssertEqual(audioDestination, audioRegisters ? 0x25AAB0 : nil)
            if audioRegisters {
                XCTAssertEqual(try machine.bus.read(0x25AAB0), addressWords[0] + audioWords[0])
            }
            XCTAssertEqual(floppySearches, audioRegisters ? (floppyConnector == "floppy" ? [["AAPL,connector", "floppy"]] : [["AAPL,connector", "floppy"], ["AAPL,connector", "swim"]]) : [])
            XCTAssertEqual(floppyResults, audioRegisters ? (floppyConnector == "floppy" ? [1] : [UInt32.max, floppyConnector == "swim" ? 1 : UInt32.max]) : [])
            print("DR2 audio type=\(audioType) reg=\(String(describing: audioRegisterResult)) offset=\(String(describing: audioOffset)) base=\(String(describing: audioBase)) next=\(floppySearches)")
        }
        if let floppyConnector {
            XCTAssertNotNil(floppyPackage)
            XCTAssertNotEqual(floppyPackage, 0)
            XCTAssertEqual(floppyProperties, ["AAPL,connector", "name"] + (floppyRegisters ? ["reg"] : []))
            XCTAssertEqual(floppyRegisterQuery, "reg")
            XCTAssertEqual(floppyRegisterResult, floppyRegisters ? 1 : UInt32.max)
            XCTAssertEqual(floppyOffset, floppyRegisters ? floppyWords[0] : nil)
            XCTAssertEqual(floppyBase, floppyRegisters ? addressWords[0] + floppyWords[0] : nil)
            XCTAssertEqual(floppyDestination, floppyRegisters ? 0x25AAB4 : nil)
            XCTAssertEqual(ethernetOffset, floppyRegisters ? 0 : nil)
            XCTAssertEqual(ethernetBase, floppyRegisters ? addressWords[0] : nil)
            XCTAssertEqual(ethernetDestination, floppyRegisters ? 0x25AAB8 : nil)
            if floppyRegisters {
                XCTAssertEqual(try machine.bus.read(0x25AAB4), addressWords[0] + floppyWords[0])
                XCTAssertEqual(try machine.bus.read(0x25AAB8), addressWords[0])
            }
            XCTAssertEqual(floppySuccessors, floppyRegisters ? [["AAPL,connector", "ethernet"], ["device_type", "cuda"], ["device_type", "pmu"]] : [])
            XCTAssertEqual(floppySuccessorResults, floppyRegisters ? [UInt32.max, viaType == "cuda" ? 1 : UInt32.max, viaType == "pmu" ? 1 : UInt32.max] : [])
            print("DR2 floppy connector=\(floppyConnector) reg=\(String(describing: floppyRegisterResult)) offset=\(String(describing: floppyOffset)) base=\(String(describing: floppyBase)) next=\(floppySuccessors)")
        }
        if let viaType {
            XCTAssertNotNil(viaPackage)
            XCTAssertNotEqual(viaPackage, 0)
            XCTAssertEqual(viaProperties, ["device_type", "name"] + (viaRegisters ? ["reg"] : []))
            XCTAssertEqual(viaController, viaType == "cuda" ? 0 : 1)
            XCTAssertEqual(try machine.bus.read(0x25AA50), viaType == "cuda" ? 0 : 1)
            XCTAssertEqual(viaRegisterQuery, "reg")
            XCTAssertEqual(viaRegisterResult, viaRegisters ? 1 : UInt32.max)
            XCTAssertEqual(viaOffset, viaRegisters ? viaWords[0] : nil)
            XCTAssertEqual(viaBase, viaRegisters ? addressWords[0] + viaWords[0] : nil)
            XCTAssertEqual(viaDestination, viaRegisters ? 0x25AABC : nil)
            XCTAssertEqual(nvramSearches, viaRegisters ? [["device_type", "nvram"], ["device_type", "nvram"]] : [])
            XCTAssertEqual(nvramResults, viaRegisters ? [UInt32.max, UInt32.max] : [])
            XCTAssertEqual(nvramOffsets, viaRegisters ? [0, 0] : [])
            XCTAssertEqual(nvramBases, viaRegisters ? [addressWords[0], addressWords[0]] : [])
            if viaRegisters {
                XCTAssertEqual(try machine.bus.read(0x25AABC), addressWords[0] + viaWords[0])
                XCTAssertEqual(try machine.bus.read(0x25AAC0), addressWords[0])
                XCTAssertEqual(try machine.bus.read(0x25AAC4), addressWords[0])
            }
            print("DR2 VIA type=\(viaType) controller=\(String(describing: viaController)) reg=\(String(describing: viaRegisterResult)) offset=\(String(describing: viaOffset)) base=\(String(describing: viaBase)) nvram=\(nvramResults)")
        }
        if followATA {
            let names = ataType == "ide" ? ["ide"] : ataType == "ata" ? ["ide", "ata"] : ["ide", "ata", "ATA"]
            let searches = names.map { ["device_type", $0] }
            let results: [UInt32] = names.map { $0 == ataType ? 1 : UInt32.max }
            let offsets: [UInt32] = !ataRegisters ? [0, 0] : ataType == "ide"
                ? [ataWords[0], ataWords[0] + 0x1000] : ataType == "ata"
                ? [ataWords[0] - 0x1000, ataWords[0]] : [ataWords[0], 0]
            XCTAssertEqual(ataArguments, [0, 1])
            XCTAssertEqual(ataSearches, searches + searches)
            XCTAssertEqual(ataResults, results + results)
            XCTAssertEqual(ataProperties, ataType == nil ? [] : ["device_type", "name"] + (ataRegisters ? ["reg"] : []))
            XCTAssertEqual(ataPackages.count, ataType == nil ? 0 : 2)
            if ataType != nil {
                XCTAssertNotEqual(ataPackages.first, 0)
                XCTAssertEqual(ataPackages.first, ataPackages.last)
            }
            XCTAssertEqual(ataRegisterQueries, ataType == nil ? [] : ["reg", "reg"])
            XCTAssertEqual(ataRegisterResults, ataType == nil ? [] : ataRegisters ? [1, 1] : [UInt32.max, UInt32.max])
            XCTAssertEqual(ataLoads, ataRegisters ? [ataWords[0], ataWords[0]] : [])
            XCTAssertEqual(ataOffsets, offsets)
            XCTAssertEqual(ataBases, offsets.map { addressWords[0] + $0 })
            XCTAssertEqual(ataDestinations, [0x25AAC8, 0x25AACC])
            XCTAssertEqual(try machine.bus.read(0x25AAC8), addressWords[0] + offsets[0])
            XCTAssertEqual(try machine.bus.read(0x25AACC), addressWords[0] + offsets[1])
            print("DR2 ATA type=\(ataType ?? "absent") reg=\(ataRegisterResults) searches=\(ataSearches) offsets=\(ataOffsets) bases=\(ataBases)")
        }
        if followStartup {
            var writePCs: [UInt32] = []
            machine.bus.accessHook = { [unowned machine, unowned cpu] address, width, write, value in
                if write && machine.heathrow.decodes(address) {
                    ioWrites.append((address, width, value))
                    writePCs.append(cpu.pc)
                }
            }
            var console: [UInt8] = []
            // Stop immediately after the ninth post-serial store, not at a batch boundary.
            // Observe formatted output at its common character entry, including arguments.
            for _ in 0..<45_000_000 {
                if fault != nil || client.exited || !messages.isEmpty || ioWrites.count >= 79 { break }
                if cpu.pc == 0x91B5C { messages.append(string(cpu.gpr[3])); break }
                if cpu.pc == 0x91C64 && console.count < 4096 {
                    console.append(UInt8(truncatingIfNeeded: cpu.gpr[3]))
                }
                try machine.run(1)
            }
            XCTAssertNil(fault)
            XCTAssertFalse(client.exited)
            XCTAssertTrue(messages.isEmpty)
            XCTAssertTrue(machine.heathrow.unmodeledAccesses.isEmpty)
            XCTAssertEqual(cpu.pc, 0x1ABC10)
            XCTAssertEqual(ioWrites.count, 79)
            XCTAssertEqual(writePCs, [0x1ABB74, 0x1ABB7C, 0x1ABB8C, 0x1ABB94, 0x1ABBA0, 0x1ABBA8, 0x1ABBD0, 0x1ABBEC, 0x1ABC0C])
            let startupWrites = Array(ioWrites.dropFirst(70))
            XCTAssertEqual(startupWrites.map { $0.0 }, [0xF3000024, 0xF3000014, 0xF3000028, 0xF3000018, 0xF3000024, 0xF3000014, 0xF3017800, 0xF3017C00, 0xF3017A00])
            XCTAssertEqual(startupWrites.map { $0.1 }, [4, 4, 4, 4, 4, 4, 1, 1, 1])
            XCTAssertEqual(startupWrites.map { $0.2 }, [0, 0, UInt32.max, UInt32.max, 0, 0, 0, 0, 127])
            let output = String(decoding: console, as: UTF8.self)
            XCTAssertTrue(output.hasPrefix("Rhapsody Operating System Release 5.1:\n"))
            XCTAssertTrue(output.contains("MACH microkernel is booting on a Power Macintosh Gossamer class machine\n"))
            XCTAssertTrue(output.contains("mem_size = 256 M\n"))
            XCTAssertTrue(output.contains("II. first_avail bc0000 mem_size 10000000\n"))
            XCTAssertTrue(output.contains("free_regions_count = 2\n"))
            XCTAssertTrue(output.hasSuffix("1: base bc0000, first bc0000, end 10000000\n"))
            stop = "post-serial hardware initialization"
            print("DR2 startup pc=\(hex(cpu.pc)) writes=\(startupWrites) retired=\(cpu.retired) console:\n\(output)")
        }
        print("DR2 Gossamer property=\(propertyName) supplied=\(supplied) comparisons=\(comparisons) retired=\(cpu.retired) stop=\(stop) fault=\(String(describing: fault)) messages=\(messages)")
        print("DR2 Gossamer tail:\n" + tail.joined(separator: "\n"))
    }
}