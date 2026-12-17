import Foundation

/// Extra processors on the Beige G3 board, which never had any (Docs/Multiprocessor.md).
///
/// The cores share memory and the bus; they take turns on the host thread, each running
/// the same guest time per device pass, so their time bases stay together. Only the first
/// core receives Heathrow's interrupts. Starting a core and interrupting one (an IPI) are
/// not Gossamer hardware, and Tiger's Gossamer CPU driver (AppleGossamerPE's GossamerCPU)
/// supports exactly one processor, so both happen at a few entry points of Mac OS X
/// 10.4.11's kernel (xnu-792.25.20, ppc): when the processor is about to run one of them
/// the host does what an MP-capable platform driver would. Each entry point is recognised
/// by its instruction words as well as its address; any other system never matches, its
/// extra cores are never started, and it runs on the first core as before.
final class Multiprocessor {
    /// A kernel entry point the host takes part in.
    struct Hook {
        let address: UInt32
        let words: [UInt32]
    }
    /// IOCPUInterruptController::initCPUInterruptController(int): the CPU count it is given
    /// sizes its vectors and becomes the kernel's ml_init_max_cpus.
    static let initController = Hook(address: 0x002E_2F34, words: [0x7C08_02A6, 0xBF81_FFF0, 0x9001_0008, 0x3D80_0035])
    /// ml_init_max_cpus(unsigned int), which panics when called a second time.
    static let initMaximum = Hook(address: 0x000A_E2A0, words: [0x7C08_02A6, 0x3CA0_0036, 0xBF61_FFEC, 0x9001_0008])
    /// IOCPUInterruptController::registerCPUInterruptController().
    static let registerController = Hook(address: 0x002E_3080, words: [0x7C08_02A6, 0xBFA1_FFF4, 0x9001_0008, 0x3880_0000])
    /// IOCPUInterruptController::enableCPUInterrupt(IOCPU *).
    static let enableInterrupt = Hook(address: 0x002E_321C, words: [0x3C40_0035, 0x7C08_02A6, 0x38C2_0BC0, 0xBF81_FFF0])
    /// ml_processor_register(ml_processor_info_t *, processor_t *, ipi_handler_t *).
    static let registerProcessor = Hook(address: 0x000A_E000, words: [0x7C40_0026, 0x7C08_02A6, 0xBF61_FFEC, 0x9001_0008, 0x9041_0004, 0x7C7D_1B78])
    /// PE_cpu_start(cpu_id_t, vm_offset_t start_paddr, vm_offset_t arg_paddr).
    static let startProcessor = Hook(address: 0x002E_21B4, words: [0xBFA1_FFF4, 0x7C9F_2378, 0x3C80_0035, 0x7C08_02A6])
    /// IOCPU::signalCPU(IOCPU *target): an empty method GossamerCPU does not override.
    static let signalProcessor = Hook(address: 0x002E_2BFC, words: [0x4E80_0020, 0x4E80_0020, 0x8063_0054, 0x4E80_0020])
    /// IOCPUInterruptController::handleInterrupt(void *, IOService *, int source).
    static let handleInterrupt = Hook(address: 0x002E_3408, words: [0x7C08_02A6, 0x54C6_2834, 0x9001_0008, 0x9421_FFC0])
    /// cpu_signal_handler(void): what ml_processor_register hands back as the IPI handler.
    static let signalHandler = Hook(address: 0x0009_39D8, words: [])

    let cores: [PowerPC750]
    /// Which cores are running; the first always is.
    private(set) var running: [Bool]
    /// An inter-processor interrupt waiting for each core.
    private(set) var pending: [Bool]
    /// IOCPU objects (guest addresses) in the order they registered, which is the kernel's
    /// processor numbering: the first registered is the processor already running.
    private(set) var processors: [UInt32] = []
    /// The CPU interrupt controller every processor shares; GossamerCPU makes one per CPU.
    private var controller: UInt32?
    /// Whether ml_init_max_cpus has run.
    private var maximumSet = false
    /// Hooks taken, by kernel address (diagnostics).
    private(set) var taken: [UInt32: Int] = [:]
    /// Called when a core's interrupt input changes (Machine recomputes core 0's).
    var interruptChanged: ((Int) -> Void)?

    init(cores: [PowerPC750]) {
        self.cores = cores
        running = cores.indices.map { $0 == 0 }
        pending = cores.map { _ in false }
    }

    func reset() {
        running = cores.indices.map { $0 == 0 }
        pending = cores.map { _ in false }
        processors = []
        controller = nil
        maximumSet = false
    }

