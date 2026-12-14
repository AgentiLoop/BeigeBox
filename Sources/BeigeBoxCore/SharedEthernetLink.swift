import Foundation
import Darwin
import CSlirp

/// IPv4 shared networking (libslirp user-mode NAT). Frames have no Ethernet FCS.
///
/// libslirp and its host sockets belong to a thread of their own, which sleeps in `poll`
/// until a socket, one of libslirp's timers or a frame from the guest needs it. The
/// emulation thread only hands a frame over (`send`) and takes the next one that is waiting
/// (`receive`): it never makes a system call for the network. Polling the sockets from
/// inside the instruction loop, as this did before, cost a tenth of the emulation thread's
/// time in a profile of a boot.
public final class SharedEthernetLink: EthernetLink {
    /// `lock` protects libslirp and shutdown; `packetLock` protects only the two queues.
    /// Never hold the packet lock while calling libslirp or waiting for host sockets.
    private final class Core: @unchecked Sendable {
        let lock = NSLock()
        let packetLock = NSLock()
        var packets: [[UInt8]] = []
        var outgoing: [[UInt8]] = []
        var sockets: [pollfd] = []
        var timers: [UnsafeMutableRawPointer: Timer] = [:]
        var stack: OpaquePointer?
        var stopping = false
        /// A pipe the worker polls beside libslirp's sockets: a byte in it ends its sleep.
        var wakeRead: Int32 = -1, wakeWrite: Int32 = -1
        let finished = DispatchSemaphore(value: 0)

        func wake() {
            var byte: UInt8 = 1
            _ = write(wakeWrite, &byte, 1)
        }

