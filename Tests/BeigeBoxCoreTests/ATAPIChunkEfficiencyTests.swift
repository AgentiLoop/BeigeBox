import XCTest
@testable import BeigeBoxCore

final class ATAPIChunkEfficiencyTests: XCTestCase {
    func testRead10PreservesChunksBytesAndInterrupts() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("atapi-chunks-\(UUID().uuidString).img")
        let payload = (0..<(8 * 2048)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8)) }
        try Data(payload).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let drive = ATADevice(kind: .cdrom, image: try BlockImage(url: url, readOnly: true))
        let channel = ATAChannel()
        channel.devices[0] = drive
        channel.reset()
        drive.mediaChanged = false
        var interrupts = 0
        channel.onInterrupt = { if $0 { interrupts += 1 } }
        for limit in [2, 510, 2048, 65534] {
            interrupts = 0
            channel.write(register: 4, width: 1, value: UInt32(limit & 255))
            channel.write(register: 5, width: 1, value: UInt32(limit >> 8))
            channel.write(register: 7, width: 1, value: 0xA0)
            let packet: [UInt8] = [0x28, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0]
            for i in stride(from: 0, to: 12, by: 2) {
                channel.writeDataWord(UInt16(packet[i]) | UInt16(packet[i + 1]) << 8)
            }
            var received: [UInt8] = []
            while received.count < payload.count {
                let length = Int(channel.cylinderLow) | Int(channel.cylinderHigh) << 8
                XCTAssertEqual(length, min(limit, payload.count - received.count))
                XCTAssertEqual(channel.count, 2)
                XCTAssertEqual(channel.status[0], 0x58)
                _ = channel.read(register: 7, width: 1)
                for _ in 0..<(length / 2) {
                    let word = channel.readDataWord()
                    received.append(UInt8(truncatingIfNeeded: word))
                    received.append(UInt8(word >> 8))
                }
            }
            XCTAssertEqual(received, payload)
            XCTAssertTrue(channel.atapiRemaining.isEmpty)
            XCTAssertEqual(channel.count, 3)
            XCTAssertEqual(channel.status[0], 0x50)
            XCTAssertEqual(interrupts, (payload.count + limit - 1) / limit + 1)
        }
    }

    func testPrintChunkQueueCost() throws {
        #if DEBUG
        throw XCTSkip("Release-only chunk queue measurement")
        #else
        let channel = ATAChannel()
        channel.devices[0] = ATADevice(cdrom: nil)
        channel.atapiChunk = 512
        let payload = [UInt8](repeating: 0xA5, count: 4 * 1024 * 1024)
        var samples: [Double] = []
        for _ in 0..<5 {
            channel.atapiRemaining.append(contentsOf: payload)
            channel.buffer = [0, 0]
            channel.bufferIndex = 0
            channel.count = 2
            let start = ProcessInfo.processInfo.systemUptime
            // Drain only the last word of each chunk to isolate queue overhead from PIO.
            for _ in 0..<(payload.count / 512 + 1) {
                channel.bufferIndex = channel.buffer.count - 2
                _ = channel.readDataWord()
            }
            samples.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertTrue(channel.atapiRemaining.isEmpty)
            XCTAssertEqual(channel.status[0], 0x50)
        }
        print("ATAPI CHUNK QUEUE: 4 MiB / 512-byte chunks median \(samples.sorted()[2] * 1000) ms; samples \(samples)")
        #endif
    }
}
