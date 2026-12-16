import Foundation
import XCTest
@testable import BeigeBoxCore

/// The host's partition boot and client interface (ApplePartitionMap, MachOImage,
/// OpenFirmwareClient), on a medium the test writes itself: an Apple partition map with one
/// Apple_Rhapsody_Loader partition whose boot code is a small PowerPC Mach-O.
final class DirectBootTests: XCTestCase {
    private static let load: UInt32 = 0x0060_0000
    private static let machOEntry: UInt32 = 0x0060_0040
    private static let flatEntry: UInt32 = 0x0060_0010
    private static let bootSize = 0x200

    private func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    private func field(_ text: String, _ length: Int) -> [UInt8] {
        var bytes = [UInt8](text.utf8.prefix(length - 1))
        bytes += [UInt8](repeating: 0, count: length - bytes.count)
        return bytes
    }

    /// NeXTSTEP/Rhapsody loader.h: mach_header, one LC_SEGMENT, one LC_UNIXTHREAD.
    private func machO() -> [UInt8] {
        var bytes = be32(0xFEED_FACE) + be32(18) + be32(0) + be32(2) + be32(2) + be32(56 + 24) + be32(0)
        bytes += be32(1) + be32(56) + field("__TEXT", 16)
        bytes += be32(Self.load) + be32(0x1000) + be32(0) + be32(UInt32(Self.bootSize))
        bytes += be32(7) + be32(5) + be32(0) + be32(0)
        bytes += be32(5) + be32(24) + be32(1) + be32(40) + be32(Self.machOEntry) + be32(0)
        bytes += [UInt8](repeating: 0xA5, count: Self.bootSize - bytes.count)
        return bytes
    }

    /// 4 blocks of header, then the boot code: block 0 'ER', block 1 the partition entry.
    private func medium() throws -> (URL, [UInt8]) {
        let code = machO()
        var image = [UInt8](repeating: 0, count: 4 * 512 + code.count)
        image[0] = 0x45; image[1] = 0x52                                    // 'ER'
        image[2] = 0x02; image[3] = 0x00                                    // 512-byte blocks
        var entry: [UInt8] = [0x50, 0x4D, 0, 0]                             // 'PM'
        entry += be32(1)                                                     // pmMapBlkCnt
        entry += be32(4) + be32(8)                                           // start, blocks
        entry += field("SecondaryLoader", 32) + field("Apple_Rhapsody_Loader", 32)
        entry += be32(0) + be32(0)                                           // pmLgDataStart, pmDataCnt
        entry += be32(0x7F)                                                  // pmPartStatus
        entry += be32(0) + be32(UInt32(Self.bootSize)) + be32(Self.load) + be32(0)
        entry += be32(Self.flatEntry) + be32(0) + be32(0)
        entry += field("powerpc", 16)
        image.replaceSubrange(512..<(512 + entry.count), with: entry)
        image.replaceSubrange((4 * 512)..<(4 * 512 + code.count), with: code)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("direct-boot-\(UUID()).img")
        try Data(image).write(to: url)
        return (url, code)
    }