        /// The worker: let libslirp's timers fire, sleep until a socket is ready (or the
        /// guest sent something, or a timer is due), and let libslirp move the data.
        func run() {
            let opaque = Unmanaged.passUnretained(self).toOpaque()
            var waiting: [pollfd] = []
            while true {
                lock.lock()
                if stopping { lock.unlock(); break }
                packetLock.lock()
                let frames = outgoing
                outgoing = []
                packetLock.unlock()
                for frame in frames {
                    frame.withUnsafeBufferPointer { slirp_input(stack, $0.baseAddress, Int32($0.count)) }
                }
                let now = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
                for timer in Array(timers.values) where timer.deadline <= now {
                    timer.deadline = .max
                    timer.callback?(timer.opaque)
                }
                sockets.removeAll(keepingCapacity: true)
                sockets.append(pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0))
                var timeout: UInt32 = 50
                slirp_pollfds_fill_socket(stack, &timeout, { fd, events, opaque in
                    guard let core = SharedEthernetLink.core(opaque) else { return -1 }
                    var mask: Int16 = 0
                    if events & Int32(SLIRP_POLL_IN) != 0 { mask |= Int16(POLLIN) }
                    if events & Int32(SLIRP_POLL_OUT) != 0 { mask |= Int16(POLLOUT) }
                    if events & Int32(SLIRP_POLL_PRI) != 0 { mask |= Int16(POLLPRI) }
                    core.sockets.append(pollfd(fd: fd, events: mask, revents: 0))
                    return Int32(core.sockets.count - 1)
                }, opaque)
                if let next = timers.values.map(\.deadline).min(), next != .max {
                    timeout = UInt32(clamping: min(Int64(timeout), max(0, next - now)))
                }
                waiting = sockets
                lock.unlock()

                // Asleep without the lock: the guest may send while the sockets are watched.
                let result = waiting.withUnsafeMutableBufferPointer {
                    Darwin.poll($0.baseAddress, nfds_t($0.count), Int32(timeout))
                }
                if result > 0, waiting[0].revents != 0 {
                    var drained = [UInt8](repeating: 0, count: 64)
                    // One drain is enough to wake us; a continuous sender must not
                    // keep the worker here indefinitely. Remaining bytes wake the next pass.
                    _ = read(wakeRead, &drained, drained.count)
                }

                lock.lock()
                if stopping { lock.unlock(); break }
                sockets = waiting
                slirp_pollfds_poll(stack, result < 0 ? 1 : 0, { index, opaque in
                    guard let core = SharedEthernetLink.core(opaque) else { return 0 }
                    let events = core.sockets[Int(index)].revents
                    var mask: Int32 = 0
                    if events & Int16(POLLIN) != 0 { mask |= Int32(SLIRP_POLL_IN) }
                    if events & Int16(POLLOUT) != 0 { mask |= Int32(SLIRP_POLL_OUT) }
                    if events & Int16(POLLPRI) != 0 { mask |= Int32(SLIRP_POLL_PRI) }
                    if events & Int16(POLLERR | POLLNVAL) != 0 { mask |= Int32(SLIRP_POLL_ERR) }
                    if events & Int16(POLLHUP) != 0 { mask |= Int32(SLIRP_POLL_HUP) }
                    return mask
                }, opaque)
                lock.unlock()
            }
            finished.signal()
        }
    }
    private final class Timer {
        let callback: SlirpTimerCb?
        let opaque: UnsafeMutableRawPointer?
        var deadline: Int64 = .max
        init(_ callback: SlirpTimerCb?, _ opaque: UnsafeMutableRawPointer?) {
            self.callback = callback; self.opaque = opaque
        }
    }
    private let core = Core()
    // libslirp retains this table, so it must not point at an initializer's stack.
    private let callbacks = UnsafeMutablePointer<SlirpCb>.allocate(capacity: 1)

    private static func core(_ opaque: UnsafeMutableRawPointer?) -> Core? {
        guard let opaque else { return nil }
        return Unmanaged<Core>.fromOpaque(opaque).takeUnretainedValue()
    }

    public init() throws {
        callbacks.initialize(to: SlirpCb())
        callbacks.pointee.send_packet = { bytes, count, opaque in
            guard let core = SharedEthernetLink.core(opaque) else { return -1 }
            core.packetLock.lock(); defer { core.packetLock.unlock() }
            if core.packets.count < 256, let bytes {
                core.packets.append(Array(UnsafeRawBufferPointer(start: bytes, count: count)))
            }
            return count
        }
        callbacks.pointee.guest_error = { message, _ in
            if let message { fputs("Ethernet: \(String(cString: message))\n", stderr) }
        }
        callbacks.pointee.clock_get_ns = { _ in Int64(DispatchTime.now().uptimeNanoseconds) }
        callbacks.pointee.timer_new = { callback, timerOpaque, opaque in
            guard let core = SharedEthernetLink.core(opaque) else { return nil }
            let timer = Timer(callback, timerOpaque)
            let pointer = Unmanaged.passUnretained(timer).toOpaque()
            core.timers[pointer] = timer
            return pointer
        }
        callbacks.pointee.timer_free = { timer, opaque in
            if let timer { SharedEthernetLink.core(opaque)?.timers.removeValue(forKey: timer) }
        }
        callbacks.pointee.timer_mod = { timer, deadline, opaque in
            if let timer { SharedEthernetLink.core(opaque)?.timers[timer]?.deadline = deadline }
        }
        callbacks.pointee.register_poll_socket = { _, _ in }
        callbacks.pointee.unregister_poll_socket = { _, _ in }
        callbacks.pointee.notify = { _ in }
        var config = SlirpConfig()
        config.version = 6
        config.in_enabled = true
        config.vnetwork.s_addr = inet_addr("10.0.2.0")
        config.vnetmask.s_addr = inet_addr("255.255.255.0")
        config.vhost.s_addr = inet_addr("10.0.2.2")
        config.vdhcp_start.s_addr = inet_addr("10.0.2.15")
        config.vnameserver.s_addr = inet_addr("10.0.2.3")
        config.if_mtu = 1500
        config.if_mru = 1500
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else {
            throw EmulationError.configuration("Ethernet: no pipe for the shared-networking thread")
        }
        for end in ends { _ = fcntl(end, F_SETFL, fcntl(end, F_GETFL) | O_NONBLOCK) }
        core.wakeRead = ends[0]; core.wakeWrite = ends[1]
        core.stack = slirp_new(&config, callbacks, Unmanaged.passUnretained(core).toOpaque())
        guard core.stack != nil else {
            close(ends[0]); close(ends[1])
            throw EmulationError.configuration("Ethernet: libslirp could not start shared networking")
        }
        // libslirp stamps a new socket's expiry with a clock it reads only in
        // slirp_pollfds_poll. Read it once here: a guest that sent before the worker's
        // first pass would otherwise have its socket stamped with time zero and closed.
        var timeout: UInt32 = 0
        slirp_pollfds_fill_socket(core.stack, &timeout, { _, _, _ in -1 }, nil)
        slirp_pollfds_poll(core.stack, 0, { _, _ in 0 }, nil)
        let worker = Thread { [core] in core.run() }
        worker.name = "BeigeBox shared networking"
        worker.qualityOfService = .userInitiated
        worker.start()
    }

    deinit {
        if core.stack != nil {
            core.lock.lock(); core.stopping = true; core.lock.unlock()
            core.wake()
            core.finished.wait()
            slirp_cleanup(core.stack)
            close(core.wakeRead); close(core.wakeWrite)
        }
        callbacks.deinitialize(count: 1)
        callbacks.deallocate()
    }

    /// Emulation thread: hand the frame to the worker without running libslirp here.
    public func send(_ frame: [UInt8]) {
        core.packetLock.lock()
        if core.outgoing.count < 256 { core.outgoing.append(frame) }
        core.packetLock.unlock()
        core.wake()
    }

    /// Emulation thread: the next frame for the guest, independent of libslirp's lock.
    public func receive() -> [UInt8]? {
        core.packetLock.lock(); defer { core.packetLock.unlock() }
        return core.packets.isEmpty ? nil : core.packets.removeFirst()
    }
}
