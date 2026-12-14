import XCTest
@testable import BeigeBoxCore

/// The safety rules of USBPhysicalMedium. The live test uses an attached disk image in place
/// of a stick (the one difference allowed: its transport is "Virtual Interface", not "USB").
final class USBPhysicalMediumTests: XCTestCase {
    private func description(_ changes: [String: Any] = [:]) -> [String: Any] {
        var d: [String: Any] = [
            kDADiskDescriptionMediaWholeKey as String: true,
            kDADiskDescriptionDeviceInternalKey as String: false,
            kDADiskDescriptionMediaWritableKey as String: true,
            kDADiskDescriptionMediaBlockSizeKey as String: NSNumber(value: 512),
            kDADiskDescriptionMediaSizeKey as String: NSNumber(value: 16 << 20),
            kDADiskDescriptionDeviceProtocolKey as String: "USB",
        ]
        for (key, value) in changes { d[key] = value }
        return d
    }

    func testOnlyWholeExternalWritableUSBDisksWith512ByteBlocks() {
        XCTAssertTrue(USBPhysicalMedium.acceptable(description()))
        XCTAssertFalse(USBPhysicalMedium.acceptable(description([kDADiskDescriptionMediaWholeKey as String: false])))
        XCTAssertFalse(USBPhysicalMedium.acceptable(description([kDADiskDescriptionDeviceInternalKey as String: true])))
        XCTAssertFalse(USBPhysicalMedium.acceptable(description([kDADiskDescriptionMediaWritableKey as String: false])))
        XCTAssertFalse(USBPhysicalMedium.acceptable(description([kDADiskDescriptionMediaBlockSizeKey as String: NSNumber(value: 4096)])))
        XCTAssertFalse(USBPhysicalMedium.acceptable(description([kDADiskDescriptionDeviceProtocolKey as String: "PCI-Express"])))
        var image = description([kDADiskDescriptionDeviceProtocolKey as String: "Virtual Interface"])
        image[kDADiskDescriptionDeviceInternalKey as String] = nil
        XCTAssertFalse(USBPhysicalMedium.acceptable(image))
        XCTAssertTrue(USBPhysicalMedium.acceptable(image, diskImages: true))
        XCTAssertFalse(USBPhysicalMedium.acceptable(description([kDADiskDescriptionMediaSizeKey as String: NSNumber(value: 1000)])))
        var missing = description(); missing[kDADiskDescriptionDeviceInternalKey as String] = nil
        XCTAssertFalse(USBPhysicalMedium.acceptable(missing), "unknown location is not external")
    }

    func testStartupDiskPartitionsAndInternalDisksAreRefused() throws {
        XCTAssertEqual(USBPhysicalMedium.wholeName("disk4s2"), "disk4")
        XCTAssertEqual(USBPhysicalMedium.wholeName("disk12"), "disk12")
        XCTAssertFalse(USBPhysicalMedium.startupDisks().isEmpty)
        for startup in USBPhysicalMedium.startupDisks() {
            XCTAssertThrowsError(try USBPhysicalMedium(path: "/dev/" + startup))
            XCTAssertFalse(USBPhysicalMedium.availableSticks().contains { $0.path == "/dev/" + startup })
        }
        XCTAssertThrowsError(try USBPhysicalMedium(path: "/dev/disk0s1"))
        XCTAssertThrowsError(try USBPhysicalMedium(path: "/tmp/not-a-disk"))
    }

    private func run(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        guard (try? process.run()) != nil else { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// A mounted disk is unmounted, held against remounting, read and written, and given back.
    func testAttachedDiskIsUnmountedHeldReadWrittenAndReleased() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usb-physical-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("stick.dmg").path
        guard run(["/usr/bin/hdiutil", "create", "-size", "8m", "-layout", "SPUD", "-fs", "HFS+", "-volname", "BBSTICK", image]).status == 0 else {
            throw XCTSkip("hdiutil cannot create images here")
        }
        let attached = run(["/usr/bin/hdiutil", "attach", "-nobrowse", image])
        let first = attached.output.split(separator: "\n").first { $0.hasPrefix("/dev/disk") }
        let device = first?.split(separator: "\t").first?.trimmingCharacters(in: .whitespaces)
        if let device {
            addTeardownBlock {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", "-force", device]
                try? detach.run(); detach.waitUntilExit()
            }
        }
        guard attached.status == 0, let whole = device else {
            throw XCTSkip("hdiutil cannot attach images here: \(attached.output)")
        }
        XCTAssertTrue(run(["/sbin/mount"]).output.contains("BBSTICK"), "mounted before")

        XCTAssertThrowsError(try USBPhysicalMedium(path: whole), "a disk image is not a USB stick")
        do {
            let medium = try USBPhysicalMedium(path: whole, diskImages: true)
            XCTAssertFalse(run(["/sbin/mount"]).output.contains("BBSTICK"), "unmounted while held")
            _ = run(["/usr/sbin/diskutil", "mountDisk", whole]) // its exit status does not report the refusal
            XCTAssertFalse(run(["/sbin/mount"]).output.contains("BBSTICK"), "mounting is refused while held")
            XCTAssertEqual(medium.size, 8 << 20)
            XCTAssertFalse(medium.readOnly)
            XCTAssertThrowsError(try USBPhysicalMedium(path: whole, diskImages: true), "only one owner")
            let block = try medium.read(offset: 0, count: 512)
            XCTAssertEqual(Array(block.prefix(2)), [0x45, 0x52], "Apple partition map driver descriptor")
            let pattern = (0..<1024).map { UInt8(truncatingIfNeeded: $0 * 13) }
            let last = medium.size - 1024
            let before = try medium.read(offset: last, count: 1024)
            try medium.write(offset: last, bytes: pattern)
            try medium.synchronize()
            XCTAssertEqual(try medium.read(offset: last, count: 1024), pattern)
            try medium.write(offset: last, bytes: before)
            XCTAssertThrowsError(try medium.read(offset: 1, count: 512))
            XCTAssertThrowsError(try medium.read(offset: medium.size, count: 512))
            XCTAssertTrue(medium.isPresent)
        }
        XCTAssertEqual(run(["/usr/sbin/diskutil", "mountDisk", whole]).status, 0, "given back after release")
        XCTAssertTrue(run(["/sbin/mount"]).output.contains("BBSTICK"))
    }
}
