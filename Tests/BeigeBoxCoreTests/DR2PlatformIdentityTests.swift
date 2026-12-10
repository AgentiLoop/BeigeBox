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

    private func traceIdentity(propertyName: String) throws {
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
        // Counterfactual at the CI boundary: the real loader must serialize this property.
        // No production tree, mapping, guest instruction or media byte is changed.
        let model = Array("AAPL,Gossamer".utf8) + [UInt8(0)]
        var supplied = 0
        var interfaceError: Error?
        cpu.hostCall = { processor in
            do {
                let array = processor.gpr[3]
                let service = string(try machine.bus.read(array))
                let package = try machine.bus.read(array + 12)
                let property = string(try machine.bus.read(array + 16))
                client.handle(processor)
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
        var fault: (UInt32, UInt32, UInt32)?
        cpu.exceptionHook = { vector, pc, status in fault = (vector, pc, status) }
        try machine.run(42_000_000)
        var entered = false
        var unsupported = false
        var comparisons: [String] = []
        var tail: [String] = []
        var stop = "budget"
        var dispatchCalls = 0
        var messages: [String] = []
        var queries: [String] = []
        for _ in 0..<2_000_000 {
            if fault != nil || client.exited { break }
            if cpu.pc == 0x123730 { entered = true }
            if entered {
                let instruction = try cpu.fetchInstruction()
                tail.append("pc=\(String(cpu.pc, radix: 16)) op=\(String(instruction, radix: 16)) r3=\(String(cpu.gpr[3], radix: 16)) r4=\(String(cpu.gpr[4], radix: 16))")
                if tail.count > 32 { tail.removeFirst() }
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
        XCTAssertNil(fault)
        XCTAssertEqual(dispatchCalls, 2)
        XCTAssertEqual(messages, [propertyName == "compatible"
            ? "panic: Uhmmm.. I can't get this machine's io base address\n"
            : "panic: Unsupported machine\n"])
        print("DR2 Gossamer queries=\(queries)")
        print("DR2 Gossamer property=\(propertyName) supplied=\(supplied) comparisons=\(comparisons) retired=\(cpu.retired) stop=\(stop) fault=\(String(describing: fault)) messages=\(messages)")
        print("DR2 Gossamer tail:\n" + tail.joined(separator: "\n"))
    }
}