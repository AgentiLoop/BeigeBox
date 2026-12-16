/// Bring-up diagnostics: device state used to find what a stalled guest is waiting for.
extension Machine {
    public func diagnostics() -> String {
        var lines: [String] = []
        if let card = radeon7000 {
            lines.append("DIAG Radeon 7000: \(card.rectangles) 2D rectangles, \(card.indirectBuffers) indirect buffers, \(card.scratchWritebacks) scratch write-backs, \(card.primitives3D) 3D primitives; DDC \(card.ddcReport); VLINE reads \(card.vlineReads)")
        }
        if let card = radeon7000, card.survey {
            lines.append("DIAG Radeon DDC: " + card.ddcReport)
            lines.append("DIAG Radeon survey:\n" + card.surveyReport)
        }
        let h = heathrow, m = h.mesh
        lines.append("DIAG CUDA: \(cuda.debugState) packets \(cuda.packetCount)")
        let phase = m.phase.map { "\($0)" } ?? "-"
        let pending = m.pending.map { "\($0.phase)" } ?? "-"
        lines.append("DIAG MESH: phase \(phase) pending \(pending) interrupt \(m.interrupt) mask \(m.intrMask) exception \(m.exception) error \(m.error) busy \(m.busy) count \(m.count) fifo \(m.fifo.count) CDBs \(m.cdbCount)")
        var dma: [String] = []
        for (k, c) in h.dbdma.enumerated() where c.status != 0 || c.commandPointer != 0 {
            dma.append("ch\(k) status \(hex(c.status)) cmd \(hex(c.commandPointer))")
        }
        lines.append("DIAG DBDMA: " + dma.joined(separator: " | "))
        var ide: [String] = []
        for (k, c) in h.ide.enumerated() { ide.append("ch\(k) status \(c.status) irq \(c.interruptPending) commands " + c.commandCounts.sorted { $0.key < $1.key }.map { String(format: "%02Xx%d", $0.key, $0.value) }.joined(separator: " ")) }
        lines.append("DIAG IDE: " + ide.joined(separator: " | "))
        if let usb { lines.append("DIAG USB: " + usb.summary) }
        var scc: [String] = []
        for (k, c) in h.scc.channels.enumerated() {
            scc.append((k == 0 ? "A " : "B ") + c.write.map { String($0, radix: 16) }.joined(separator: ","))
        }
        lines.append("DIAG SCC write registers: " + scc.joined(separator: " | "))
        lines.append("DIAG SCC stats: " + h.scc.stats.sorted { $0.value > $1.value }.map { "\($0.key)x\($0.value)" }.joined(separator: " "))
        lines.append("DIAG CPU: pc \(hex(cpu.pc)) msr \(hex(cpu.msr)) srr0 \(hex(cpu.srr0)) srr1 \(hex(cpu.srr1)) dec \(hex(cpu.decrementer)) pending \(cpu.decrementerPending) external \(cpu.externalInterrupt) timeBase \(cpu.timeBase)")
        lines.append("DIAG exceptions: " + cpu.exceptionCounts.sorted { $0.key < $1.key }.map { "\(hex($0.key))x\($0.value)" }.joined(separator: " "))
        lines.append("DIAG VIA: IFR \(hex(UInt32(h.via.interruptFlags))) IER \(hex(UInt32(h.via.interruptEnable))) ACR \(hex(UInt32(h.via.auxiliary))) PB \(hex(UInt32(h.via.portBValue)))")
        lines.append("DIAG Heathrow: events \(hex(h.interruptEvents[0]))/\(hex(h.interruptEvents[1])) enables \(hex(h.interruptEnables[0]))/\(hex(h.interruptEnables[1])) levels \(hex(h.interruptLevels[0]))/\(hex(h.interruptLevels[1])) output latch \(h.outputLatch) previousActive \(hex(h.previousActive[0]))/\(hex(h.previousActive[1]))")
        lines.append("DIAG ATI: CRTC_INT_CNTL \(hex(video.registers[0x18 / 4])) low-byte writes \(video.intControlWrites)")
        lines.append("DIAG ATI engine: \(video.rectangleCount) rectangles; not implemented: " + video.unsupportedDraws.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: ", "))
        lines.append("DIAG ATI memory: \(ATIRage.vramSize >> 20) MiB, MEM_CNTL \(hex(video.registers[0xB0 / 4])), driver size tables patched at " + videoMemoryPatches.map { hex(UInt32($0)) }.joined(separator: " ")
                     + ", depth limit table at " + videoBandwidthPatches.map { hex(UInt32($0)) }.joined(separator: " "))
        for line in displayModePatches { lines.append("DIAG HD mode: " + line) }
        lines.append("DIAG ATI cursor: GEN_TEST_CNTL/CLR0/CLR1/OFFSET/POSN/OFF " + video.cursorRegisters.map { hex($0) }.joined(separator: " "))
        var detail: [String] = []
        for (key, n) in h.unmodeledDetail.sorted(by: { $0.value > $1.value }).prefix(20) {
            let offset = key & 0x7FFF_FFFF
            detail.append("\(key & 0x8000_0000 != 0 ? "W" : "R")+\(hex(offset))x\(n) word \(hex(h.scratch[offset & ~3, default: 0]))")
        }
        lines.append("DIAG unmodeled detail: " + detail.joined(separator: " | "))
        let s = h.sound
        lines.append("DIAG Sound: control \(hex(s.registers[0])) codec " + s.codecRegisters.map { String($0, radix: 16) }.joined(separator: ",") + " rate \(s.sampleRate) frames \(s.framesPlayed) peak \(s.peak) channel 8 status \(hex(h.dbdma[8].status))")
        lines.append("DIAG Ethernet: \(h.ethernet.state) tx channel \(hex(h.dbdma[2].status)) rx channel \(hex(h.dbdma[3].status))")
        lines.append("DIAG Ticks(0x16A) \((try? bus.read(0x16A)) ?? 0)")
        return lines.joined(separator: "\n")
    }
}

extension PowerPC750 {
    /// Diagnostic read of guest logical memory (no exceptions, nil if unmapped). Leaves the
    /// guest untouched: no referenced bit is set and the software TLB is not filled.
    public func peek(_ ea: UInt32, width: Int = 1) -> UInt32? {
        guard let physical = msr & Self.msrDR == 0 ? ea : try? walk(ea, kind: .read, update: false) else { return nil }
        return try? bus.read(physical, width: width)
    }
    /// 68k emulator register view (Apple's ROM 68k emulator keeps D0–D7 in r8–r15,
    /// A0–A6 in r16–r22, A7 in r1 and the 68k PC in r24 — inferred from the ROM's
    /// 68k reset code at 0xFFC00510 and observed register contents).
    public var m68kState: String {
        let d = (8...15).map { hex(gpr[$0]) }.joined(separator: " ")
        let a = ((16...22).map { hex(gpr[$0]) } + [hex(gpr[1])]).joined(separator: " ")
        return "68k PC \(hex(gpr[24])) D: \(d) A: \(a)"
    }
}