    private func machine() throws -> Machine {
        try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 64 << 20)
    }

    func testClientPropertiesAndStreamsUseMappedBuffersAcrossPages() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let map = "hex 200000 8000 1000 0 \" map\" \" /mmu\" open-dev $call-method "
            + "300000 9000 1000 0 \" map\" \" /mmu\" open-dev $call-method"
        XCTAssertEqual(try interpret(map, machine: machine, client: client), [0])
        XCTAssertEqual(try machine.cpu.translate(0x8FFE, kind: .write), 0x200FFE)
        XCTAssertEqual(try machine.cpu.translate(0x9000, kind: .write), 0x300000)
        let bytes = Array("mapped-property".utf8) + [0]
        for (offset, byte) in bytes.enumerated() {
            try machine.cpu.store(0x8FFE + UInt32(offset), 1, UInt32(byte))
        }
        for (offset, byte) in (Array("test-property".utf8) + [0]).enumerated() {
            try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        XCTAssertEqual(try service("setprop", [1, 0x4000, 0x8FFE, UInt32(bytes.count)], machine: machine, client: client), UInt32(bytes.count))
        XCTAssertEqual(try service("getprop", [1, 0x4000, 0x8FFF, UInt32(bytes.count)], machine: machine, client: client), UInt32(bytes.count))
        XCTAssertEqual(try (0..<bytes.count).map { UInt8(try machine.cpu.load(0x8FFF + UInt32($0), 1)) }, bytes)
        XCTAssertEqual(try machine.bus.read(0x8FFF, width: 1), 0)
        XCTAssertEqual(try interpret("hex aabbccdd 8ffe ! 8ffe @", returns: 2, machine: machine, client: client), [0, 0xAABBCCDD])
        let handle = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertEqual(try service("read", [handle, 0x8FFE, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x200FFE, width: 2), 0x4552)
        XCTAssertEqual(try machine.bus.read(0x300000, width: 2), 0x0200)
        // Move the argument array and service name off their identity-mapped pages too.
        let pageTable = FirmwarePageTable(machine: machine, limit: UInt32(machine.bus.ramSize - 0x10_0000))
        try pageTable.map(physical: 0x400000, virtual: 0x1000, size: 0x1000, mode: 0)
        for (offset, byte) in (Array("milliseconds".utf8) + [0]).enumerated() {
            try machine.cpu.store(0x1100 + UInt32(offset), 1, UInt32(byte))
        }
        for (offset, value): (Int, UInt32) in [0x1100, 0, 1, 0xDEADBEEF].enumerated() {
            try machine.cpu.store(0x1000 + UInt32(offset * 4), 4, value)
        }
        machine.cpu.gpr[3] = 0x1000
        client.handle(machine.cpu)
        XCTAssertEqual(machine.cpu.gpr[3], 0)
        XCTAssertNotEqual(try machine.bus.read(0x40000C), 0xDEADBEEF)
    }

    func testPersistentPropertyCanExceedTemporaryStringLimit() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let count = 70000
        let bytes = (0..<count).map { UInt8(truncatingIfNeeded: $0) }
        machine.bus.writeDMA(0x100000, bytes: bytes[...])
        for (offset, byte) in (Array("large-property".utf8) + [0]).enumerated() {
            try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        XCTAssertEqual(try service("setprop", [1, 0x4000, 0x100000, UInt32(count)], machine: machine, client: client), UInt32(count))
        let result = try interpret("\" large-property\" 1 get-package-property", returns: 4, machine: machine, client: client)
        XCTAssertEqual(Array(result.prefix(3)), [0, 0, UInt32(count)])
        XCTAssertEqual(Array(machine.bus.ram[Int(result[3])..<(Int(result[3]) + count)]), bytes)
        try machine.bus.write(0x100000, width: 1, value: 0xA5)
        XCTAssertEqual(try service("setprop", [1, 0x4000, 0x100000, 1], machine: machine, client: client), 1)
        let updated = try interpret("\" large-property\" 1 get-package-property drop drop c@", returns: 2, machine: machine, client: client)
        XCTAssertEqual(updated, [0, 0xA5])
    }

    func testDR2DisplayOpensAndExecutesGuestFramebufferMethods() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let opened = try interpret("\" /ATY,mach64_3DUPro\" open-dev", returns: 2, machine: machine, client: client)
        XCTAssertEqual(opened[0], 0)
        let handle = opened[1]
        XCTAssertNotEqual(handle, 0)
        XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), 6)
        XCTAssertEqual(try interpret("\" stdout\" 2 get-package-property drop decode-int nip nip ihandle>phandle",
                                     returns: 2, machine: machine, client: client), [0, 6])

        // The DR2 loader defines these methods on the opened display package.
        let setup = """
        hex to my-self 1 encode-int " AAPL,boot-display" property
        280 value rowbytes active-package my-self ihandle>phandle to active-package
        : rect-setup >r >r rowbytes * + frame-buffer-adr + r> -rot r> ;
        : DRAW-RECTANGLE rect-setup 0 ?do 2dup 4 pick move 2 pick rowbytes d+ loop 3drop ;
        : FILL-RECTANGLE rect-setup 0 ?do dup 3 pick 3 pick fill rowbytes + loop 3drop ;
        : READ-RECTANGLE rect-setup >r swap r> 0 ?do 2dup 4 pick move rowbytes 3 pick d+ loop 3drop ;
        to active-package
        """
        XCTAssertEqual(try interpret(setup, arguments: [handle], machine: machine, client: client), [0])
        XCTAssertEqual(try interpret("\" AAPL,boot-display\" 6 get-package-property drop decode-int nip nip",
                                     returns: 2, machine: machine, client: client), [0, 1])
        XCTAssertEqual(try interpret("active-package", returns: 2, machine: machine, client: client), [0, 0])
        XCTAssertEqual(try interpret("draw-rectangle", machine: machine, client: client), [UInt32(bitPattern: -13)])

        func call(_ name: String, _ arguments: [UInt32]) throws -> UInt32 {
            for (index, byte) in (Array(name.utf8) + [0]).enumerated() {
                try machine.bus.write(0x4000 + UInt32(index), width: 1, value: UInt32(byte))
            }
            return try service("call-method", [0x4000, handle] + arguments, machine: machine, client: client)
        }
        XCTAssertEqual(try call("fill-rectangle", [480, 640, 0, 0, 0x80]), 0)
        XCTAssertEqual(try machine.bus.read(OpenFirmwareClient.displayFramebufferBase, width: 1), 0x80)
        XCTAssertEqual(try machine.bus.read(OpenFirmwareClient.displayFramebufferBase + 640 * 480 - 1, width: 1), 0x80)
        for (index, byte): (Int, UInt32) in [0x11, 0x22, 0x33, 0x44].enumerated() {
            try machine.bus.write(0x5000 + UInt32(index), width: 1, value: byte)
        }
        XCTAssertEqual(try call("draw-rectangle", [2, 2, 3, 4, 0x5000]), 0)
        XCTAssertEqual(try machine.bus.read(OpenFirmwareClient.displayFramebufferBase + 3 * 640 + 4, width: 2), 0x1122)
        XCTAssertEqual(try machine.bus.read(OpenFirmwareClient.displayFramebufferBase + 4 * 640 + 4, width: 2), 0x3344)
        XCTAssertEqual(try call("read-rectangle", [2, 2, 3, 4, 0x6000]), 0)
        XCTAssertEqual(try machine.bus.read(0x6000), 0x1122_3344)
        XCTAssertEqual(try call("set-colors", [1, 128, 0x5000]), 0)
        XCTAssertEqual(Array(machine.video.palette[384..<387]), [0x11, 0x22, 0x33])
        XCTAssertNotEqual(try call("set-colors", [2, 255, 0x5000]), 0)
        XCTAssertNotEqual(try call("missing-method", []), 0)
    }
    func testSoftwareFirmwareDisplayKeepsBigEndianFramebuffer() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        machine.softwareDrawing = true
        machine.video.mach64Enabled = false
        machine.video.requireSoftwareDrawing = true
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for name in ["name", "compatible"] {
            let result = try interpret("\" \(name)\" 6 get-package-property", returns: 4, machine: machine, client: client)
            XCTAssertEqual(Array(result.prefix(3)), [0, 0, 8])
            XCTAssertEqual(Array(machine.bus.ram[Int(result[3])..<(Int(result[3]) + 8)]), Array("display\0".utf8))
        }
        XCTAssertEqual(try interpret("\" screen\" open-dev ihandle>phandle", returns: 2, machine: machine, client: client), [0, 6])
        let base = OpenFirmwareClient.displayFramebufferBase
        for (name, value): (String, UInt32) in [("address", base), ("AAPL,address", base),
                                               ("width", 1024), ("height", 768), ("depth", 32), ("linebytes", 4096)] {
            XCTAssertEqual(try interpret("\" \(name)\" 6 get-package-property drop decode-int nip nip",
                                         returns: 2, machine: machine, client: client), [0, value], name)
        }
        let edid = try interpret("\" EDID\" 6 get-package-property", returns: 4, machine: machine, client: client)
        XCTAssertEqual(Array(edid.prefix(3)), [0, 0, UInt32(ATIRage.displayEDID.count)])
        XCTAssertEqual(Array(machine.bus.ram[Int(edid[3])..<(Int(edid[3]) + ATIRage.displayEDID.count)]), ATIRage.displayEDID)
        try machine.bus.write(base, value: 0x0012_3456)
        XCTAssertEqual((0..<4).map { machine.video.vram[$0] }, [0x56, 0x34, 0x12, 0])
        XCTAssertEqual(try machine.bus.read(base), 0x0012_3456)
        XCTAssertFalse(machine.video.mach64Enabled)
    }

    func testRadeon7000FirmwareTreeMatchesSelectedPCIFramebuffer() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        try machine.selectDisplay(.radeon7000)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let card = try XCTUnwrap(machine.radeon7000)
        let state = try XCTUnwrap(machine.displayState())
        XCTAssertEqual([state.width, state.height, state.pitch, state.depth], [1024, 768, 4096, 6])
        XCTAssertEqual(card.memoryBase, OpenFirmwareClient.radeonBase)
        XCTAssertEqual(card.registerBase, OpenFirmwareClient.radeonRegisterBase)
        XCTAssertEqual(try interpret("\" screen\" open-dev ihandle>phandle", returns: 2, machine: machine, client: client), [0, 6])
        for (name, value) in [("name", "ATY,RV100ad\0"), ("compatible", "ATY,RV100ad\0pci1002,5159\0"),
                              ("AAPL,slot-name", "C1\0")] {
            let result = try interpret("\" \(name)\" 6 get-package-property", returns: 4, machine: machine, client: client)
            XCTAssertEqual(Array(result.prefix(3)), [0, 0, UInt32(value.utf8.count)], name)
            XCTAssertEqual(Array(machine.bus.ram[Int(result[3])..<(Int(result[3]) + Int(result[2]))]), Array(value.utf8))
        }
        let base = OpenFirmwareClient.radeonFramebufferBase
        for (name, value): (String, UInt32) in [("vendor-id", 0x1002), ("device-id", 0x5159), ("revision-id", 0),
                                               ("class-code", 0x030000), ("address", base), ("AAPL,interrupts", 0x19)] {
            XCTAssertEqual(try interpret("\" \(name)\" 6 get-package-property drop decode-int nip nip",
                                         returns: 2, machine: machine, client: client), [0, value], name)
        }
        // Aperture 1 takes big-endian 32-bit pixels: the first pixel's bytes land in VRAM
        // in the card's little-endian order.
        try machine.bus.write(base, value: 0x0012_3456)
        XCTAssertEqual((0..<4).map { card.vram[$0] }, [0x56, 0x34, 0x12, 0])
        XCTAssertEqual(try machine.bus.read(base), 0x0012_3456)
    }

    func testRage128FirmwareTreeMatchesSelectedPCIFramebuffer() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        try machine.selectDisplay(.rage128Pro)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let card = try XCTUnwrap(machine.rage128Pro)
        let state = try XCTUnwrap(machine.displayState())
        XCTAssertEqual([state.width, state.height, state.pitch], [1024, 768, 4096])
        XCTAssertNil(machine.video.displayState())
        XCTAssertEqual(card.memoryBase, OpenFirmwareClient.rage128Base)
        XCTAssertEqual(card.registerBase, OpenFirmwareClient.rage128RegisterBase)
        XCTAssertNotEqual(card.command & 2, 0)
        let base = OpenFirmwareClient.rage128FramebufferBase
        XCTAssertEqual(try interpret("frame-buffer-adr", returns: 2, machine: machine, client: client), [0, base])
        for path in ["screen", "/pci/ATY,Rage128Ps@E"] {
            let result = try interpret("\" \(path)\" open-dev ihandle>phandle", returns: 2, machine: machine, client: client)
            XCTAssertEqual(result, [0, 6])
        }
        for (name, value) in [("name", "ATY,Rage128Ps\0"),
                              ("compatible", "ATY,Rage128Ps\0pci1002,5046\0"), ("AAPL,slot-name", "B1\0")] {
            let result = try interpret("\" \(name)\" 6 get-package-property", returns: 4, machine: machine, client: client)
            XCTAssertEqual(Array(result.prefix(3)), [0, 0, UInt32(value.utf8.count)])
            XCTAssertEqual(Array(machine.bus.ram[Int(result[3])..<(Int(result[3]) + Int(result[2]))]),
                           Array(value.utf8))
        }
        XCTAssertEqual(try interpret("\" stdout\" 2 get-package-property drop decode-int nip nip ihandle>phandle",
                                     returns: 2, machine: machine, client: client), [0, 6])
        XCTAssertEqual(try service("parent", [6], machine: machine, client: client), 21)
        for (name, value): (String, UInt32) in [("address", base), ("AAPL,address", base),
                                               ("vendor-id", 0x1002), ("device-id", 0x5046),
                                               ("class-code", 0x038000), ("width", 1024),
                                               ("height", 768), ("depth", 32), ("linebytes", 4096)] {
            XCTAssertEqual(try interpret("\" \(name)\" 6 get-package-property drop decode-int nip nip",
                                         returns: 2, machine: machine, client: client), [0, value], name)
        }
        for name in ["interrupts", "AAPL,interrupts", "driver,AAPL,MacOS,PowerPC"] {
            XCTAssertEqual(try interpret("\" \(name)\" 6 get-package-property", returns: 2, machine: machine, client: client), [0, .max])
        }
        let addresses = try interpret("\" assigned-addresses\" 6 get-package-property", returns: 4, machine: machine, client: client)
        XCTAssertEqual(Array(addresses.prefix(3)), [0, 0, 40])
        XCTAssertEqual(try (0..<10).map { try machine.bus.read(addresses[3] + UInt32($0 * 4)) },
                       [0x82007010, 0, OpenFirmwareClient.rage128Base, 0, ATIRage128Pro.apertureSize,
                        0x82007018, 0, OpenFirmwareClient.rage128RegisterBase, 0, ATIRage128Pro.registerApertureSize])
        try machine.bus.write(base, value: 0x0012_3456)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 4)), [0x56, 0x34, 0x12, 0])
        XCTAssertEqual(try machine.bus.read(base), 0x0012_3456)
        XCTAssertEqual(machine.video.vram[0], 0)
    }

    func testRage128FirmwarePaletteMethodTargetsSelectedCard() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        try machine.selectDisplay(.rage128Pro)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let onboard = machine.video.palette
        try machine.bus.write(0x5000, value: 0x1234_5600)
        let before = machine.displayDrawCount
        XCTAssertEqual(try interpret("hex 5000 ff 1 \" set-colors\" \" screen\" open-dev $call-method",
                                     machine: machine, client: client), [0])
        XCTAssertEqual(Array(try XCTUnwrap(machine.displayState()).palette.suffix(3)), [0x12, 0x34, 0x56])
        XCTAssertGreaterThan(machine.displayDrawCount, before)
        XCTAssertEqual(machine.video.palette, onboard)
    }



    func testMach64FirmwarePublishesNativeDriverIdentity() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for name in ["name", "compatible"] {
            let result = try interpret("\" \(name)\" 6 get-package-property", returns: 4, machine: machine, client: client)
            XCTAssertEqual(Array(result.prefix(3)), [0, 0, UInt32("ATY,mach64_3DUPro".utf8.count + 1)])
            XCTAssertEqual(Array(machine.bus.ram[Int(result[3])..<(Int(result[3]) + Int(result[2]))]),
                           Array("ATY,mach64_3DUPro".utf8) + [0])
        }
    }

    func testMacIOPublishesHeathrowPCIIdentity() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        // Tiger's SPDisplaysReporter reads class-code of every IOPCIDevice without a nil check.
        for (name, value): (String, UInt32) in [("vendor-id", 0x106B), ("device-id", 0x0010),
                                               ("revision-id", 1), ("class-code", 0xFF0000)] {
            XCTAssertEqual(try interpret("\" \(name)\" 13 get-package-property drop decode-int nip nip",
                                         returns: 2, machine: machine, client: client), [0, value], name)
        }
    }

    func testPCIClassCodesReachClientBuffersInBothGraphicsModes() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        for software in [false, true] {
            let machine = try machine()
            machine.softwareDrawing = software
            let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
            for (offset, byte) in (Array("class-code".utf8) + [0]).enumerated() {
                try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
            }
            var node = try service("child", [21], machine: machine, client: client)
            var visited = Set<UInt32>()
            while node != 0 {
                XCTAssertTrue(visited.insert(node).inserted, "PCI sibling cycle")
                guard visited.count <= 2 else { XCTFail("Unexpected PCI child"); break }
                let expected: UInt32
                switch node {
                case 13: expected = (try machine.heathrow.read(offset: 8, width: 4)).byteSwapped >> 8
                case 6: expected = (try machine.video.read(offset: 8, width: 4)).byteSwapped >> 8
                default: XCTFail("Unexpected PCI node \(node)"); return
                }
                XCTAssertEqual(try service("getproplen", [node, 0x4000], machine: machine, client: client), 4)
                try machine.bus.write(0x5000, value: 0xDEAD_BEEF)
                try machine.bus.write(0x5004, value: 0xA5A5_A5A5)
                XCTAssertEqual(try service("getprop", [node, 0x4000, 0x5000, 4],
                                           machine: machine, client: client), 4)
                XCTAssertEqual(try (0..<4).map { UInt8(try machine.bus.read(0x5000 + UInt32($0), width: 1)) },
                               be32(expected))
                XCTAssertEqual(try machine.bus.read(0x5004), 0xA5A5_A5A5)
                // SPDisplaysReporter's faulting lhz must read a real non-display class for mac-io.
                if node == 13 { XCTAssertEqual(try machine.bus.read(0x5000, width: 2), 0x00FF) }
                node = try service("peer", [node], machine: machine, client: client)
            }
            XCTAssertEqual(visited, Set<UInt32>([6, 13]))
        }
    }

    func testFirmwareTrueColorFramebufferPitchAndByteOrder() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let width = OpenFirmwareClient.displayWidth
        let height = OpenFirmwareClient.displayHeight
        let base = OpenFirmwareClient.displayFramebufferBase
        let state = try XCTUnwrap(machine.video.displayState())
        XCTAssertEqual(state.pitch, width * 4)
        XCTAssertEqual(state.height, height)
        XCTAssertEqual(try interpret("frame-buffer-adr", returns: 2, machine: machine, client: client), [0, base])
        for (row, color): (Int, UInt32) in [(0, 0x00FF0000), (height / 2, 0x0000FF00), (height - 1, 0x000000FF)] {
            try machine.bus.write(base + UInt32(row * width * 4), width: 4, value: color)
        }
        let image = try XCTUnwrap(machine.video.snapshot())
        for (row, bgra): (Int, [UInt8]) in [(0, [0, 0, 255, 255]), (height / 2, [0, 255, 0, 255]), (height - 1, [255, 0, 0, 255])] {
            let offset = row * width * 4
            XCTAssertEqual(Array(image.pixels[offset..<(offset + 4)]), bgra)
        }
        for depth in [8, 16, 32] {
            machine.video.setFirmwareMode(width: width, height: height, depth: depth)
            XCTAssertEqual(machine.video.displayState()?.pitch, width * depth / 8)
        }
    }

    func testNextpropEnumeratesEveryPackageAndSupportsAliasedBuffers() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let expected = [1: ["#address-cells", "#size-cells", "compatible", "model", "name"],
                        2: ["bootargs", "bootpath", "machargs", "memory", "mmu", "name", "stdout"],
                        3: ["device_type", "name", "reg"],
                        4: ["model", "name"], 5: ["device_type", "name"],
                        6: ["AAPL,address", "AAPL,interrupts", "AAPL,slot-name", "EDID", "address", "assigned-addresses", "class-code", "compatible",
                            "depth", "device-id", "device_type", "height", "interrupts", "linebytes",
                            "name", "reg", "revision-id", "vendor-id", "width"],
                        7: ["AAPL,address", "device_type", "name"],
                        8: ["AAPL,address", "AAPL,interrupts", "interrupts", "name", "reg"],
                        9: ["AAPL,address", "device_type", "name", "reg"],
                        10: ["AAPL,address", "AAPL,connector", "name", "reg"],
                        11: ["AAPL,address", "AAPL,interrupts", "device_type", "interrupts", "name", "reg"],
                        12: ["AAPL,address", "AAPL,interrupts", "device_type", "interrupts", "name", "reg"],
                        13: ["#address-cells", "#size-cells", "AAPL,address", "assigned-addresses", "class-code", "compatible",
                             "device-id", "device_type", "name", "ranges", "reg", "revision-id", "vendor-id"],
                        14: ["device_type", "name"], 15: ["device_type", "name"], 16: ["device_type", "name"],
                        17: ["auto-boot?", "boot-args", "boot-device", "boot-file", "default-boot-device", "input-device",
                             "name", "nvramrc", "output-device", "use-nvramrc?"],
                        18: ["device_type", "name"], 19: ["cd", "disk", "name", "screen"],
                        20: ["device_type", "name", "reg"],
                        21: ["#address-cells", "#size-cells", "bus-range", "compatible", "device_type", "name", "ranges"],
                        22: ["clock-frequency", "device_type", "name", "reg", "state", "timebase-frequency"]]
        for handle in 1...22 {
            try machine.bus.write(0x4000, value: 0)
            for name in try XCTUnwrap(expected[handle]) {
                XCTAssertEqual(try service("nextprop", [UInt32(handle), 0x4000, 0x4000],
                                           machine: machine, client: client), 1)
                let bytes = try (0...name.utf8.count).map {
                    UInt8(try machine.bus.read(0x4000 + UInt32($0), width: 1))
                }
                XCTAssertEqual(bytes, Array(name.utf8) + [0])
                XCTAssertNotEqual(try service("getproplen", [UInt32(handle), 0x4000],
                                              machine: machine, client: client), .max)
            }
            XCTAssertEqual(try service("nextprop", [UInt32(handle), 0x4000, 0x4000],
                                       machine: machine, client: client), 0)
            XCTAssertEqual(try machine.bus.read(0x4000, width: 1), 0)
        }
        XCTAssertNil(client.unimplemented["nextprop"])
    }

    func testNextpropNullPreviousInvalidNameAndExactBufferBoundary() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let buffer = UInt32(machine.bus.ramSize - 32)
        try machine.bus.write(buffer - 1, width: 1, value: 0xA5)
        XCTAssertEqual(try service("nextprop", [1, 0, buffer], machine: machine, client: client), 1)
        XCTAssertEqual(try machine.bus.read(buffer, width: 1), 0x23)
        XCTAssertEqual(try machine.bus.read(buffer - 1, width: 1), 0xA5)
        for (offset, byte) in (Array("missing".utf8) + [0]).enumerated() {
            try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        for args: [UInt32] in [[1, 0x4000, buffer], [0, 0, buffer], [.max, 0, buffer]] {
            try machine.bus.write(buffer, width: 1, value: 0xA5)
            XCTAssertEqual(try service("nextprop", args, machine: machine, client: client), .max)
            XCTAssertEqual(try machine.bus.read(buffer, width: 1), 0)
        }
    }

    func testNextpropMalformedCallsDoNotWriteResultsOrBuffer() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for (offset, byte) in (Array("nextprop".utf8) + [0]).enumerated() {
            try machine.bus.write(0x1100 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        let end = UInt32(machine.bus.ramSize)
        try machine.bus.write(end - 1, width: 1, value: 0xA5)
        let cases: [([UInt32], UInt32)] = [
            ([1, 0], 1), ([1, 0, 0x4000, 0], 1), ([1, 0, 0x4000], 0),
            ([1, 0, 0x4000], 2), ([1, end, 0x4000], 1),
            ([1, end - 1, 0x4000], 1), ([1, 0, end - 31], 1), ([1, 0, .max], 1)
        ]
        for (args, returns) in cases {
            try machine.bus.write(0x4000, value: 0xA5A5_A5A5)
            let cells: [UInt32] = [0x1100, UInt32(args.count), returns] + args + [0xDEAD_BEEF, 0xDEAD_BEEF]
            for (offset, cell) in cells.enumerated() {
                try machine.bus.write(0x1000 + UInt32(offset * 4), value: cell)
            }
            machine.cpu.gpr[3] = 0x1000
            client.handle(machine.cpu)
            XCTAssertEqual(machine.cpu.gpr[3], .max)
            XCTAssertEqual(try machine.bus.read(0x1000 + UInt32((3 + args.count) * 4)), 0xDEAD_BEEF)
            XCTAssertEqual(try machine.bus.read(0x4000), 0xA5A5_A5A5)
            XCTAssertEqual(try machine.bus.read(end - 1, width: 1), 0xA5)
        }
    }

    func testClientScratchIsOptInBoundedAndBigEndian() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0xA5, count: MemoryBus.romSize))
        let address: UInt32 = 0xFF80_801C
        XCTAssertThrowsError(try bus.read(address))
        XCTAssertThrowsError(try bus.write(address, value: 0))
        try bus.installClientScratch()
        XCTAssertNil(bus.surveyLog)
        XCTAssertNil(bus.memoryPointer(address, 4))
        XCTAssertEqual(try bus.read(address), 0)
        try bus.write(address, value: 0x1234_5678)
        XCTAssertEqual(try bus.read(address), 0x1234_5678)
        for (offset, byte): (UInt32, UInt32) in [(0, 0x12), (1, 0x34), (2, 0x56), (3, 0x78)] {
            XCTAssertEqual(try bus.read(address + offset, width: 1), byte)
        }
        try bus.write(address + 1, width: 1, value: 0xAB)
        try bus.write(address + 2, width: 2, value: 0xCDEF)
        XCTAssertEqual(try bus.read(address), 0x12AB_CDEF)
        try bus.write(address + 1, width: 2, value: 0x9876)
        XCTAssertEqual(try bus.read(address + 1, width: 2), 0x9876)
        XCTAssertEqual(try bus.read(address), 0x1298_76EF)
        for (start, width) in [(address - 1, 1), (address + 4, 1), (address + 3, 2), (address, 8)] {
            XCTAssertThrowsError(try bus.read(start, width: width))
            XCTAssertThrowsError(try bus.write(start, width: width, value: 0))
        }
        XCTAssertEqual(try bus.read(address), 0x1298_76EF)
        XCTAssertEqual(bus.romWrites, 0)
        XCTAssertEqual(try bus.read(MemoryBus.romBase), 0xA5A5_A5A5)
    }

    func testClientScratchReinstallationResetsWithoutDuplicateMapping() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let address: UInt32 = 0xFF80_801C
        XCTAssertThrowsError(try machine.bus.read(address))
        for mode: OpenFirmwareClient.Mode in [.flat, .machO, .flat] {
            let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: mode)
            XCTAssertEqual(try machine.bus.read(address), 0)
            try machine.bus.write(address, value: .max)
            XCTAssertEqual(try interpret("1", returns: 2, machine: machine, client: client), [0, 1])
        }
        let other = try self.machine()
        XCTAssertThrowsError(try other.bus.read(address))
        XCTAssertEqual(try machine.bus.read(address), .max)
    }

    func testClientScratchDoesNotOverrideExistingDevice() throws {
        final class Device: MemoryMappedDevice {
            func read(offset: UInt32, width: Int) throws -> UInt32 { 42 }
            func write(offset: UInt32, width: Int, value: UInt32) throws {}
        }
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        try bus.map(base: 0xFF80_8000, size: 0x100, device: Device())
        XCTAssertThrowsError(try bus.installClientScratch())
        XCTAssertEqual(try bus.read(0xFF80_801C), 42)
    }

    func testPowerPCPostClientStoreRunsWithoutSurvey() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try interpret("value gKeyMap", arguments: [0], machine: machine, client: client), [0])
        let code: [UInt32] = [0x3D20_FF80, 0x6129_801C, 0x3800_0000, 0x9009_0000, 0x8069_0000]
        for (index, word) in code.enumerated() {
            try machine.bus.write(0x3000 + UInt32(index * 4), value: word)
        }
        try machine.bus.write(0xFF80_801C, value: .max)
        machine.cpu.pc = 0x3000
        try machine.run(code.count)
        XCTAssertEqual(machine.cpu.pc, 0x3014)
        XCTAssertEqual(machine.cpu.gpr[3], 0)
        XCTAssertEqual(try machine.bus.read(0xFF80_801C), 0)
        XCTAssertNil(machine.bus.surveyLog)
        XCTAssertThrowsError(try machine.bus.write(0xFF80_8020, value: 0))
    }

    func testClientScratchDoesNotHideOtherSurveyAccesses() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        try bus.installClientScratch()
        bus.surveyLog = [:]
        try bus.write(0xFF80_801C, value: 0x1234)
        XCTAssertEqual(try bus.read(0xFF80_801C), 0x1234)
        XCTAssertTrue(try XCTUnwrap(bus.surveyLog).isEmpty)
        try bus.write(0xFF80_8020, value: 0)
        XCTAssertEqual(bus.surveyLog?.values.reduce(0, +), 1)
    }



    func testPartitionMapAndMachOAreRead() throws {
        let (url, code) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let map = try ApplePartitionMap(image: try BlockImage(url: url, readOnly: true))
        XCTAssertEqual(map.entries.count, 1)
        let partition = try XCTUnwrap(map.first(type: "Apple_Rhapsody_Loader"))
        XCTAssertEqual(partition.name, "SecondaryLoader")
        XCTAssertEqual(partition.start, 4)
        XCTAssertEqual(partition.bootSize, UInt32(Self.bootSize))
        XCTAssertEqual(partition.bootLoad, Self.load)
        XCTAssertEqual(partition.bootEntry, Self.flatEntry)
        XCTAssertEqual(partition.processor, "powerpc")
        XCTAssertEqual(map.bootCode(partition, from: try BlockImage(url: url, readOnly: true)), code)

        let image = try XCTUnwrap(MachOImage(code))
        XCTAssertEqual(image.entry, Self.machOEntry)
        XCTAssertEqual(image.segments.count, 1)
        XCTAssertEqual(image.segments[0].name, "__TEXT")
        XCTAssertEqual(image.segments[0].address, Self.load)
    }

    func testFlatBootPlacesCodeAndEntersAtPartitionEntry() throws {
        let (url, code) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, loaded) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat, arguments: "-v")
        XCTAssertEqual(loaded.entry, Self.flatEntry)
        XCTAssertEqual(loaded.bytes, code.count)
        let cpu = machine.cpu
        XCTAssertEqual(cpu.pc, Self.flatEntry)
        XCTAssertEqual(cpu.msr, 0)
        XCTAssertEqual(cpu.gpr[5], client.handlerAddress)
        XCTAssertEqual(cpu.gpr[1], client.stackPointer)
        XCTAssertEqual(cpu.gpr[7], 2)
        XCTAssertEqual(try machine.bus.read(Self.load), 0xFEED_FACE)
        XCTAssertEqual(try machine.bus.read(client.argumentsAddress), 0x2D76_0000) // "-v\0\0"
    }

    func testMachOBootEntersAtThreadState() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (_, loaded) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .machO)
        XCTAssertEqual(loaded.entry, Self.machOEntry)
        XCTAssertEqual(machine.cpu.pc, Self.machOEntry)
        XCTAssertEqual(try machine.bus.read(Self.load), 0xFEED_FACE)
    }

    /// A client interface call: the handler's address is one instruction, and reaching it
    /// does the service and returns to the link register.
    func testClientInterfaceCallReturnsToLinkRegister() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let cpu = machine.cpu
        // An argument array in low memory: the service name, no arguments, one return value.
        let array: UInt32 = 0x1000, name: UInt32 = 0x1100
        for (k, byte) in Array("milliseconds".utf8).enumerated() {
            try machine.bus.write(name + UInt32(k), width: 1, value: UInt32(byte))
        }
        try machine.bus.write(name + 12, width: 1, value: 0)
        try machine.bus.write(array, value: name)
        try machine.bus.write(array + 4, value: 0)
        try machine.bus.write(array + 8, value: 1)
        try machine.bus.write(array + 12, value: 0xDEAD_BEEF)
        cpu.gpr[3] = array
        cpu.lr = 0x2000
        cpu.pc = client.handlerAddress
        try machine.run(1)
        XCTAssertEqual(cpu.pc, 0x2000)
        XCTAssertEqual(cpu.gpr[3], 0)
        XCTAssertEqual(client.calls["milliseconds"], 1)
        XCTAssertNotEqual(try machine.bus.read(array + 12), 0xDEAD_BEEF)

        // An unimplemented service is reported as a failed call and counted by name.
        for (k, byte) in Array("unknown-service".utf8 + [0]).enumerated() {
            try machine.bus.write(name + UInt32(k), width: 1, value: UInt32(byte))
        }
        cpu.gpr[3] = array
        cpu.pc = client.handlerAddress
        try machine.run(1)
        XCTAssertEqual(cpu.gpr[3], UInt32(bitPattern: -1))
        XCTAssertEqual(client.unimplemented["unknown-service"], 1)
    }
    private func interpret(_ source: String, arguments: [UInt32] = [], returns: Int = 1,
                           machine: Machine, client: OpenFirmwareClient) throws -> [UInt32] {
        let array: UInt32 = 0x1000, name: UInt32 = 0x1100, text: UInt32 = 0x2000
        for (address, string) in [(name, "interpret"), (text, source)] {
            for (k, byte) in (Array(string.utf8) + [0]).enumerated() {
                try machine.bus.write(address + UInt32(k), width: 1, value: UInt32(byte))
            }
        }
        let inputs = [text] + arguments
        let cells = [name, UInt32(inputs.count), UInt32(returns)] + inputs
            + [UInt32](repeating: 0xDEAD_BEEF, count: returns)
        for (k, value) in cells.enumerated() {
            try machine.bus.write(array + UInt32(k * 4), value: value)
        }
        machine.cpu.gpr[3] = array
        machine.cpu.lr = 0x3000
        machine.cpu.pc = client.handlerAddress
        try machine.run(1)
        XCTAssertEqual(machine.cpu.pc, 0x3000)
        XCTAssertEqual(machine.cpu.gpr[3], 0)
        return try (0..<returns).map {
            try machine.bus.read(array + UInt32((3 + inputs.count + $0) * 4))
        }
    }

    func testForthAndClientClocksAdvanceAndWrapTogether() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let perMillisecond = UInt64(max(1, machine.cuda.instructionsPerSecond / 1000))
        XCTAssertGreaterThan(perMillisecond, 1)
        for milliseconds: UInt64 in [0, 37, UInt64(UInt32.max), UInt64(UInt32.max) + 4] {
            let target = milliseconds * perMillisecond
            machine.cpu.skipTime(Int(target - machine.cpu.elapsedCycles))
            let expected = UInt32(truncatingIfNeeded: milliseconds)
            let result = try interpret("get-msecs", returns: 2, machine: machine, client: client)
            XCTAssertEqual(result, [0, expected])
            XCTAssertEqual(try service("milliseconds", [], machine: machine, client: client), expected)
        }
    }

    func testFirmwareDelayAdvancesTimeAndTicksCudaOnce() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let perMillisecond = UInt64(max(1, machine.cuda.instructionsPerSecond / 1000))
        let period = machine.cuda.instructionsPerSecond / 90
        for duration: UInt32 in [0, 1, 101, 500] {
            let before = machine.cpu.elapsedCycles
            let retired = machine.cpu.retired
            let poll = machine.cuda.pollTimer
            let result = try interpret("get-msecs swap ms get-msecs swap -", arguments: [duration],
                                       returns: 2, machine: machine, client: client)
            let elapsed = UInt64(duration) * perMillisecond + 1
            XCTAssertEqual(result, [0, duration])
            XCTAssertEqual(machine.cpu.elapsedCycles - before, elapsed)
            XCTAssertEqual(machine.cpu.retired - retired, 1)
            XCTAssertEqual(machine.cuda.pollTimer, (poll + Int(elapsed)) % period)
            XCTAssertEqual(try service("milliseconds", [], machine: machine, client: client),
                           UInt32(truncatingIfNeeded: machine.cpu.elapsedCycles / perMillisecond))
        }
    }

    func testFirmwareDelayCrossesClockWrap() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let perMillisecond = UInt64(max(1, machine.cuda.instructionsPerSecond / 1000))
        machine.cpu.skipTime(Int((UInt64(UInt32.max) - 50) * perMillisecond))
        XCTAssertEqual(try interpret("get-msecs 500 ms get-msecs swap -", returns: 2,
                                     machine: machine, client: client), [0, 500])
        XCTAssertEqual(try service("milliseconds", [], machine: machine, client: client), 449)
    }

    func testBootConfigurationReturnsGuestStringsAndPersistsUpdates() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        func value(_ word: String, _ expected: String) throws {
            let result = try interpret(word, returns: 3, machine: machine, client: client)
            XCTAssertEqual(result[0], 0)
            XCTAssertEqual(result[1], UInt32(expected.utf8.count))
            let bytes = try (0..<Int(result[1])).map {
                UInt8(truncatingIfNeeded: try machine.bus.read(result[2] + UInt32($0), width: 1))
            }
            XCTAssertEqual(bytes, Array(expected.utf8))
        }
        try value("boot-command", "boot")
        try value("boot-file", "/boot-disk,")
        XCTAssertEqual(try interpret("setenv boot-command 0 bootr", machine: machine, client: client), [0])
        try value("boot-command", "0 bootr")
        XCTAssertEqual(try interpret("setenv boot-file Mach_Kernel -v", machine: machine, client: client), [0])
        try value("boot-file", "Mach_Kernel -v")
        XCTAssertEqual(try interpret("setenv boot-command   ", machine: machine, client: client), [0])
        try value("boot-command", "0 bootr")
        XCTAssertEqual(String(decoding: client.consoleOutput, as: UTF8.self),
                       "0 bootr\r\nMach_Kernel -v\r\nEmpty configuration value\r\n")
    }

    func testBootFileSelectsUFSPartitionUsingHexadecimalIndex() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        var image = [UInt8](try Data(contentsOf: url))
        let loader = Array(image[512..<1024])
        image += [UInt8](repeating: 0, count: 32 * 512 - image.count)
        image.replaceSubrange(20 * 512..<(20 * 512 + Self.bootSize), with: machO())
        for index in 1...10 {
            let offset = index * 512
            image.replaceSubrange(offset..<(offset + 512), with: loader)
            image.replaceSubrange((offset + 4)..<(offset + 8), with: be32(10))
            image.replaceSubrange((offset + 8)..<(offset + 12), with: be32(index == 1 ? 20 : 24))
            image.replaceSubrange((offset + 48)..<(offset + 80),
                                  with: field(index == 1 ? "Apple_Rhapsody_Loader" : "Apple_Free", 32))
        }
        image.replaceSubrange((10 * 512 + 48)..<(10 * 512 + 80), with: field("Apple_Rhapsody_UFS", 32))
        try Data(image).write(to: url)
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let result = try interpret("boot-file", returns: 3, machine: machine, client: client)
        XCTAssertEqual(result[0], 0)
        XCTAssertEqual(String(decoding: machine.bus.ram[Int(result[2])..<Int(result[2] + result[1])], as: UTF8.self),
                       "/boot-disk:a,mach_kernel")
        // DR2 strips the suffix and opens the whole disk; direct firmware partition
        // streams remain decimal and must not inherit the loader's addressing rules.
        let raw = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertEqual(try service("read", [raw, 0x9000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x9000), 0x4552_0200)
    }

    func testBootFileDevicePrefixOpensAndReadsTheLoadedMedium() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat, arguments: "-v")
        let result = try interpret("boot-file", returns: 3, machine: machine, client: client)
        XCTAssertEqual(result[0], 0)
        let bytes = Array(machine.bus.ram[Int(result[2])..<Int(result[2] + result[1])])
        XCTAssertEqual(bytes, Array("/boot-disk,".utf8))
        let comma = try XCTUnwrap(bytes.lastIndex(of: 44))
        XCTAssertEqual(comma, bytes.count - 1)
        // DR2 separates the device and filename at the final comma before open-dev.
        let path = Array(bytes[..<comma])
        for (offset, byte) in (path + [0]).enumerated() {
            try machine.bus.write(0x8000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        let opened = try interpret("open-dev", arguments: [UInt32(path.count), 0x8000], returns: 2,
                                   machine: machine, client: client)
        XCTAssertEqual(opened[0], 0)
        XCTAssertNotEqual(opened[1], 0)
        XCTAssertEqual(try service("instance-to-package", [opened[1]], machine: machine, client: client), 5)
        XCTAssertEqual(try interpret("36864 4 \" read\" \(opened[1]) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 4])
        XCTAssertEqual(try machine.bus.read(0x9000), 0x4552_0200)
        XCTAssertEqual(client.arguments, "-v")
        XCTAssertTrue(client.consoleOutput.isEmpty)
    }

    func testDR2SectorSequenceSeeksReadsAndErasesAtEOF() throws {
        let (url, code) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        // Isolate disk I/O from the loader's display animation; retain its method wrapper.
        XCTAssertEqual(try interpret("hex \" /boot-disk\" open-dev value bIH : ^bIH bIH $call-method drop ; : 2ldr-spin ;",
                                     machine: machine, client: client), [0])
        let sequence = "2ldr-spin 2 pick 200 erase 200 * swap 200 um* \" seek\" ^bIH \" read\" ^bIH 10 ms"
        for (sector, expected) in [(UInt32(4), code), (UInt32(5), [UInt8](repeating: 0, count: 512))] {
            for address: UInt32 in 0x8FFF...0x9200 {
                try machine.bus.write(address, width: 1, value: 0xCC)
            }
            XCTAssertEqual(try interpret(sequence, arguments: [1, sector, 0x9000],
                                         machine: machine, client: client), [0])
            XCTAssertEqual(Array(machine.bus.ram[0x9000..<0x9200]), expected)
            XCTAssertEqual(try machine.bus.read(0x8FFF, width: 1), 0xCC)
            XCTAssertEqual(try machine.bus.read(0x9200, width: 1), 0xCC)
        }
        XCTAssertTrue(client.consoleOutput.isEmpty)
    }

    func testBootFileOverrideDoesNotLeakToNextDirectBoot() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try interpret("setenv boot-file /missing,", machine: machine, client: client), [0])
        let changed = try interpret("boot-file", returns: 3, machine: machine, client: client)
        XCTAssertEqual(Array(machine.bus.ram[Int(changed[2])..<Int(changed[2] + changed[1])]), Array("/missing,".utf8))
        let (next, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let reset = try interpret("boot-file", returns: 3, machine: machine, client: next)
        XCTAssertEqual(Array(machine.bus.ram[Int(reset[2])..<Int(reset[2] + reset[1])]), Array("/boot-disk,".utf8))
        XCTAssertTrue(next.consoleOutput.isEmpty)
    }

    func testInterpretPersistsDefinitionsAndOrdersResults() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try interpret("value gKeyMap", arguments: [0x5374C4], machine: machine, client: client), [0])
        XCTAssertEqual(try interpret("gKeyMap", returns: 2, machine: machine, client: client), [0, 0x5374C4])
        XCTAssertEqual(try interpret("- 99", arguments: [3, 10], returns: 3, machine: machine, client: client), [0, 99, 7])
        let source = "5 \\ ignored" + String(repeating: " padding", count: 50) + "\n7 +"
        XCTAssertEqual(try interpret(source, returns: 2, machine: machine, client: client), [0, 12])
        XCTAssertEqual(client.interpreted.last, source)
        XCTAssertNil(client.unimplemented["interpret"])
    }

    func testInterpretCatchAndStackIsolation() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try interpret("42 99 >r", machine: machine, client: client), [0])
        XCTAssertEqual(try interpret("drop", machine: machine, client: client), [UInt32(bitPattern: -4)])
        XCTAssertEqual(try interpret("r>", machine: machine, client: client), [UInt32(bitPattern: -4)])
        XCTAssertEqual(try interpret("-77 throw", machine: machine, client: client), [UInt32(bitPattern: -77)])
        XCTAssertEqual(try interpret("not-a-word", machine: machine, client: client), [UInt32(bitPattern: -13)])
        XCTAssertEqual(try interpret("h# ffffffff @", machine: machine, client: client), [UInt32(bitPattern: -9)])
        XCTAssertEqual(try interpret("8", returns: 2, machine: machine, client: client), [0, 8])
    }

    func testClientRejectsMalformedArraysAndUnterminatedSource() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        _ = try interpret("", machine: machine, client: client)
        let array: UInt32 = 0x1000
        for (arguments, returns) in [(UInt32.max, UInt32(1)), (1, UInt32.max), (0, 1), (1, 0)] {
            try machine.bus.write(array + 4, value: arguments)
            try machine.bus.write(array + 8, value: returns)
            machine.cpu.gpr[3] = array
            client.handle(machine.cpu)
            XCTAssertEqual(machine.cpu.gpr[3], .max)
        }
        let last = UInt32(machine.bus.ramSize - 4)
        try machine.bus.write(last, value: 0x1100)
        machine.cpu.gpr[3] = last
        client.handle(machine.cpu)
        XCTAssertEqual(machine.cpu.gpr[3], .max)
        try machine.bus.write(array + 4, value: 1)
        try machine.bus.write(array + 8, value: 1)
        try machine.bus.write(array + 12, value: last)
        try machine.bus.write(last, value: 0x41414141)
        machine.cpu.gpr[3] = array
        client.handle(machine.cpu)
        XCTAssertEqual(machine.cpu.gpr[3], .max)
    }

    func testInterpretStringsUseGuestRAMAndPersistentDefinitions() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        func bytes(_ address: UInt32, _ count: Int) throws -> [UInt8] {
            try (0..<count).map { UInt8(try machine.bus.read(address + UInt32($0), width: 1)) }
        }
        let pair = try interpret("\" get-key-map\" \" kbd\"", returns: 5, machine: machine, client: client)
        XCTAssertEqual(pair[0], 0)
        XCTAssertEqual(pair[1], 3)
        XCTAssertEqual(pair[3], 11)
        XCTAssertNotEqual(pair[2], pair[4])
        XCTAssertEqual(try bytes(pair[2], 3), Array("kbd".utf8))
        XCTAssertEqual(try bytes(pair[4], 11), Array("get-key-map".utf8))
        XCTAssertEqual(try interpret(": model \" Open Firmware, 1.0.5\"(00)\" ;", machine: machine, client: client), [0])
        let model = try interpret("model", returns: 3, machine: machine, client: client)
        XCTAssertEqual(model[0], 0)
        XCTAssertEqual(try bytes(model[2], Int(model[1])), Array("Open Firmware, 1.0.5".utf8) + [0])
        for _ in 0..<4 {
            XCTAssertEqual(try interpret("\" overwrite\" drop c@", returns: 2, machine: machine, client: client), [0, 111])
        }
        XCTAssertEqual(try interpret("model", returns: 3, machine: machine, client: client), model)
        XCTAssertEqual(try bytes(model[2], Int(model[1])), Array("Open Firmware, 1.0.5".utf8) + [0])
        XCTAssertLessThan(model[2], client.stackPointer - 65536)
    }

    func testStringDictionaryExhaustionIsCaughtWithoutOverwritingStack() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let marker = client.stackPointer - 65536
        try machine.bus.write(marker, value: 0x12345678)
        let source = ": large \" " + String(repeating: "x", count: 60000) + "\" ; large"
        var exhausted = false
        for _ in 0..<20 {
            let result = try interpret(source, machine: machine, client: client)
            if result == [UInt32(bitPattern: -8)] { exhausted = true; break }
            XCTAssertEqual(result, [0])
        }
        XCTAssertTrue(exhausted)
        XCTAssertEqual(try machine.bus.read(marker), 0x12345678)
        XCTAssertEqual(try interpret("\" kbd\" drop c@", returns: 2, machine: machine, client: client), [0, 107])
    }

    func testForthBannerConsoleAndDeferredOutputPersist() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        var log: [String] = []
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat,
                                                     log: { log.append($0) })
        let banner = "' u. to . cr .\" Rhapsody Kernel Loader <16:33:44 980413> \" cr hex"
        XCTAssertEqual(try interpret(banner, machine: machine, client: client), [0])
        XCTAssertEqual(client.consoleOutput, Array("\r\nRhapsody Kernel Loader <16:33:44 980413> \r\n".utf8))
        XCTAssertTrue(log.contains { $0.contains("Forth output: Rhapsody Kernel Loader") })
        XCTAssertEqual(try interpret("-1 . decimal", machine: machine, client: client), [0])
        XCTAssertEqual(Array(client.consoleOutput.suffix(9)), Array("ffffffff ".utf8))
        XCTAssertEqual(try interpret(": message .\" hello\" ; message", machine: machine, client: client), [0])
        XCTAssertEqual(try interpret("message", machine: machine, client: client), [0])
        XCTAssertEqual(Array(client.consoleOutput.suffix(10)), Array("hellohello".utf8))
        XCTAssertEqual(try interpret("s\" RAM\" type", machine: machine, client: client), [0])
        XCTAssertEqual(Array(client.consoleOutput.suffix(3)), Array("RAM".utf8))
        XCTAssertEqual(try interpret("depth", returns: 2, machine: machine, client: client), [0, 0])
        XCTAssertNil(client.unimplemented["interpret"])
    }

    func testForthConsoleCaptureIsBoundedAndOutputFaultsAreCaught() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let source = ".\" " + String(repeating: "a", count: 40000) + "\""
        XCTAssertEqual(try interpret(source, machine: machine, client: client), [0])
        XCTAssertEqual(try interpret(source, machine: machine, client: client), [0])
        XCTAssertEqual(client.consoleOutput, [UInt8](repeating: 97, count: 65536))
        XCTAssertEqual(try interpret("66 emit", machine: machine, client: client), [0])
        XCTAssertEqual(client.consoleOutput.count, 65536)
        XCTAssertEqual(client.consoleOutput.last, 66)
        let before = client.consoleOutput
        XCTAssertEqual(try interpret("h# ffffffff 2 type", machine: machine, client: client), [UInt32(bitPattern: -9)])
        XCTAssertEqual(client.consoleOutput, before)
        XCTAssertEqual(try interpret("67 emit -7 throw", machine: machine, client: client), [UInt32(bitPattern: -7)])
        XCTAssertEqual(client.consoleOutput.last, 67)
        XCTAssertEqual(try interpret("depth", returns: 2, machine: machine, client: client), [0, 0])
    }


    private func service(_ name: String, _ args: [UInt32], machine: Machine,
                         client: OpenFirmwareClient, status: UInt32 = 0) throws -> UInt32 {
        for (offset, byte) in (Array(name.utf8) + [0]).enumerated() {
            try machine.bus.write(0x1100 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        let cells = [UInt32(0x1100), UInt32(args.count), 1] + args + [0xDEAD_BEEF]
        for (offset, cell) in cells.enumerated() {
            try machine.bus.write(0x1000 + UInt32(offset * 4), value: cell)
        }
        machine.cpu.gpr[3] = 0x1000
        client.handle(machine.cpu)
        XCTAssertEqual(machine.cpu.gpr[3], status)
        return try machine.bus.read(0x1000 + UInt32((3 + args.count) * 4))
    }

    private func release(_ address: UInt32, _ size: UInt32, machine: Machine,
                         client: OpenFirmwareClient, status: UInt32 = 0) throws {
        for (offset, byte) in (Array("release".utf8) + [0]).enumerated() {
            try machine.bus.write(0x1100 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        for (offset, cell) in [UInt32(0x1100), 2, 0, address, size, 0xDEAD_BEEF].enumerated() {
            try machine.bus.write(0x1000 + UInt32(offset * 4), value: cell)
        }
        machine.cpu.gpr[3] = 0x1000
        client.handle(machine.cpu)
        XCTAssertEqual(machine.cpu.gpr[3], status)
        XCTAssertEqual(try machine.bus.read(0x1014), 0xDEAD_BEEF)
    }

    func testClientClaimsProtectLoadedImagesAndFirmware() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        for mode: OpenFirmwareClient.Mode in [.flat, .machO] {
            let machine = try machine()
            let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: mode)
            let reservedSize: UInt32 = mode == .flat ? UInt32(Self.bootSize) : 0x1000
            let firmware = UInt32(machine.bus.ramSize - 0x10_0000)
            // The 64 MiB fixture reserves a 128 KiB hashed page table below firmware.
            let pageTable = firmware - 0x2_0000
            for address in [Self.load, Self.load + reservedSize - 1, pageTable, firmware - 1,
                            firmware, client.stackPointer, client.handlerAddress] {
                XCTAssertEqual(try service("claim", [address, 1, 0], machine: machine, client: client), .max)
                try release(address, 1, machine: machine, client: client, status: .max)
            }
            XCTAssertEqual(try service("claim", [Self.load + reservedSize, 1, 0], machine: machine, client: client), Self.load + reservedSize)
            let aligned = try service("claim", [.max, 17, 3], machine: machine, client: client)
            XCTAssertEqual(aligned, (pageTable - 17) & ~3)
            XCTAssertEqual(try machine.bus.read(Self.load), 0xFEED_FACE)
        }
    }

    func testClientReleaseMakesOnlyOwnedMemoryReusable() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try service("claim", [0x8000, 0x1000, 0], machine: machine, client: client), 0x8000)
        try release(0x8400, 0x400, machine: machine, client: client)
        XCTAssertEqual(try service("claim", [0x8400, 0x400, 0], machine: machine, client: client), 0x8400)
        XCTAssertEqual(try service("claim", [0x8000, 1, 0], machine: machine, client: client), .max)
        try release(0x8000, 0x1000, machine: machine, client: client, status: .max)
        for address: UInt32 in [0x8000, 0x8400] {
            try release(address, 0x400, machine: machine, client: client)
        }
        try release(0x8800, 0x800, machine: machine, client: client)
        XCTAssertEqual(try service("claim", [0x8000, 0x1000, 0], machine: machine, client: client), 0x8000)
    }

    func testMalformedClientMemoryCallsDoNotAllocateOrRelease() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for args: [UInt32] in [[], [0x8000], [0x8000, 16], [0x8000, 16, 0, 0]] {
            XCTAssertEqual(try service("claim", args, machine: machine, client: client, status: .max), 0xDEAD_BEEF)
        }
        XCTAssertEqual(try service("claim", [0x8000, 16, 0], machine: machine, client: client), 0x8000)
        XCTAssertEqual(try service("release", [0x8000, 16], machine: machine, client: client, status: .max), 0xDEAD_BEEF)
        XCTAssertEqual(try service("claim", [0x8000, 16, 0], machine: machine, client: client), .max)
        for args: [UInt32] in [[.max, 2, 0], [0, 0, 0], [0, .max, 1]] {
            XCTAssertEqual(try service("claim", args, machine: machine, client: client), .max)
        }
    }

    func testPackageTreeTraversalAndSharedForthHandles() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try service("peer", [0], machine: machine, client: client), 1)
        XCTAssertEqual(try service("child", [1], machine: machine, client: client), 2)
        // Check every root, PCI, mac-io and support-package sibling chain to its end.
        let children: [UInt32: [UInt32]] = [1: [2, 3, 4, 5, 14, 17, 18, 19, 21, 22],
                                           21: [6, 13], 13: [7, 8, 9, 10, 11, 12, 20, 23, 24, 26], 14: [15, 16]]
        for (parent, siblings) in children {
            for (index, handle) in siblings.enumerated() {
                XCTAssertEqual(try service("parent", [handle], machine: machine, client: client), parent)
                XCTAssertEqual(try service("child", [handle], machine: machine, client: client), children[handle]?.first ?? 0)
                let peer = index + 1 < siblings.count ? siblings[index + 1] : 0
                XCTAssertEqual(try service("peer", [handle], machine: machine, client: client), peer)
            }
        }
        for (path, handle) in [("/", UInt32(1)), ("/chosen", 2), ("/memory", 3), ("/openprom", 4), ("/boot-disk", 5),
                               ("/mac-io/escc", 7), ("/mac-io/mesh", 8), ("/mac-io/davbus", 9),
                               ("/mac-io/floppy", 10), ("/mac-io/via-cuda", 11), ("/mac-io/ide", 12),
                               ("/ATY,mach64_3DUPro", 6), ("/mac-io", 13), ("/packages", 14),
                               ("/packages/obp-tftp", 15), ("/packages/mac-parts", 16), ("/options", 17),
                               ("/mmu", 18), ("/aliases", 19), ("/mac-io/nvram", 20), ("/pci", 21), ("/PowerPC,750", 22),
                               ("/mac-io/ata-4", 23), ("/mac-io/ata-3", 24)] {
            for (offset, byte) in (Array(path.utf8) + [0]).enumerated() {
                try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
            }
            XCTAssertEqual(try service("finddevice", [0x4000], machine: machine, client: client), handle)
            XCTAssertEqual(try interpret("\" \(path)\" find-package", returns: 3, machine: machine, client: client), [0, .max, handle])
        }
        XCTAssertEqual(try interpret("\" /missing\" find-package", returns: 2, machine: machine, client: client), [0, 0])
        XCTAssertEqual(try service("finddevice", [], machine: machine, client: client, status: .max), 0xDEAD_BEEF)
        XCTAssertNil(client.unimplemented["peer"])
    }
    func testPartitionStreamUsesRelativeOffsetsAcrossForthAndClient() throws {
        let (url, code) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try FileHandle(forUpdating: url)
        defer { try? writer.close() }
        try writer.truncate(atOffset: 13 * 512)
        try writer.seek(toOffset: 12 * 512 - 2)
        try writer.write(contentsOf: Data([0x12, 0x34, 0xDE, 0xAD]))
        let original = try Data(contentsOf: url)
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for (offset, byte) in (Array("/boot-disk:1".utf8) + [0]).enumerated() {
            try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        let handle = try service("open", [0x4000], machine: machine, client: client)
        XCTAssertNotEqual(handle, 0)
        XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), 5)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try interpret("32772 4 \" read\" \(handle) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 4])
        XCTAssertEqual(Array(machine.bus.ram[0x8000..<0x8008]), Array(code.prefix(8)))
        XCTAssertEqual(try interpret("4094 0 \" seek\" \(handle) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 0])
        try machine.bus.write(0x8000, value: 0xFFFF_FFFF)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 2)
        XCTAssertEqual(try machine.bus.read(0x8000), 0x1234_FFFF)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 0)
        XCTAssertEqual(try service("seek", [handle, 0, 4097], machine: machine, client: client), .max)
        XCTAssertEqual(try service("seek", [handle, 1, 0], machine: machine, client: client), .max)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 0)
        XCTAssertEqual(try service("seek", [handle, 0, 4096], machine: machine, client: client), 0)
        XCTAssertEqual(try service("write", [handle, 0x8000, 4], machine: machine, client: client), .max)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testBootDiskTraceReportsRawAndPartitionTransfers() throws {
        let (url, code) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try FileHandle(forUpdating: url)
        try writer.truncate(atOffset: 12 * 512)
        try writer.close()
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        var lines: [String] = []
        client.log = { lines.append($0) }
        let raw = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        let partition = try interpret("\" /boot-disk:1\" open-dev", returns: 2, machine: machine, client: client)[1]
        let rawID = String(format: "0x%08X", raw), partitionID = String(format: "0x%08X", partition)
        XCTAssertTrue(lines.contains("boot-disk open /boot-disk handle=\(rawID) start=0 size=6144"))
        XCTAssertTrue(lines.contains("boot-disk open /boot-disk:1 handle=\(partitionID) start=2048 size=4096"))
        XCTAssertEqual(try service("seek", [raw, 0, 2048], machine: machine, client: client), 0)
        XCTAssertEqual(try service("read", [raw, 0x8000, 32], machine: machine, client: client), 32)
        XCTAssertEqual(try interpret("0 0 \" seek\" \(partition) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 0])
        XCTAssertEqual(try interpret("36864 32 \" read\" \(partition) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 32])
        let prefix = code.prefix(16).map { String(format: "%02X", $0) }.joined()
        XCTAssertTrue(lines.contains("boot-disk seek handle=\(rawID) position=2048 absolute=2048"))
        XCTAssertTrue(lines.contains("boot-disk seek handle=\(partitionID) position=0 absolute=2048"))
        XCTAssertTrue(lines.contains("boot-disk read handle=\(rawID) position=2048 absolute=2048 address=0x00008000 requested=32 actual=32 prefix=\(prefix)"))
        XCTAssertTrue(lines.contains("boot-disk read handle=\(partitionID) position=0 absolute=2048 address=0x00009000 requested=32 actual=32 prefix=\(prefix)"))
        XCTAssertEqual(Array(machine.bus.ram[0x8000..<0x8020]), Array(code.prefix(32)))
        XCTAssertEqual(Array(machine.bus.ram[0x9000..<0x9020]), Array(code.prefix(32)))
        XCTAssertTrue(client.consoleOutput.isEmpty)
    }

    func testBootDiskTraceDistinguishesShortEOFAndRejectedTransfers() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        var lines: [String] = []
        client.log = { lines.append($0) }
        let handle = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertEqual(try service("seek", [handle, 0, 2558], machine: machine, client: client), 0)
        XCTAssertEqual(try service("seek", [handle, 0, 2561], machine: machine, client: client), .max)
        XCTAssertEqual(try service("read", [handle, .max, 4], machine: machine, client: client), .max)
        try machine.bus.write(0x8000, value: 0x11223344)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 2)
        XCTAssertEqual(try machine.bus.read(0x8000), 0xA5A53344)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 0)
        let handleID = String(format: "0x%08X", handle)
        XCTAssertTrue(lines.contains("boot-disk seek rejected handle=\(handleID) position=2561"))
        XCTAssertTrue(lines.contains("boot-disk read rejected handle=\(handleID) address=0xFFFFFFFF requested=4"))
        XCTAssertTrue(lines.contains("boot-disk read handle=\(handleID) position=2558 absolute=2558 address=0x00008000 requested=4 actual=2 prefix=A5A5"))
        XCTAssertTrue(lines.contains("boot-disk read handle=\(handleID) position=2560 absolute=2560 address=0x00008000 requested=4 actual=0"))
        XCTAssertTrue(client.consoleOutput.isEmpty)
    }

    func testPartitionStreamsAreIndependentAndCloseReopenResets() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try FileHandle(forUpdating: url)
        try writer.truncate(atOffset: 12 * 512)
        try writer.close()
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        var handles: [UInt32] = []
        for path in ["/boot-disk:1", "/boot-disk:1", "/boot-disk:0", "/boot-disk"] {
            let handle = try interpret("\" \(path)\" open-dev", returns: 2, machine: machine, client: client)[1]
            XCTAssertNotEqual(handle, 0)
            handles.append(handle)
        }
        XCTAssertEqual(Set(handles).count, 4)
        XCTAssertEqual(try service("seek", [handles[0], 0, 4], machine: machine, client: client), 0)
        for (handle, expected) in zip(handles, [UInt32(18), 0xFEED_FACE, 0x4552_0200, 0x4552_0200]) {
            XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
            XCTAssertEqual(try machine.bus.read(0x8000), expected)
        }
        XCTAssertEqual(try interpret("\(handles[0]) close-dev", machine: machine, client: client), [0])
        XCTAssertEqual(try service("read", [handles[0], 0x8000, 4], machine: machine, client: client), .max)
        XCTAssertEqual(try service("seek", [handles[0], 0, 0], machine: machine, client: client), .max)
        let reopened = try interpret("\" /boot-disk:1\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertGreaterThan(reopened, try XCTUnwrap(handles.last))
        XCTAssertEqual(try service("read", [reopened, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x8000), 0xFEED_FACE)
    }

    func testPartitionStreamRejectsInvalidSelectorsAndExtents() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for path in ["/boot-disk:1", "/boot-disk:2", "/boot-disk:", "/boot-disk:-1", "/boot-disk:+1",
                     "/boot-disk:4294967296", "/boot-disk:1,kernel", "/boot-disk:0,kernel", "/boot-disk: 0"] {
            XCTAssertEqual(try interpret("\" \(path)\" open-dev", returns: 2, machine: machine, client: client), [0, 0])
        }
        // Keep the loader readable while declaring an empty or oversized partition.
        let writer = try FileHandle(forUpdating: url)
        defer { try? writer.close() }
        for blocks: UInt32 in [0, .max] {
            try writer.seek(toOffset: 512 + 12)
            try writer.write(contentsOf: Data(be32(blocks)))
            let (next, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
            XCTAssertEqual(try interpret("\" /boot-disk:1\" open-dev", returns: 2, machine: machine, client: next), [0, 0])
        }
    }

    func testPartitionStreamReturnsActualBytesAfterHostTruncation() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try FileHandle(forUpdating: url)
        defer { try? writer.close() }
        try writer.truncate(atOffset: 12 * 512)
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let handle = try interpret("\" /boot-disk:1\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertNotEqual(handle, 0)
        try writer.truncate(atOffset: 4 * 512 + 2)
        try machine.bus.write(0x8000, value: .max)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 2)
        XCTAssertEqual(try machine.bus.read(0x8000), 0xFEED_FFFF)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 0)
    }



    func testBootDiskReadsAndSeeksShareForthAndClientPosition() throws {
        let (url, code) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let handle = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertNotEqual(handle, 0)
        XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), 5)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x8000), 0x4552_0200)
        XCTAssertEqual(try interpret("2048 0 \" seek\" \(handle) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 0])
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x8000), 0xFEED_FACE)
        XCTAssertEqual(try interpret("32772 4 \" read\" \(handle) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 4])
        XCTAssertEqual(Array(machine.bus.ram[0x8000..<0x8008]), Array(code.prefix(8)))
        XCTAssertEqual(try service("seek", [handle, 0, 512], machine: machine, client: client), 0)
        XCTAssertEqual(try interpret("32768 4 \" read\" \(handle) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 4])
        XCTAssertEqual(try machine.bus.read(0x8000), 0x504D_0000)
    }

    func testBootDiskInstancesHaveIndependentPositionsAndCloseInvalidates() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for (offset, byte) in (Array("/boot-disk".utf8) + [0]).enumerated() {
            try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        let first = try service("open", [0x4000], machine: machine, client: client)
        let second = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try service("seek", [first, 0, 512], machine: machine, client: client), 0)
        for (handle, expected) in [(second, UInt32(0x4552_0200)), (first, 0x504D_0000)] {
            XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
            XCTAssertEqual(try machine.bus.read(0x8000), expected)
        }
        XCTAssertEqual(try interpret("\(first) close-dev", machine: machine, client: client), [0])
        XCTAssertEqual(try service("read", [first, 0x8000, 4], machine: machine, client: client), .max)
        XCTAssertEqual(try service("seek", [first, 0, 0], machine: machine, client: client), .max)
        XCTAssertEqual(try interpret("32768 4 \" read\" \(first) $call-method", machine: machine, client: client),
                       [UInt32(bitPattern: -9)])
        let third = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertGreaterThan(third, second)
        XCTAssertEqual(try service("read", [third, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x8000), 0x4552_0200)
        for path in ["/boot-disk:1", "/boot-disk/kernel", "cd", "/Boot-Disk"] {
            XCTAssertEqual(try interpret("\" \(path)\" open-dev", returns: 2, machine: machine, client: client), [0, 0])
        }
    }

    func testBootDiskBoundsEOFAndReadOnlyBehavior() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try Data(contentsOf: url)
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let handle = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        for (address, count): (UInt32, UInt32) in [(.max, 4), (UInt32(machine.bus.ramSize - 1), 4), (0x8000, UInt32(machine.bus.ramSize))] {
            XCTAssertEqual(try service("read", [handle, address, count], machine: machine, client: client), .max)
        }
        for args: [UInt32] in [[handle, 1, 0], [handle, 0, UInt32(original.count + 1)]] {
            XCTAssertEqual(try service("seek", args, machine: machine, client: client), .max)
        }
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x8000), 0x4552_0200)
        XCTAssertEqual(try service("seek", [handle, 0, UInt32(original.count - 2)], machine: machine, client: client), 0)
        try machine.bus.write(0x8000, value: 0x1122_3344)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 2)
        XCTAssertEqual(try machine.bus.read(0x8000), 0xA5A5_3344)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 0)
        XCTAssertEqual(try service("read", [handle, UInt32(machine.bus.ramSize), 0], machine: machine, client: client), 0)
        XCTAssertEqual(try service("write", [handle, 0x8000, 4], machine: machine, client: client), .max)
        XCTAssertEqual(try interpret("32768 4 \" write\" \(handle) $call-method", machine: machine, client: client),
                       [UInt32(bitPattern: -13)])
        XCTAssertTrue(client.consoleOutput.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testBootDiskReadsAcrossHostChunksAndStopsAtEOF() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        var image = try Data(contentsOf: url)
        let payload = (0..<(0x20_0000 + 17)).map { UInt8(truncatingIfNeeded: $0) }
        let start = image.count
        image.append(contentsOf: payload)
        try image.write(to: url)
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let handle = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertEqual(try service("seek", [handle, 0, UInt32(start)], machine: machine, client: client), 0)
        let address: UInt32 = 0x100_0000
        XCTAssertEqual(try service("read", [handle, address, UInt32(payload.count + 10)], machine: machine, client: client), UInt32(payload.count))
        XCTAssertEqual(Array(machine.bus.ram[Int(address)..<(Int(address) + payload.count)]), payload)
        XCTAssertEqual(try service("read", [handle, address, 1], machine: machine, client: client), 0)
        XCTAssertEqual(try Data(contentsOf: url), image)
    }

    func testHFSBootPathIncludesPartitionAndKernel() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        var image = [UInt8](try Data(contentsOf: url))
        image.replaceSubrange(516..<520, with: be32(2))
        var entry = [UInt8](repeating: 0, count: 512)
        entry[0] = 0x50; entry[1] = 0x4D
        entry.replaceSubrange(4..<8, with: be32(2))
        entry.replaceSubrange(8..<12, with: be32(4))
        entry.replaceSubrange(12..<16, with: be32(1))
        entry.replaceSubrange(48..<80, with: field("Apple_HFS", 32))
        image.replaceSubrange(1024..<1536, with: entry)
        try Data(image).write(to: url)
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let result = try interpret("\" bootpath\" 2 get-package-property", returns: 4, machine: machine, client: client)
        XCTAssertEqual(result[0], 0)
        XCTAssertEqual(result[1], 0)
        let expected = Array("/boot-disk:2,\\mach_kernel".utf8) + [0]
        XCTAssertEqual(result[2], UInt32(expected.count))
        XCTAssertEqual(try (0..<expected.count).map { UInt8(try machine.cpu.load(result[3] + UInt32($0), 1)) }, expected)
    }

    func testBootDiskMalformedCallsPreserveResultsAndPosition() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let handle = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        for name in ["read", "seek", "write"] {
            for args: [UInt32] in [[], [handle], [handle, 0], [handle, 0, 0, 0]] {
                XCTAssertEqual(try service(name, args, machine: machine, client: client, status: .max), 0xDEAD_BEEF)
            }
        }
        for name in ["read", "seek"] {
            XCTAssertEqual(try interpret("\" \(name)\" \(handle) $call-method", machine: machine, client: client),
                           [UInt32(bitPattern: -4)])
        }
        XCTAssertEqual(try service("read", [0, 0x8000, 4], machine: machine, client: client), .max)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x8000), 0x4552_0200)
    }

    func testBootDiskSeekSupportsHighCellAndActualShortHostReads() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try FileHandle(forUpdating: url)
        defer { try? writer.close() }
        let highOffset: UInt64 = 0x1_0000_0010
        try writer.truncate(atOffset: highOffset + 4)
        try writer.seek(toOffset: highOffset)
        try writer.write(contentsOf: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let handle = try interpret("\" /boot-disk\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertEqual(try service("seek", [handle, 1, 16], machine: machine, client: client), 0)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x8000), 0xDEAD_BEEF)
        XCTAssertEqual(try interpret("16 1 \" seek\" \(handle) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 0])
        XCTAssertEqual(try interpret("32768 4 \" read\" \(handle) $call-method", returns: 2,
                                     machine: machine, client: client), [0, 4])
        XCTAssertEqual(try machine.bus.read(0x8000), 0xDEAD_BEEF)
        try writer.truncate(atOffset: 2)
        XCTAssertEqual(try service("seek", [handle, 0, 0], machine: machine, client: client), 0)
        try machine.bus.write(0x8000, value: .max)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 2)
        XCTAssertEqual(try machine.bus.read(0x8000), 0x4552_FFFF)
        XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), 0)
    }

    func testForthPropertiesArePersistentAndRAMSizeIsEncoded() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat, arguments: "-v")
        let source = "\" reg\" 3 get-package-property"
        let property = try interpret(source, returns: 4, machine: machine, client: client)
        XCTAssertEqual(Array(property.prefix(3)), [0, 0, 8])
        XCTAssertEqual(try machine.bus.read(property[3]), 0)
        XCTAssertEqual(try machine.bus.read(property[3] + 4), UInt32(machine.bus.ramSize))
        for _ in 0..<4 { _ = try interpret("\" overwrite\"", machine: machine, client: client) }
        XCTAssertEqual(try interpret(source, returns: 4, machine: machine, client: client), property)
        XCTAssertEqual(try interpret("\" reg\" 3 get-package-property drop decode-int drop decode-int nip nip",
                                     returns: 2, machine: machine, client: client), [0, UInt32(machine.bus.ramSize)])
        let bootargs = try interpret("\" bootargs\" 2 get-package-property", returns: 4, machine: machine, client: client)
        XCTAssertEqual(Array(bootargs.prefix(3)), [0, 0, 3])
        XCTAssertEqual(try machine.bus.read(bootargs[3], width: 2), 0x2D76)
        XCTAssertEqual(try machine.bus.read(bootargs[3] + 2, width: 1), 0)
    }

    func testMissingPackagePropertiesDoNotInventInstanceHandles() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for source in ["\" missing-property\" 2 get-package-property",
                       "\" reg\" 99 get-package-property", "\" Reg\" 3 get-package-property"] {
            XCTAssertEqual(try interpret(source, returns: 2, machine: machine, client: client), [0, .max])
        }
        XCTAssertEqual(try interpret(": GPP$ get-package-property 0= ; \" name\" 2 GPP$",
                                     returns: 2, machine: machine, client: client), [0, .max])
        XCTAssertEqual(try interpret("depth", returns: 2, machine: machine, client: client), [0, 0])
    }

    func testClientPropertyCopiesAreBoundedAndReturnFullLength() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        try machine.bus.write(0x4000, value: 0x72656700) // reg
        try machine.bus.write(0x5000, value: .max)
        XCTAssertEqual(try service("getproplen", [3, 0x4000], machine: machine, client: client), 8)
        XCTAssertEqual(try service("getprop", [3, 0x4000, 0x5000, 2], machine: machine, client: client), 8)
        XCTAssertEqual(try machine.bus.read(0x5000), 0x0000FFFF)
        XCTAssertEqual(try service("getprop", [3, 0x4000, .max, 0], machine: machine, client: client), 8)
        XCTAssertEqual(try service("getprop", [3, 0x4000, UInt32(machine.bus.ramSize - 1), 8],
                                   machine: machine, client: client, status: .max), 0xDEAD_BEEF)
        XCTAssertEqual(try service("getprop", [99, 0x4000, 0x5000, 8], machine: machine, client: client), .max)
        XCTAssertEqual(try service("getproplen", [3, .max], machine: machine, client: client, status: .max), 0xDEAD_BEEF)
    }
    func testDeviceInstancesAreSharedAcrossForthAndClientCalls() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let opened = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)
        XCTAssertEqual(opened[0], 0)
        let first = opened[1]
        XCTAssertGreaterThanOrEqual(first, 0x10000)
        XCTAssertEqual(try service("instance-to-package", [first], machine: machine, client: client), 3)
        for (offset, byte) in (Array("/memory".utf8) + [0]).enumerated() {
            try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        let second = try service("open", [0x4000], machine: machine, client: client)
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(second, 0)
        XCTAssertEqual(try interpret("\(second) ihandle>phandle", returns: 2, machine: machine, client: client), [0, 3])
        XCTAssertEqual(try interpret("\(first) close-dev", machine: machine, client: client), [0])
        XCTAssertEqual(try service("instance-to-package", [first], machine: machine, client: client), .max)
        XCTAssertEqual(try service("instance-to-package", [second], machine: machine, client: client), 3)
        XCTAssertEqual(try interpret("\(first) ihandle>phandle", machine: machine, client: client), [UInt32(bitPattern: -9)])
        XCTAssertEqual(try interpret("depth", returns: 2, machine: machine, client: client), [0, 0])
    }

    func testClientCloseInvalidatesForthHandleWithoutReusingIt() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let first = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)[1]
        for (offset, byte) in (Array("close".utf8) + [0]).enumerated() {
            try machine.bus.write(0x1100 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        for handle in [first, first, 0, UInt32.max] {
            for (offset, cell) in [UInt32(0x1100), 1, 0, handle, 0xDEAD_BEEF].enumerated() {
                try machine.bus.write(0x1000 + UInt32(offset * 4), value: cell)
            }
            machine.cpu.gpr[3] = 0x1000
            client.handle(machine.cpu)
            XCTAssertEqual(machine.cpu.gpr[3], 0)
            XCTAssertEqual(try machine.bus.read(0x1010), 0xDEAD_BEEF)
        }
        XCTAssertEqual(try interpret("\(first) ihandle>phandle", machine: machine, client: client), [UInt32(bitPattern: -9)])
        let second = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertGreaterThan(second, first)
    }

    func testUnsupportedDevicesFailWithoutInventingHandles() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for path in ["", "/missing", "/packages/missing", "kbd", "/AAPL,ROM", "/AAPL,boot-display", "/memory:arg", "/Memory"] {
            XCTAssertEqual(try interpret("\" \(path)\" open-dev", returns: 2, machine: machine, client: client), [0, 0])
            for (offset, byte) in (Array(path.utf8) + [0]).enumerated() {
                try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
            }
            XCTAssertEqual(try service("open", [0x4000], machine: machine, client: client), 0)
        }
        for handle: UInt32 in [0, 1, 3, .max] {
            XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), .max)
        }
        XCTAssertNil(client.unimplemented["open"])
    }

    func testPlainPackagesOpenAcrossInterfacesWithoutInventingStreams() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        for (path, package): (String, UInt32) in [("/", 1), ("/chosen", 2), ("/openprom", 4),
                                                ("/packages", 14), ("/packages/obp-tftp", 15),
                                                ("/packages/mac-parts", 16)] {
            let first = try interpret("\" \(path)\" open-dev", returns: 2, machine: machine, client: client)[1]
            XCTAssertNotEqual(first, 0)
            XCTAssertEqual(try service("instance-to-package", [first], machine: machine, client: client), package)
            for (offset, byte) in (Array(path.utf8) + [0]).enumerated() {
                try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
            }
            let second = try service("open", [0x4000], machine: machine, client: client)
            XCTAssertNotEqual(second, 0)
            XCTAssertNotEqual(second, first)
            XCTAssertEqual(try interpret("\(second) ihandle>phandle", returns: 2,
                                         machine: machine, client: client), [0, package])
            for handle in [first, second] {
                try machine.bus.write(0x8000, value: 0xDEAD_BEEF)
                XCTAssertEqual(try service("read", [handle, 0x8000, 4], machine: machine, client: client), .max)
                XCTAssertEqual(try service("seek", [handle, 0, 0], machine: machine, client: client), .max)
                XCTAssertEqual(try machine.bus.read(0x8000), 0xDEAD_BEEF)
                XCTAssertEqual(try interpret("\(handle) close-dev", machine: machine, client: client), [0])
                XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), .max)
            }
        }
    }

    func testInstanceCapacityIsBoundedAndCloseReleasesCapacity() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        var handles = Set<UInt32>()
        // The 256-instance limit includes chosen memory, stdout and MMU.
        for _ in 0..<253 {
            let handle = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)[1]
            XCTAssertNotEqual(handle, 0)
            XCTAssertTrue(handles.insert(handle).inserted)
        }
        XCTAssertEqual(try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client), [0, 0])
        let first = try XCTUnwrap(handles.min())
        XCTAssertEqual(try interpret("\(first) close-dev", machine: machine, client: client), [0])
        let replacement = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)[1]
        XCTAssertNotEqual(replacement, 0)
        XCTAssertFalse(handles.contains(replacement))
    }

    func testChosenMemoryPropertySharesLiveInstanceAcrossInterfaces() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let property = try interpret("\" memory\" 2 get-package-property", returns: 4, machine: machine, client: client)
        XCTAssertEqual(Array(property.prefix(3)), [0, 0, 4])
        let handle = try machine.bus.read(property[3])
        XCTAssertGreaterThanOrEqual(handle, 0x10000)
        XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), 3)
        for (offset, byte) in (Array("memory".utf8) + [0]).enumerated() {
            try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
        }
        XCTAssertEqual(try service("getproplen", [2, 0x4000], machine: machine, client: client), 4)
        XCTAssertEqual(try service("getprop", [2, 0x4000, 0x5000, 4], machine: machine, client: client), 4)
        XCTAssertEqual(try machine.bus.read(0x5000), handle)
        XCTAssertEqual(try interpret("\" memory\" 2 get-package-property", returns: 4, machine: machine, client: client), property)
        XCTAssertEqual(try interpret("\(handle) to my-self \" reg\" get-my-property", returns: 4,
                                     machine: machine, client: client).prefix(3), [0, 0, 8])
    }

    func testDR2ChosenMemoryDiscoveryResolvesLiveMMU() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let source = ": GPP$ get-package-property 0= ; : D2NIP decode-int nip nip ; "
            + "\" /chosen\" find-package if dup \" memory\" rot GPP$ if D2NIP swap \" mmu\" rot GPP$ if D2NIP else 0 then else 0 0 then else 0 0 then "
            + "value mmu# value mem# mem# ihandle>phandle mmu# ihandle>phandle"
        XCTAssertEqual(try interpret(source, returns: 3, machine: machine, client: client), [0, 18, 3])
        XCTAssertEqual(try interpret("\" claim\" mem# $call-method", machine: machine, client: client), [UInt32(bitPattern: -4)])
        // Physical and virtual allocations have independent ownership.
        for instance in ["mem#", "mmu#"] {
            XCTAssertEqual(try interpret("32768 4096 0 \" claim\" \(instance) $call-method", returns: 2,
                                         machine: machine, client: client), [0, 0x8000])
        }
    }

    func testForthAndClientShareMemoryOwnership() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try interpret("\" /memory\" open-dev value mem#", machine: machine, client: client), [0])
        XCTAssertEqual(try interpret("32768 4096 0 \" claim\" mem# $call-method", returns: 2,
                                     machine: machine, client: client), [0, 0x8000])
        XCTAssertEqual(try service("claim", [0x8000, 0x1000, 0], machine: machine, client: client), .max)
        try release(0x8000, 0x1000, machine: machine, client: client)
        XCTAssertEqual(try service("claim", [0x8000, 0x1000, 0], machine: machine, client: client), 0x8000)
        XCTAssertEqual(try interpret("32768 4096 \" release\" mem# $call-method", machine: machine, client: client), [0])
        XCTAssertEqual(try service("claim", [0x8000, 0x1000, 0], machine: machine, client: client), 0x8000)
        let aligned = try interpret("17 4096 \" claim\" mem# $call-method", returns: 2, machine: machine, client: client)
        XCTAssertEqual(aligned[0], 0)
        XCTAssertEqual(aligned[1] & 4095, 0)
        XCTAssertEqual(try service("claim", [aligned[1], 17, 0], machine: machine, client: client), .max)
        try release(aligned[1], 17, machine: machine, client: client)
    }

    func testForthMemoryMethodsProtectReservations() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        for mode: OpenFirmwareClient.Mode in [.flat, .machO] {
            let machine = try machine()
            let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: mode)
            XCTAssertEqual(try interpret("\" /memory\" open-dev value mem#", machine: machine, client: client), [0])
            for address in [Self.load, UInt32(machine.bus.ramSize - 0x10_0000)] {
                XCTAssertEqual(try interpret("\(address) 1 0 \" claim\" mem# $call-method", machine: machine, client: client),
                               [UInt32(bitPattern: -1)])
                XCTAssertEqual(try interpret("\(address) 1 \" release\" mem# $call-method", machine: machine, client: client),
                               [UInt32(bitPattern: -9)])
            }
            XCTAssertEqual(try machine.bus.read(Self.load), 0xFEED_FACE)
        }
    }

    func testClosedMemoryMethodHandleCannotAllocate() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        XCTAssertEqual(try interpret("\" /memory\" open-dev value mem# mem# close-dev", machine: machine, client: client), [0])
        XCTAssertNotEqual(try interpret("32768 4096 0 \" claim\" mem# $call-method", machine: machine, client: client), [0])
        XCTAssertEqual(try service("claim", [0x8000, 0x1000, 0], machine: machine, client: client), 0x8000)
        XCTAssertEqual(try interpret("depth", returns: 2, machine: machine, client: client), [0, 0])
    }

    func testClosingChosenMemoryClearsBothPropertyViews() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        for viaClient in [false, true] {
            let machine = try machine()
            let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
            let property = try interpret("\" memory\" 2 get-package-property", returns: 4, machine: machine, client: client)
            let handle = try machine.bus.read(property[3])
            let other = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)[1]
            if viaClient {
                for (offset, byte) in (Array("close".utf8) + [0]).enumerated() {
                    try machine.bus.write(0x1100 + UInt32(offset), width: 1, value: UInt32(byte))
                }
                for (offset, cell) in [UInt32(0x1100), 1, 0, handle].enumerated() {
                    try machine.bus.write(0x1000 + UInt32(offset * 4), value: cell)
                }
                machine.cpu.gpr[3] = 0x1000
                client.handle(machine.cpu)
                XCTAssertEqual(machine.cpu.gpr[3], 0)
            } else {
                XCTAssertEqual(try interpret("\(handle) close-dev", machine: machine, client: client), [0])
            }
            XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), .max)
            XCTAssertEqual(try service("instance-to-package", [other], machine: machine, client: client), 3)
            XCTAssertEqual(try interpret("\" memory\" 2 get-package-property", returns: 2, machine: machine, client: client), [0, .max])
            for (offset, byte) in (Array("memory".utf8) + [0]).enumerated() {
                try machine.bus.write(0x4000 + UInt32(offset), width: 1, value: UInt32(byte))
            }
            XCTAssertEqual(try service("getproplen", [2, 0x4000], machine: machine, client: client), .max)
            XCTAssertEqual(try service("getprop", [2, 0x4000, 0x5000, 4], machine: machine, client: client), .max)
            let replacement = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)[1]
            XCTAssertGreaterThan(replacement, other)
            XCTAssertEqual(try interpret("\" memory\" 2 get-package-property", returns: 2, machine: machine, client: client), [0, .max])
        }
    }

    func testMalformedDeviceServiceCallsPreserveResultsAndInstances() throws {
        let (url, _) = try medium()
        defer { try? FileManager.default.removeItem(at: url) }
        let machine = try machine()
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat)
        let handle = try interpret("\" /memory\" open-dev", returns: 2, machine: machine, client: client)[1]
        for (name, args) in [("open", [UInt32]()), ("open", [.max]), ("open", [0, 0]),
                             ("instance-to-package", []), ("instance-to-package", [handle, 0]),
                             ("close", [handle])] {
            XCTAssertEqual(try service(name, args, machine: machine, client: client, status: .max), 0xDEAD_BEEF)
        }
        XCTAssertEqual(try service("instance-to-package", [handle], machine: machine, client: client), 3)
    }

    func testForthDeviceProvidersErrorsAndBounds() throws {
        let forth = Forth()
        XCTAssertThrowsError(try forth.interpret("0 0 open-dev")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -21)
        }
        var opens = 0
        forth.openDevice = { path in
            opens += 1
            XCTAssertEqual(path, "")
            throw Forth.Fault(code: -123, description: "fixture")
        }
        XCTAssertThrowsError(try forth.interpret("0 0 open-dev")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -123)
        }
        XCTAssertEqual(opens, 1)
        for source in ["h# ffffffff 2 open-dev", "0 65537 open-dev", "open-dev", "close-dev", "ihandle>phandle"] {
            XCTAssertThrowsError(try forth.interpret(source))
        }
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(forth.stack.isEmpty)
        forth.read = { _, _ in 97 }
        XCTAssertThrowsError(try forth.interpret("0 100 open-dev", budget: 10)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(opens, 1)
    }



    /// The real Rhapsody DR2 CD, when it is in the working copy: the figures
    /// docs/RhapsodyDR2Boot.md was written from.
    func testRhapsodyDR2MediumIfPresent() throws {
        let path = "cds/rhapsody_dr2_ppc-desktop-fixed.iso"
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("Requires \(path)") }
        let medium = try BlockImage(url: URL(fileURLWithPath: path), readOnly: true)
        let map = try ApplePartitionMap(image: medium)
        XCTAssertEqual(map.entries.count, 11)
        let partition = try XCTUnwrap(map.first(type: "Apple_Rhapsody_Loader"))
        XCTAssertEqual(partition.index, 9)
        XCTAssertEqual(partition.start, 295_876)
        XCTAssertEqual(partition.bootSize, 282_624)
        XCTAssertEqual(partition.bootLoad, 0x0050_0000)
        XCTAssertEqual(partition.bootEntry, 0x0050_2738)
        let image = try XCTUnwrap(MachOImage(map.bootCode(partition, from: medium)))
        XCTAssertEqual(image.entry, 0x0050_9708)
        XCTAssertEqual(image.segments.map(\.name), ["__PAGEZERO", "__TEXT", "__DATA", "__LINKEDIT"])
    }
}
