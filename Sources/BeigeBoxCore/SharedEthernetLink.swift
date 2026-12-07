import Foundation
import Darwin
import CSlirp

/// IPv4 shared networking. All calls run on the emulation thread; no privileged
/// interface or background worker is needed. Frames have no Ethernet FCS.
public final class SharedEthernetLink: EthernetLink {
    private final class State {
        var packets: [[UInt8]] = []
        var sockets: [pollfd] = []
        var timers: [UnsafeMutableRawPointer: Timer] = [:]
    }
    private final class Timer {
        let callback: SlirpTimerCb?
        let opaque: UnsafeMutableRawPointer?
        var deadline: Int64 = .max
        init(_ callback: SlirpTimerCb?, _ opaque: UnsafeMutableRawPointer?) {
            self.callback = callback; self.opaque = opaque
        }
    }
    private let state = State()
    // libslirp retains this table, so it must not point at an initializer's stack.
    private let callbacks = UnsafeMutablePointer<SlirpCb>.allocate(capacity: 1)
    private var stack: OpaquePointer?
    private var lastPoll: UInt64 = 0

    private static func state(_ opaque: UnsafeMutableRawPointer?) -> State {
        Unmanaged<State>.fromOpaque(opaque!).takeUnretainedValue()
    }

    public init() throws {
        callbacks.initialize(to: SlirpCb())
        callbacks.pointee.send_packet = { bytes, count, opaque in
            let state = SharedEthernetLink.state(opaque)
            if state.packets.count < 256, let bytes {
                state.packets.append(Array(UnsafeRawBufferPointer(start: bytes, count: count)))
            }
            return count
        }
        callbacks.pointee.guest_error = { message, _ in
            if let message { fputs("Ethernet: \(String(cString: message))\n", stderr) }
        }
        callbacks.pointee.clock_get_ns = { _ in Int64(DispatchTime.now().uptimeNanoseconds) }
        callbacks.pointee.timer_new = { callback, timerOpaque, opaque in
            let timer = Timer(callback, timerOpaque)
            let pointer = Unmanaged.passUnretained(timer).toOpaque()
            SharedEthernetLink.state(opaque).timers[pointer] = timer
            return pointer
        }
        callbacks.pointee.timer_free = { timer, opaque in
            if let timer { SharedEthernetLink.state(opaque).timers.removeValue(forKey: timer) }
        }
        callbacks.pointee.timer_mod = { timer, deadline, opaque in
            if let timer { SharedEthernetLink.state(opaque).timers[timer]?.deadline = deadline }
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
        stack = slirp_new(&config, callbacks, Unmanaged.passUnretained(state).toOpaque())
        guard stack != nil else {
            throw EmulationError.configuration("Ethernet: libslirp could not start shared networking")
        }
    }

    deinit {
        if let stack { slirp_cleanup(stack) }
        callbacks.deinitialize(count: 1)
        callbacks.deallocate()
    }

    public func send(_ frame: [UInt8]) {
        frame.withUnsafeBufferPointer { slirp_input(stack, $0.baseAddress, Int32($0.count)) }
    }

    public func receive() -> [UInt8]? {
        if !state.packets.isEmpty { return state.packets.removeFirst() }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastPoll >= 1_000_000 else { return nil }
        lastPoll = now
        for timer in Array(state.timers.values) where timer.deadline <= Int64(now / 1_000_000) {
            timer.deadline = .max
            timer.callback?(timer.opaque)
        }
        state.sockets.removeAll(keepingCapacity: true)
        let opaque = Unmanaged.passUnretained(state).toOpaque()
        var timeout: UInt32 = 0
        slirp_pollfds_fill_socket(stack, &timeout, { fd, events, opaque in
            let state = SharedEthernetLink.state(opaque)
            var mask: Int16 = 0
            if events & Int32(SLIRP_POLL_IN) != 0 { mask |= Int16(POLLIN) }
            if events & Int32(SLIRP_POLL_OUT) != 0 { mask |= Int16(POLLOUT) }
            if events & Int32(SLIRP_POLL_PRI) != 0 { mask |= Int16(POLLPRI) }
            state.sockets.append(pollfd(fd: fd, events: mask, revents: 0))
            return Int32(state.sockets.count - 1)
        }, opaque)
        let result = state.sockets.withUnsafeMutableBufferPointer {
            Darwin.poll($0.baseAddress, nfds_t($0.count), 0)
        }
        slirp_pollfds_poll(stack, result < 0 ? 1 : 0, { index, opaque in
            let events = SharedEthernetLink.state(opaque).sockets[Int(index)].revents
            var mask: Int32 = 0
            if events & Int16(POLLIN) != 0 { mask |= Int32(SLIRP_POLL_IN) }
            if events & Int16(POLLOUT) != 0 { mask |= Int32(SLIRP_POLL_OUT) }
            if events & Int16(POLLPRI) != 0 { mask |= Int32(SLIRP_POLL_PRI) }
            if events & Int16(POLLERR | POLLNVAL) != 0 { mask |= Int32(SLIRP_POLL_ERR) }
            if events & Int16(POLLHUP) != 0 { mask |= Int32(SLIRP_POLL_HUP) }
            return mask
        }, opaque)
        return state.packets.isEmpty ? nil : state.packets.removeFirst()
    }
}