    /// Whether `pc` is one of the entry points (cheap; the words are checked in `take`).
    @inline(__always) static func watches(_ pc: UInt32) -> Bool {
        switch pc {
        case initController.address, initMaximum.address, registerController.address, enableInterrupt.address,
             registerProcessor.address, startProcessor.address, signalProcessor.address,
             handleInterrupt.address: return true
        default: return false
        }
    }

    private func matches(_ core: PowerPC750, _ hook: Hook) -> Bool {
        for (k, word) in hook.words.enumerated() {
            guard let value = try? core.load(hook.address &+ UInt32(k * 4), 4), value == word else { return false }
        }
        return true
    }

    /// Return from the function the core has just entered, with `result` in r3.
    private func returnFrom(_ core: PowerPC750, result: UInt32) {
        core.gpr[3] = result
        core.pc = core.lr
    }

    /// Called with core `index` about to execute the instruction at a watched pc. Returns
    /// whether the host moved the core's pc (the instruction there must not run now).
    func take(_ core: PowerPC750, index: Int) -> Bool {
        let pc = core.pc
        switch pc {
        case Self.initController.address:
            guard matches(core, Self.initController) else { return false }
            if controller == nil { controller = core.gpr[3] }
            core.gpr[4] = UInt32(cores.count)
            count(pc, core)
            return false
        case Self.initMaximum.address:
            guard matches(core, Self.initMaximum) else { return false }
            // Every GossamerCPU initialises a controller of its own, and each would set the
            // maximum again, which panics ("Invalid call"): the first one sets it.
            guard maximumSet else { maximumSet = true; return false }
            count(pc, core)
            returnFrom(core, result: core.gpr[3])
            return true
        case Self.registerController.address:
            guard matches(core, Self.registerController), let shared = controller, core.gpr[3] != shared else { return false }
            count(pc, core)
            returnFrom(core, result: core.gpr[3])
            return true
        case Self.enableInterrupt.address:
            guard matches(core, Self.enableInterrupt), let shared = controller else { return false }
            core.gpr[3] = shared
            count(pc, core)
            return false
        case Self.registerProcessor.address:
            guard matches(core, Self.registerProcessor) else { return false }
            let info = core.gpr[3]
            guard let processor = try? core.load(info, 4) else { return false }
            let number = processors.firstIndex(of: processor) ?? processors.count
            if number == processors.count {
                guard number < cores.count else { return false }
                processors.append(processor)
            }
            // GossamerCPU calls every processor the boot processor.
            try? core.store(info &+ 4, 4, number == 0 ? 1 : 0)
            // IOCPU::_cpuNumber, which GossamerCPU never sets: the interrupt source the
            // CPU interrupt controller sees for this processor.
            try? core.store(processor &+ 0x54, 4, UInt32(number))
            count(pc, core)
            return false
        case Self.startProcessor.address:
            guard matches(core, Self.startProcessor), let number = processors.firstIndex(of: core.gpr[3]),
                  number > 0, number < cores.count else { return false }
            start(number, from: core)
            count(pc, core)
            returnFrom(core, result: 0)
            return true
        case Self.signalProcessor.address:
            guard matches(core, Self.signalProcessor), let number = processors.firstIndex(of: core.gpr[4]),
                  number < cores.count else { return false }
            pending[number] = true
            interruptChanged?(number)
            count(pc, core)
            returnFrom(core, result: 0)
            return true
        case Self.handleInterrupt.address:
            guard pending[index], matches(core, Self.handleInterrupt) else { return false }
            pending[index] = false
            interruptChanged?(index)
            count(pc, core)
            // A tail call: cpu_signal_handler returns to handleInterrupt's caller.
            core.pc = Self.signalHandler.address
            return true
        default:
            return false
        }
    }

    /// BEIGEBOX_MP_LOG=1: a line for every entry point taken.
    private static let logs = ProcessInfo.processInfo.environment["BEIGEBOX_MP_LOG"] == "1"

    private func count(_ pc: UInt32, _ core: PowerPC750) {
        taken[pc, default: 0] += 1
        if Self.logs {
            print(String(format: "MP: %08X on cpu%d r3=%08X r4=%08X lr=%08X", pc, cores.firstIndex { $0 === core } ?? -1,
                         core.gpr[3], core.gpr[4], core.lr))
        }
    }

    /// A core starting at the reset vector in real mode, where the kernel's handler at 0x100
    /// reads the ResetHandler block PE_cpu_start's caller filled in (type 1: jump to its
    /// address with its argument in r3). Its clock starts level with the starting core's.
    private func start(_ number: Int, from starter: PowerPC750) {
        let core = cores[number]
        core.reset()
        core.alignTime(with: starter)
        core.msr = 0
        core.pc = 0x100
        running[number] = true
        pending[number] = false
        interruptChanged?(number)
    }
}
