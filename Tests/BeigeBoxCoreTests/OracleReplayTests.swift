import XCTest
import BeigeBoxCore

/// Replays instruction streams that were run on a reference PowerPC model (QEMU, used as a
/// binary oracle only; see Tools/ppc-oracle/README.md). For every instruction the oracle's
/// register state is loaded, one instruction is executed here, and the result is compared
/// with the oracle's next state. Does nothing unless BB_DIFF_TAGS names streams in /tmp/diff.
final class OracleReplayTests: XCTestCase {
    func testAgainstOracle() throws {
        let tags = (ProcessInfo.processInfo.environment["BB_DIFF_TAGS"] ?? "").split(separator: ",").map(String.init)
        for tag in tags {
            let rom = [UInt8](try Data(contentsOf: URL(fileURLWithPath: "/tmp/diff/\(tag).rom")))
            let machine = try Machine(rom: rom, ramSize: 64 << 20)
            let cpu = machine.cpu
            cpu.hid0 = 0x4000
            let states = try String(contentsOfFile: "/tmp/diff/\(tag).q", encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }.map { try $0.split(separator: " ").map { try XCTUnwrap(UInt64($0, radix: 16)) } }
            var out = "", tested = 0
            func h(_ v: UInt32) -> String { String(format: "%08X", v) }
            for k in 0..<(states.count - 1) {
                let s = states[k], n = states[k + 1]
                cpu.msr = 0x3040
                cpu.pc = UInt32(s[0]); cpu.gpr.replace(with: s[1...32].map { UInt32($0) })
                cpu.cr = UInt32(s[33]); cpu.xer = UInt32(s[34]); cpu.lr = UInt32(s[35]); cpu.ctr = UInt32(s[36])
                cpu.fpr.replace(with: s[37...68]); cpu.fpscr = UInt32(s[69])
                let i = try cpu.step()
                tested += 1
                var diffs: [String] = []
                if cpu.pc != UInt32(n[0]) { diffs.append("pc \(h(cpu.pc))!=\(h(UInt32(n[0])))") }
                for r in 0..<32 where cpu.gpr[r] != UInt32(n[1 + r]) { diffs.append("r\(r) \(h(cpu.gpr[r]))!=\(h(UInt32(n[1 + r])))") }
                if cpu.cr != UInt32(n[33]) { diffs.append("cr \(h(cpu.cr))!=\(h(UInt32(n[33])))") }
                if cpu.xer != UInt32(n[34]) { diffs.append("xer \(h(cpu.xer))!=\(h(UInt32(n[34])))") }
                if cpu.lr != UInt32(n[35]) { diffs.append("lr \(h(cpu.lr))!=\(h(UInt32(n[35])))") }
                if cpu.ctr != UInt32(n[36]) { diffs.append("ctr \(h(cpu.ctr))!=\(h(UInt32(n[36])))") }
                for r in 0..<32 where cpu.fpr[r] != n[37 + r] { diffs.append("f\(r) \(String(format: "%016llX", cpu.fpr[r]))!=\(String(format: "%016llX", n[37 + r]))") }
                if cpu.fpscr != UInt32(n[69]) { diffs.append("fpscr \(h(cpu.fpscr))!=\(h(UInt32(n[69])))") }
                if !diffs.isEmpty {
                    let op = i >> 26, xo = (i >> 1) & 1023, d = Int((i >> 21) & 31), a = Int((i >> 16) & 31), b = Int((i >> 11) & 31), c = Int((i >> 6) & 31)
                    let ins = op == 59 || op == 63 || (48...55).contains(op)
                        ? "fD\(d)=\(String(format: "%016llX", s[37 + d])) fA\(a)=\(String(format: "%016llX", s[37 + a])) fB\(b)=\(String(format: "%016llX", s[37 + b])) fC\(c)=\(String(format: "%016llX", s[37 + c])) rA=\(h(UInt32(s[1 + a]))) fpscr=\(h(UInt32(s[69])))"
                        : "rD\(d)=\(h(UInt32(s[1 + d]))) rA\(a)=\(h(UInt32(s[1 + a]))) rB\(b)=\(h(UInt32(s[1 + b]))) xer=\(h(UInt32(s[34]))) cr=\(h(UInt32(s[33]))) ctr=\(h(UInt32(s[36])))"
                    out += "MISMATCH op \(op) xo \(xo) instr \(h(i)) @\(h(UInt32(s[0]))) | \(diffs.joined(separator: ", ")) | \(ins)\n"
                }
            }
            out += "TESTED \(tested)\n"
            try out.write(toFile: "/tmp/diff/\(tag).res", atomically: true, encoding: .utf8)
        }
    }
}
