import Foundation

/// Original 32-bit Forth subset for the firmware client. Written from the language
/// specifications, not another emulator. This is not a complete IEEE 1275 firmware.
/// References: IEEE 1275-1994 section 6.3.2.6; Forth core word glossary.
final class Forth {
    struct Fault: Error, CustomStringConvertible {
        let code: Int32
        let description: String
    }

    private final class StringLiteral {
        let bytes: [UInt8]
        var address: UInt32?
        init(_ bytes: [UInt8]) { self.bytes = bytes }
    }
    private enum Instruction {
        case literal(UInt32), call(Int), branch(Int), branchZero(Int), assign(Int)
        case string(StringLiteral)
        case output([UInt8])
        case locals(Int, Int), local(Int), assignLocal(Int)
        case doLoop(Int, Bool), loop(Int), leave(Int)
    }
    private enum Word {
        case primitive((Forth) throws -> Void), body([Instruction]), value(UInt32)
        case deferred(Int?)
    }
    private var words: [Word] = []
    private var dictionary: [String: Int] = [:]
    private(set) var stack: [UInt32] = []
    private var returnStack: [UInt32] = []
    private var loops: [(index: UInt32, limit: UInt32)] = []
    private var base = 10
    private var remaining = 0
    private var depth = 0
    private var input: Parser?
    private var configuration: [String: [UInt8]] = ["boot-command": Array("boot".utf8), "boot-file": []]
    var read: ((UInt32, Int) throws -> UInt32)?
    var write: ((UInt32, Int, UInt32) throws -> Void)?
    /// Store bytes in guest memory; true requests definition-lifetime storage.
    var storeString: (([UInt8], Bool) throws -> UInt32)?
    var output: (([UInt8]) throws -> Void)?
    var milliseconds: (() throws -> UInt32)?
    var delayMilliseconds: ((UInt32) throws -> Void)?
    var findPackage: ((String) throws -> UInt32?)?
    /// Resolve a device path for find-device, which selects rather than opens.
    var findDevice: ((String) throws -> UInt32?)?
    /// The path of a package, for pwd.
    var findDevicePath: ((UInt32) throws -> String?)?
    /// Where this engine reports what it could not do, for the run's log.
    var note: ((String) -> Void)?
    /// Create an unnamed child of the given package, for new-device.
    var createDevice: ((UInt32) throws -> UInt32)?
    /// Give a package being created its name and its place in the tree.
    var nameDevice: ((UInt32, String) throws -> Void)?
    var packageProperty: ((UInt32, String) throws -> (UInt32, UInt32)?)?
    var openDevice: ((String) throws -> UInt32)?
    var closeDevice: ((UInt32) throws -> Void)?
    var instancePackage: ((UInt32) throws -> UInt32?)?
    /// Resolve a package method to an execution token in this Forth dictionary.
    var findMethod: ((UInt32, String) throws -> UInt32?)?
    var setPackageProperty: ((UInt32, String, [UInt8]) throws -> Void)?
    var frameBufferAddress: (() -> UInt32)?
    private var packageWords: [UInt32: [String: Int]] = [:]

    init(bootFile: String = "") {
        configuration["boot-file"] = Array(bootFile.utf8)
        // A session-local subset, not persistent NVRAM. Reads use temporary guest storage.
        for name in ["boot-command", "boot-file"] {
            primitive(name) { f in
                guard let value = f.configuration[name] else {
                    throw Fault(code: -13, description: "unsupported configuration variable: \(name)")
                }
                try f.pushString(value, persistent: false)
            }
        }
        primitive("setenv") { f in
            guard let input = f.input else { throw Fault(code: -16, description: "no Forth input") }
            let line = try input.configurationText()
            for _ in line { try f.tick() }
            let fields = line.split(maxSplits: 1, omittingEmptySubsequences: true) { $0 <= 32 }
            guard let first = fields.first else { throw Fault(code: -16, description: "missing configuration name") }
            let name = String(decoding: first, as: UTF8.self).lowercased()
            guard f.configuration[name] != nil else {
                throw Fault(code: -13, description: "unsupported configuration variable: \(name)")
            }
            let value = fields.count == 2
                ? Array(fields[1].drop(while: { $0 <= 32 }).reversed().drop(while: { $0 <= 32 }).reversed()) : []
            guard !value.isEmpty else {
                try f.emit(Array("Empty configuration value\r\n".utf8))
                return
            }
            try f.emit(value + [13, 10])
            f.configuration[name] = value
        }
        primitive("ms") { f in
            var remaining = try f.pop()
            if remaining == 0 { return }
            guard let delay = f.delayMilliseconds else { throw Fault(code: -21, description: "no delay provider") }
            while remaining > 0 {
                try f.tick()
                let chunk = min(remaining, 100)
                try delay(chunk)
                remaining -= chunk
            }
        }
        primitive("get-msecs") { f in
            guard let clock = f.milliseconds else { throw Fault(code: -21, description: "no clock provider") }
            try f.push(clock())
        }
        for (name, distance) in [("i", 1), ("j", 2)] {
            primitive(name) { f in
                guard f.loops.count >= distance else { throw Fault(code: -26, description: "no Forth loop index") }
                try f.push(f.loops[f.loops.count - distance].index)
            }
        }
        let instanceID = words.count
        define("my-self", .value(0))
        define("active-package", .value(0))
        // Apple's firmware carries a deferred boot-progress hook. Mac OS X Server 1.2's
        // loader installs its own animation into it ("['] slw_spin to spin"), and the
        // definition that does so fails to compile when the word is not there at all.
        define("spin", .deferred(nil))
        primitive("frame-buffer-adr") { f in
            guard let address = f.frameBufferAddress else { throw Fault(code: -21, description: "no frame buffer") }
            try f.push(address())
        }
        primitive("encode-int") { f in
            let value = try f.pop()
            try f.pushString([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }, persistent: true)
        }
        primitive("property") { f in
            let name = try f.guestName(), count = try f.pop(), address = try f.pop()
            guard count <= 0x10_0000, UInt64(address) + UInt64(count) <= 0x1_0000_0000,
                  let read = f.read, let set = f.setPackageProperty else {
                throw Fault(code: -9, description: "invalid property storage")
            }
            var package = f.activePackage
            if case .value(let handle) = f.words[instanceID], handle != 0 {
                package = try f.instancePackage?(handle) ?? package
            }
            guard package != 0 else { throw Fault(code: -9, description: "no property package") }
            var bytes: [UInt8] = []
            for offset in 0..<count {
                try f.tick()
                bytes.append(UInt8(truncatingIfNeeded: try read(address + offset, 1)))
            }
            try set(package, name, bytes)
        }
        primitive("$call-method") { f in
            let handle = try f.pop(), name = try f.guestName()
            guard let package = f.instancePackage else { throw Fault(code: -21, description: "no instance provider") }
            guard let phandle = try package(handle) else { throw Fault(code: -9, description: "invalid instance handle") }
            guard let find = f.findMethod else { throw Fault(code: -21, description: "no method provider") }
            guard let token = try f.packageWords[phandle]?[name.lowercased()].map({ UInt32($0 + 1) }) ?? find(phandle, name) else { throw Fault(code: -13, description: "undefined device method: \(name)") }
            guard token > 0 && Int(token) <= f.words.count else {
                throw Fault(code: -9, description: "invalid method execution token")
            }
            let saved = f.words[instanceID]
            f.words[instanceID] = .value(handle)
            defer { f.words[instanceID] = saved }
            try f.execute(.call(Int(token) - 1))
        }
        // IEEE 1275-1994 6.3.2.4: open a support package by name, with an argument
        // string. The packages this firmware publishes take no arguments.
        primitive("$open-package") { f in
            let name = try f.guestName()
            _ = try f.guestName()
            guard let open = f.openDevice else { throw Fault(code: -21, description: "no device provider") }
            try f.push(open("/packages/" + name))
        }
        // obp-tftp's network load, which this firmware does not provide. It exists
        // because the loader takes its execution token while patching that package.
        primitive("load") { f in try f.push(0) }
        // IEEE 1275-1994 5.3.3: byte-load evaluates an FCode image. This firmware has
        // no FCode evaluator, so the image is skipped and the run's log says so; the
        // packages it would have installed stay as this firmware publishes them.
        primitive("byte-load") { f in
            let reader = try f.pop(), address = try f.pop()
            f.note?("byte-load: FCode image at \(hex(address)) (reader \(reader)) not evaluated")
        }
        primitive("open-dev") { f in
            let path = try f.guestName()
            guard let open = f.openDevice else { throw Fault(code: -21, description: "no device provider") }
            try f.push(open(path))
        }
        primitive("close-dev") { f in
            let handle = try f.pop()
            guard let close = f.closeDevice else { throw Fault(code: -21, description: "no device provider") }
            try close(handle)
        }
        primitive("ihandle>phandle") { f in
            let handle = try f.pop()
            guard let package = f.instancePackage else { throw Fault(code: -21, description: "no instance provider") }
            guard let result = try package(handle) else { throw Fault(code: -9, description: "invalid instance handle") }
            try f.push(result)
        }
        primitive("find-package") { f in
            let name = try f.guestName()
            guard let find = f.findPackage else { throw Fault(code: -21, description: "no package provider") }
            if let handle = try find(name) { try f.push(handle); try f.push(.max) }
            else { try f.push(0) }
        }
        // IEEE 1275-1994 6.3.2.3: the device-node words. DR2's loader uses them to attach
        // a native display driver: it selects the display with find-device, then sets the
        // node's driver,AAPL,MacOS,PowerPC property to the NDRV it read from the disk.
        primitive("find-device") { f in
            let path = try f.guestName()
            try f.selectDevice(path)
        }
        primitive("dev") { f in
            guard let input = f.input else { throw Fault(code: -16, description: "no Forth input") }
            try f.selectDevice(input.requiredName())
        }
        // device-end abandons any node being created as well as the selection.
        // IEEE 1275-1994 6.3.2.2 package-to-path, as a Forth word: Mac OS X Server 1.2's
        // loader reaches it by taking pwd's execution token and subtracting 0x138, the
        // distance between the two words in Apple's firmware ("['] pwd 138 - execute"),
        // and uses it to find the path of the display it is about to open. The two words
        // are placed that same distance apart here so the arithmetic lands on this one.
        primitive("(package-to-path)") { f in
            let length = try f.pop(), buffer = try f.pop(), package = try f.pop()
            guard length > 0, let path = try f.findDevicePath?(package), let write = f.write else {
                try f.push(.max)
                return
            }
            let bytes = Array(path.utf8)
            let count = min(bytes.count, Int(length) - 1)
            for (offset, byte) in bytes.prefix(count).enumerated() {
                try f.tick()
                try write(buffer &+ UInt32(offset), 1, UInt32(byte))
            }
            try write(buffer &+ UInt32(count), 1, 0)
            try f.push(UInt32(count))
        }
        let pathWord = words.count - 1
        while words.count < pathWord + 0x138 { words.append(.primitive { _ in }) }
        // The user-interface word that shows the selected device.
        primitive("pwd") { f in
            guard let package = try f.findDevicePath?(f.activePackage) else { return }
            try f.emit(Array(package.utf8) + [13, 10])
        }
        primitive("device-end") { f in
            f.deviceStack.removeAll()
            try f.selectPackage(0)
        }
        // The loader ends its selection and then assigns the package it kept on the stack,
        // so this word leaves the stack alone.
        primitive("unselect-dev") { _ in }
        // A byte array in guest memory is already its own property encoding.
        primitive("encode-bytes") { f in
            guard f.stack.count >= 2 else { throw f.underflow() }
        }
        primitive("2swap") { f in
            let d = try f.pop(), c = try f.pop(), b = try f.pop(), a = try f.pop()
            try f.push(c); try f.push(d); try f.push(a); try f.push(b)
        }
        primitive("new-device") { f in
            guard let create = f.createDevice else { throw Fault(code: -21, description: "no device provider") }
            guard f.deviceStack.count < 8 else { throw Fault(code: -21, description: "device nesting too deep") }
            let parent = f.activePackage
            let child = try create(parent)
            f.deviceStack.append(parent)
            try f.selectPackage(child)
        }
        primitive("device-name") { f in
            let name = try f.guestName()
            guard let rename = f.nameDevice else { throw Fault(code: -21, description: "no device provider") }
            guard f.activePackage != 0 else { throw Fault(code: -22, description: "no device being created") }
            try rename(f.activePackage, name)
        }
        primitive("finish-device") { f in
            guard let parent = f.deviceStack.popLast() else {
                throw Fault(code: -22, description: "no device being created")
            }
            try f.selectPackage(parent)
        }
        primitive("get-my-property") { f in
            let name = try f.guestName()
            guard case .value(let handle) = f.words[instanceID] else {
                throw Fault(code: -9, description: "invalid current instance")
            }
            guard let package = f.instancePackage else { throw Fault(code: -21, description: "no instance provider") }
            guard let phandle = try package(handle) else { throw Fault(code: -9, description: "invalid instance handle") }
            guard let property = f.packageProperty else { throw Fault(code: -21, description: "no property provider") }
            if let (address, count) = try property(phandle, name) {
                try f.push(address); try f.push(count); try f.push(0)
            } else { try f.push(.max) }
        }
        primitive("get-package-property") { f in
            let handle = try f.pop(), name = try f.guestName()
            guard let property = f.packageProperty else { throw Fault(code: -21, description: "no property provider") }
            if let (address, count) = try property(handle, name) {
                try f.push(address); try f.push(count); try f.push(0)
            } else { try f.push(.max) }
        }
        primitive("(.)") { f in
            let value = Int32(bitPattern: try f.pop())
            try f.emit(Array((String(value, radix: f.base) + " ").utf8))
        }
        define(".", .deferred(words.count - 1))
        primitive("u.") { f in
            let value = try f.pop()
            try f.emit(Array((String(value, radix: f.base) + " ").utf8))
        }
        primitive("cr") { try $0.emit([13, 10]) }
        primitive("space") { try $0.emit([32]) }
        primitive("emit") { f in try f.emit([UInt8(truncatingIfNeeded: f.pop())]) }
        primitive("type") { f in
            let count = try f.pop(), address = try f.pop()
            guard count <= 65536 else { throw Fault(code: -18, description: "Forth output too long") }
            if count == 0 { return }
            guard UInt64(address) + UInt64(count) <= 0x1_0000_0000, let read = f.read else {
                throw Fault(code: -9, description: "invalid Forth output memory")
            }
            var bytes: [UInt8] = []
            for offset in 0..<count {
                try f.tick()
                bytes.append(UInt8(truncatingIfNeeded: try read(address + offset, 1)))
            }
            try f.emit(bytes)
        }
        primitive("'") { f in
            guard let input = f.input else { throw Fault(code: -16, description: "no Forth input") }
            try f.push(f.executionToken(input.requiredName()))
        }
        primitive("execute") { f in
            let token = try f.pop()
            guard token > 0 && Int(token) <= f.words.count else {
                throw Fault(code: -9, description: "invalid Forth execution token")
            }
            try f.execute(.call(Int(token) - 1))
        }
        primitive("dup") { f in let x = try f.pop(); try f.push(x); try f.push(x) }
        primitive("2dup") { f in
            guard f.stack.count >= 2 else { throw f.underflow() }
            let a = f.stack[f.stack.count - 2], b = f.stack[f.stack.count - 1]
            try f.push(a); try f.push(b)
        }
        primitive("drop") { _ = try $0.pop() }
        primitive("2drop") { f in
            guard f.stack.count >= 2 else { throw f.underflow() }
            f.stack.removeLast(2)
        }
        primitive("3drop") { f in
            guard f.stack.count >= 3 else { throw f.underflow() }
            f.stack.removeLast(3)
        }
        primitive("swap") { f in let b = try f.pop(), a = try f.pop(); try f.push(b); try f.push(a) }
        primitive("over") { f in guard f.stack.count >= 2 else { throw f.underflow() }; try f.push(f.stack[f.stack.count - 2]) }
        primitive("rot") { f in
            let c = try f.pop(), b = try f.pop(), a = try f.pop()
            try f.push(b); try f.push(c); try f.push(a)
        }
        primitive("-rot") { f in
            let c = try f.pop(), b = try f.pop(), a = try f.pop()
            try f.push(c); try f.push(a); try f.push(b)
        }
        primitive("nip") { f in let b = try f.pop(); _ = try f.pop(); try f.push(b) }
        primitive("tuck") { f in
            let b = try f.pop(), a = try f.pop()
            try f.push(b); try f.push(a); try f.push(b)
        }
        primitive("2over") { f in
            guard f.stack.count >= 4 else { throw f.underflow() }
            let a = f.stack[f.stack.count - 4], b = f.stack[f.stack.count - 3]
            try f.push(a); try f.push(b)
        }
        primitive("?dup") { f in let x = try f.pop(); try f.push(x); if x != 0 { try f.push(x) } }
        primitive("depth") { f in try f.push(UInt32(f.stack.count)) }
        primitive("pick") { f in
            let n = Int(try f.pop())
            guard n < f.stack.count else { throw f.underflow() }
            try f.push(f.stack[f.stack.count - 1 - n])
        }
        primitive(">r") { f in
            guard f.returnStack.count < 1024 else { throw Fault(code: -5, description: "return stack overflow") }
            f.returnStack.append(try f.pop())
        }
        primitive("r>") { f in
            guard let x = f.returnStack.popLast() else { throw f.underflow() }; try f.push(x)
        }
        primitive("r@") { f in
            guard let x = f.returnStack.last else { throw f.underflow() }; try f.push(x)
        }
        binary("+", &+); binary("-", &-); binary("*", &*)
        primitive("d+") { f in
            let bh = try f.pop(), bl = try f.pop(), ah = try f.pop(), al = try f.pop()
            let sum = (UInt64(ah) << 32 | UInt64(al)) &+ (UInt64(bh) << 32 | UInt64(bl))
            try f.push(UInt32(truncatingIfNeeded: sum)); try f.push(UInt32(sum >> 32))
        }
        primitive("move") { f in
            let count = try f.pop(), destination = try f.pop(), source = try f.pop()
            guard UInt64(source) + UInt64(count) <= 0x1_0000_0000,
                  UInt64(destination) + UInt64(count) <= 0x1_0000_0000,
                  let read = f.read, let write = f.write else {
                throw Fault(code: -9, description: "invalid move range")
            }
            for index in 0..<count {
                try f.tick()
                let offset = destination > source ? count - 1 - index : index
                try write(destination + offset, 1, read(source + offset, 1))
            }
        }
        primitive("fill") { f in
            let byte = try f.pop() & 0xFF, count = try f.pop(), address = try f.pop()
            guard UInt64(address) + UInt64(count) <= 0x1_0000_0000, let write = f.write else {
                throw Fault(code: -9, description: "invalid fill range")
            }
            for offset in 0..<count { try f.tick(); try write(address + offset, 1, byte) }
        }
        primitive("um*") { f in
            let b = UInt64(try f.pop()), a = UInt64(try f.pop())
            let product = a * b
            try f.push(UInt32(truncatingIfNeeded: product)); try f.push(UInt32(product >> 32))
        }
        primitive("bounds") { f in
            let count = try f.pop(), address = try f.pop()
            try f.push(address &+ count); try f.push(address)
        }
        primitive("erase") { f in
            let count = try f.pop(), address = try f.pop()
            guard UInt64(address) + UInt64(count) <= 0x1_0000_0000 else {
                throw Fault(code: -9, description: "invalid Forth erase range")
            }
            if count == 0 { return }
            guard let write = f.write else { throw Fault(code: -9, description: "no guest memory writer") }
            for offset in 0..<count {
                try f.tick()
                try write(address + offset, 1, 0)
            }
        }
        binary("and", &); binary("or", |); binary("xor", ^)
        binary("=", { $0 == $1 ? .max : 0 })
        binary("<", { Int32(bitPattern: $0) < Int32(bitPattern: $1) ? .max : 0 })
        binary(">=", { Int32(bitPattern: $0) >= Int32(bitPattern: $1) ? .max : 0 })
        // Signed division, with the divide-by-zero throw IEEE 1275-1994 gives it.
        for name in ["/", "mod"] {
            primitive(name) { f in
                let divisor = Int32(bitPattern: try f.pop()), dividend = Int32(bitPattern: try f.pop())
                guard divisor != 0, !(dividend == Int32.min && divisor == -1) else {
                    throw Fault(code: -10, description: "Forth division by zero")
                }
                try f.push(UInt32(bitPattern: name == "/" ? dividend / divisor : dividend % divisor))
            }
        }
        binary("<=", { Int32(bitPattern: $0) <= Int32(bitPattern: $1) ? .max : 0 })
        binary(">", { Int32(bitPattern: $0) > Int32(bitPattern: $1) ? .max : 0 })
        binary("<>", { $0 != $1 ? .max : 0 })
        binary("u<", { $0 < $1 ? .max : 0 })
        binary("lshift", { $1 < 32 ? $0 << $1 : 0 })
        binary("rshift", { $1 < 32 ? $0 >> $1 : 0 })
        // Apple's firmware spells the shifts << and >> as well.
        binary("<<", { $1 < 32 ? $0 << $1 : 0 })
        binary(">>", { $1 < 32 ? $0 >> $1 : 0 })
        unary("invert", ~); unary("not", ~)
        unary("negate", { 0 &- $0 }); unary("0=", { $0 == 0 ? .max : 0 })
        unary("0<>", { $0 != 0 ? .max : 0 })
        unary("0<", { Int32(bitPattern: $0) < 0 ? .max : 0 })
        unary("0>", { Int32(bitPattern: $0) > 0 ? .max : 0 })
        unary("1+", { $0 &+ 1 }); unary("1-", { $0 &- 1 })
        unary("4+", { $0 &+ 4 })
        unary("2*", { $0 &* 2 }); unary("2/", { UInt32(bitPattern: Int32(bitPattern: $0) >> 1) })
        primitive("hex") { $0.base = 16 }; primitive("decimal") { $0.base = 10 }
        primitive("true") { try $0.push(.max) }; primitive("false") { try $0.push(0) }
        primitive("throw") { f in
            let code = Int32(bitPattern: try f.pop())
            if code != 0 { throw Fault(code: code, description: "Forth throw \(code)") }
        }
        primitive("comp") { f in
            let count = try f.pop(), second = try f.pop(), first = try f.pop()
            guard UInt64(first) + UInt64(count) <= 0x1_0000_0000,
                  UInt64(second) + UInt64(count) <= 0x1_0000_0000 else {
                throw Fault(code: -9, description: "invalid Forth comparison range")
            }
            if count == 0 { try f.push(0); return }
            guard let read = f.read else { throw Fault(code: -9, description: "no guest memory reader") }
            for offset in 0..<count {
                try f.tick()
                let a = try read(first + offset, 1) & 0xFF
                let b = try read(second + offset, 1) & 0xFF
                if a != b { try f.push(a < b ? .max : 1); return }
            }
            try f.push(0)
        }
        primitive("decode-string") { f in
            let count = try f.pop(), address = try f.pop()
            guard count > 0, UInt64(address) + UInt64(count) <= UInt64(UInt32.max),
                  let read = f.read else {
                throw Fault(code: -9, description: "invalid Forth encoded string")
            }
            for offset in 0..<count {
                try f.tick()
                if try read(address + offset, 1) & 0xFF == 0 {
                    let consumed = offset + 1
                    try f.push(address + consumed); try f.push(count - consumed)
                    try f.push(address); try f.push(offset)
                    return
                }
            }
            throw Fault(code: -9, description: "unterminated Forth encoded string")
        }
        primitive("decode-int") { f in
            let count = try f.pop(), address = try f.pop()
            guard count >= 4, UInt64(address) + UInt64(count) <= UInt64(UInt32.max),
                  let read = f.read else {
                throw Fault(code: -9, description: "invalid Forth encoded integer")
            }
            var value: UInt32 = 0
            for offset: UInt32 in 0..<4 {
                try f.tick()
                value = (value << 8) | (try read(address + offset, 1) & 0xFF)
            }
            try f.push(address + 4); try f.push(count - 4); try f.push(value)
        }
        for (name, width) in [("@", 4), ("l@", 4), ("w@", 2), ("c@", 1)] {
            primitive(name) { f in
                let address = try f.pop()
                guard let read = f.read else { throw Fault(code: -9, description: "no guest memory reader") }
                try f.push(read(address, width))
            }
        }
        for (name, width) in [("!", 4), ("l!", 4), ("w!", 2), ("c!", 1)] {
            primitive(name) { f in
                let address = try f.pop(), value = try f.pop()
                guard let write = f.write else { throw Fault(code: -9, description: "no guest memory writer") }
                try write(address, width, value)
            }
        }
    }

    /// Package-local tokens: these methods do not install global claim/release words.
    /// This real-RAM subset uses one physical-address cell and one size cell.
    func memoryMethods(claim: @escaping (UInt32, UInt32, UInt32) -> UInt32?,
                       release: @escaping (UInt32, UInt32) -> Bool) -> [String: UInt32] {
        words.append(.primitive { f in
            let alignment = try f.pop(), size = try f.pop()
            let address = alignment == 0 ? try f.pop() : 0
            guard let base = claim(address, size, alignment) else {
                throw Fault(code: -1, description: "memory claim failed")
            }
            try f.push(base)
        })
        let claimToken = UInt32(words.count)
        words.append(.primitive { f in
            let size = try f.pop(), address = try f.pop()
            guard release(address, size) else {
                throw Fault(code: -9, description: "invalid memory release")
            }
        })
        return ["claim": claimToken, "release": UInt32(words.count)]
    }

/// Package-local byte-stream methods. The dispatcher supplies my-self.
    func streamMethods(read: @escaping (UInt32, UInt32, UInt32) -> UInt32,
                       seek: @escaping (UInt32, UInt64) -> UInt32) -> [String: UInt32] {
        let instanceID = dictionary["my-self"]
        words.append(.primitive { f in
            let count = try f.pop(), address = try f.pop()
            guard let instanceID, case .value(let handle) = f.words[instanceID] else {
                throw Fault(code: -9, description: "invalid current instance")
            }
            try f.push(read(handle, address, count))
        })
        let readToken = UInt32(words.count)
        words.append(.primitive { f in
            let high = try f.pop(), low = try f.pop()
            guard let instanceID, case .value(let handle) = f.words[instanceID] else {
                throw Fault(code: -9, description: "invalid current instance")
            }
            try f.push(seek(handle, UInt64(high) << 32 | UInt64(low)))
        })
        return ["read": readToken, "seek": UInt32(words.count)]
    }

    /// Package-local memory-management methods for /chosen's mmu instance.
    func mmuMethods(map: @escaping (UInt32, UInt32, UInt32, UInt32) throws -> Void = { _, _, _, _ in },
                    unmap: @escaping (UInt32, UInt32) throws -> Void = { _, _ in },
                    translate: @escaping (UInt32) -> (UInt32, UInt32)?) -> [String: UInt32] {
        words.append(.primitive { f in
            let virtual = try f.pop()
            guard let (physical, mode) = translate(virtual) else { try f.push(0); return }
            try f.push(physical); try f.push(mode); try f.push(.max)
        })
        let translateToken = UInt32(words.count)
        words.append(.primitive { f in
            let mode = try f.pop(), size = try f.pop(), virtual = try f.pop(), physical = try f.pop()
            try map(physical, virtual, size, mode)
        })
        let mapToken = UInt32(words.count)
        words.append(.primitive { f in
            let size = try f.pop(), virtual = try f.pop()
            try unmap(virtual, size)
        })
        return ["translate": translateToken, "map": mapToken, "unmap": UInt32(words.count)]
    }

    func displayMethods(setColors: @escaping (UInt32, UInt32, UInt32) throws -> Void) -> [String: UInt32] {
        words.append(.primitive { f in
            let count = try f.pop(), start = try f.pop(), address = try f.pop()
            try setColors(address, start, count)
        })
        return ["set-colors": UInt32(words.count)]
    }

    

    private func primitive(_ name: String, _ body: @escaping (Forth) throws -> Void) {
        define(name, .primitive(body))
    }
    /// Publish a firmware constant: the name pushes this cell.
    func defineConstant(_ name: String, _ value: UInt32) {
        define(name, .body([.literal(value)]))
    }
    private func guestName() throws -> String {
        let count = try pop(), address = try pop()
        guard count <= 65536, UInt64(address) + UInt64(count) <= 0x1_0000_0000 else {
            throw Fault(code: -9, description: "invalid Forth package name range")
        }
        if count == 0 { return "" }
        guard let read else { throw Fault(code: -9, description: "no guest memory reader") }
        var bytes: [UInt8] = []
        for offset in 0..<count {
            try tick()
            bytes.append(UInt8(truncatingIfNeeded: try read(address + offset, 1)))
        }
        guard !bytes.contains(0), let name = String(bytes: bytes, encoding: .utf8) else {
            throw Fault(code: -9, description: "invalid Forth package name")
        }
        return name
    }
    private func unary(_ name: String, _ body: @escaping (UInt32) -> UInt32) {
        primitive(name) { f in try f.push(body(f.pop())) }
    }
    private func binary(_ name: String, _ body: @escaping (UInt32, UInt32) -> UInt32) {
        primitive(name) { f in let b = try f.pop(), a = try f.pop(); try f.push(body(a, b)) }
    }
    private var activePackage: UInt32 {
        guard let id = dictionary["active-package"], case .value(let package) = words[id] else { return 0 }
        return package
    }
    private var deviceStack: [UInt32] = []
    /// Make a package current for property definitions, as find-device does.
    private func selectPackage(_ package: UInt32) throws {
        guard let id = dictionary["active-package"] else {
            throw Fault(code: -13, description: "no active-package word")
        }
        words[id] = .value(package)
    }
    private func selectDevice(_ path: String) throws {
        guard let find = findDevice else { throw Fault(code: -21, description: "no device provider") }
        guard let package = try find(path) else {
            throw Fault(code: -13, description: "no such device: \(path)")
        }
        try selectPackage(package)
    }
    private func wordID(_ name: String) -> Int? {
        packageWords[activePackage]?[name.lowercased()] ?? dictionary[name.lowercased()]
    }
    private func define(_ name: String, _ word: Word) {
        if activePackage != 0 { packageWords[activePackage, default: [:]][name.lowercased()] = words.count }
        else { dictionary[name.lowercased()] = words.count }
        words.append(word)
    }
    private func underflow() -> Fault { Fault(code: -4, description: "Forth stack underflow") }
    private func pop() throws -> UInt32 {
        guard let x = stack.popLast() else { throw underflow() }; return x
    }
    private func push(_ x: UInt32) throws {
        guard stack.count < 1024 else { throw Fault(code: -3, description: "Forth stack overflow") }
        stack.append(x)
    }

    /// IEEE 1275 interpret leaves no net change to stack depth, even when the
    /// caller supplied too few result cells. Dictionary changes still persist.
    func clientInterpret(_ source: String, arguments: [UInt32], results: Int) throws -> [UInt32] {
        let saved = stack, savedReturn = returnStack
        defer { stack = saved; returnStack = savedReturn }
        return try interpret(source, arguments: arguments, results: results)
    }

    /// Inputs and outputs are in client-interface order (top of stack first).
    /// Failure restores both stacks; successful definitions persist between calls.
    func interpret(_ source: String, arguments: [UInt32] = [], results: Int = 0,
                   budget: Int = 2_000_000) throws -> [UInt32] {
        let saved = stack, savedReturn = returnStack
        remaining = budget
        let savedInput = input
        defer { depth = 0; input = savedInput }
        do {
            for x in arguments.reversed() { try push(x) }
            let parser = Parser(source)
            input = parser
            while let token = try parser.next() {
                try tick()
                switch token.lowercased() {
                case "if", "do", "?do": try executeBody(compile(parser, temporary: token.lowercased()))
                case "else", "then": throw Fault(code: -22, description: "unbalanced Forth control structure")
                case "loop", "leave":
                    throw Fault(code: -14, description: "compile-only Forth word: \(token)")
                case ":":
                    let name = try parser.required()
                    let body = try compile(parser)
                    define(name, .body(body))
                case "value", "constant":
                    let name = try parser.required(), x = try pop()
                    if token.lowercased() == "value" { define(name, .value(x)) }
                    else { define(name, .body([.literal(x)])) }
                // IEEE 1275-1994 A.2: "n buffer: name" reserves n bytes; the name pushes
                // their address. Mac OS X Server 1.2's loader defines its own buffers.
                case "buffer:":
                    let name = try parser.required(), size = try pop()
                    guard size > 0, size <= 65536, let store = storeString else {
                        throw Fault(code: -18, description: "invalid Forth buffer size")
                    }
                    define(name, .body([.literal(try store([UInt8](repeating: 0, count: Int(size)), true))]))
                case "to": try assign(try valueID(parser.required()))
                case "defer": define(try parser.requiredName(), .deferred(nil))
                case ".\"": try emit(parser.string(hexSequences: true))
                // Apple's firmware accepts ['] while interpreting as well, and the
                // loader uses it that way when it patches a package's word.
                case "[']": try push(executionToken(parser.requiredName()))
                case "{", "->": throw Fault(code: -14, description: "compile-only Forth word: \(token)")
                case "h#", "d#": try push(number(try parser.required(), radix: token.lowercased() == "h#" ? 16 : 10))
                case "\"", "s\"":
                    try pushString(parser.string(hexSequences: token == "\""), persistent: false)
                default: try execute(resolve(token))
                }
            }
            var output: [UInt32] = []
            for _ in 0..<max(0, results) {
                guard !stack.isEmpty else { break }
                output.append(try pop())
            }
            return output
        } catch {
            stack = saved; returnStack = savedReturn
            throw error
        }
    }

    private func number(_ token: String, radix: Int) throws -> UInt32 {
        if let x = UInt32(token, radix: radix) { return x }
        if token.hasPrefix("-"), let x = UInt32(token.dropFirst(), radix: radix) { return 0 &- x }
        throw Fault(code: -13, description: "undefined Forth word: \(token)")
    }
    private func resolve(_ token: String) throws -> Instruction {
        if let id = wordID(token) { return .call(id) }
        return .literal(try number(token, radix: base))
    }
    private func valueID(_ name: String) throws -> Int {
        guard let id = wordID(name) else {
            throw Fault(code: -32, description: "not an assignable Forth word: \(name)")
        }
        switch words[id] {
        case .value, .deferred: return id
        default: throw Fault(code: -32, description: "not an assignable Forth word: \(name)")
        }
    }
    /// One-based dictionary IDs are opaque cells, not host or guest addresses.
    /// Definitions remain in words after redefinition, so existing tokens stay valid.
    private func executionToken(_ name: String) throws -> UInt32 {
        guard let id = wordID(name) else {
            throw Fault(code: -13, description: "undefined Forth word: \(name)")
        }
        return UInt32(id + 1)
    }
    private func assign(_ id: Int) throws {
        let value = try pop()
        if case .deferred = words[id] {
            guard value > 0 && Int(value) <= words.count else {
                throw Fault(code: -9, description: "invalid Forth execution token")
            }
            words[id] = .deferred(Int(value) - 1)
        } else {
            words[id] = .value(value)
        }
    }
    private func emit(_ bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { return }
        guard remaining >= bytes.count else { throw Fault(code: -256, description: "Forth execution budget exhausted") }
        remaining -= bytes.count
        guard let output else { throw Fault(code: -21, description: "no Forth output device") }
        try output(bytes)
    }
    @discardableResult
    private func pushString(_ bytes: [UInt8], persistent: Bool) throws -> UInt32 {
        guard let storeString else { throw Fault(code: -9, description: "no guest string storage") }
        let address = try storeString(bytes, persistent)
        try push(address); try push(UInt32(bytes.count))
        return address
    }
    private func tick() throws {
        guard remaining > 0 else { throw Fault(code: -256, description: "Forth execution budget exhausted") }
        remaining -= 1
    }
    private func execute(_ instruction: Instruction) throws {
        try tick()
        switch instruction {
        case .literal(let x): try push(x)
        case .assign(let id): try assign(id)
        case .output(let bytes): try emit(bytes)
        case .string(let literal):
            if let address = literal.address {
                try push(address); try push(UInt32(literal.bytes.count))
            } else {
                literal.address = try pushString(literal.bytes, persistent: true)
            }
        case .call(let id):
            guard depth < 128 else { throw Fault(code: -5, description: "Forth call depth exceeded") }
            depth += 1
            defer { depth -= 1 }
            switch words[id] {
            case .primitive(let body): try body(self)
            case .value(let x): try push(x)
            case .deferred(let target):
                if let target { try execute(.call(target)) }
                else { try emit(Array("Uninitialized defer word\r\n".utf8)) }
            case .body(let body):
                try executeBody(body)
            }
        case .branch, .branchZero, .doLoop, .loop, .leave:
            throw Fault(code: -22, description: "branch outside definition")
        case .locals, .local, .assignLocal:
            throw Fault(code: -22, description: "local outside definition")
        }
    }

    private func executeBody(_ body: [Instruction]) throws {
        var pc = 0
        var locals: [UInt32] = []
        let loopBase = loops.count
        defer { loops.removeSubrange(loopBase...) }
        while pc < body.count {
            try tick()
            let op = body[pc]; pc += 1
            switch op {
            case .branch(let target): pc = target
            case .branchZero(let target): if try pop() == 0 { pc = target }
            case .doLoop(let end, let conditional):
                let start = try pop(), limit = try pop()
                if conditional && start == limit { pc = end; continue }
                guard loops.count < 128 else { throw Fault(code: -5, description: "Forth loop depth exceeded") }
                loops.append((start, limit))
            case .loop(let target):
                guard loops.count > loopBase else { throw Fault(code: -26, description: "no Forth loop parameters") }
                let last = loops.count - 1
                loops[last].index &+= 1
                if loops[last].index == loops[last].limit { loops.removeLast() }
                else { pc = target }
            case .leave(let target):
                guard loops.count > loopBase else { throw Fault(code: -26, description: "no Forth loop parameters") }
                loops.removeLast()
                pc = target
            case .locals(let inputs, let total):
                guard stack.count >= inputs else { throw underflow() }
                locals = Array(repeating: 0, count: total)
                for index in (0..<inputs).reversed() { locals[index] = try pop() }
            case .local(let index): try push(locals[index])
            case .assignLocal(let index): locals[index] = try pop()
            default: try execute(op)
            }
        }
    }

    private func compile(_ parser: Parser, temporary: String? = nil) throws -> [Instruction] {
        var code: [Instruction] = []
        var controls: [(String, Int)] = []
        if let temporary {
            code.append(temporary == "if" ? .branchZero(0) : .doLoop(0, temporary == "?do"))
            controls.append((temporary, 0))
        }
        var leaves: [Int: [Int]] = [:]
        var locals: [String: Int] = [:]
        func mismatch() -> Fault { Fault(code: -22, description: "unbalanced Forth control structure") }
        while let token = try parser.next() {
            try tick()
            if let index = locals[token.lowercased()] {
                code.append(.local(index)); continue
            }
            switch token.lowercased() {
            case "{":
                guard code.isEmpty else { throw mismatch() }
                var inputs = 0, temporary = false
                while true {
                    try tick()
                    let name = try parser.requiredName().lowercased()
                    if name == "}" { break }
                    if name == ";" {
                        guard !temporary else { throw mismatch() }
                        temporary = true; continue
                    }
                    guard locals[name] == nil, !["{", "->", "to", "--"].contains(name) else {
                        throw Fault(code: -22, description: "invalid Forth local name: \(name)")
                    }
                    guard locals.count < 64 else { throw Fault(code: -21, description: "too many Forth locals") }
                    locals[name] = locals.count
                    if !temporary { inputs += 1 }
                }
                code.append(.locals(inputs, locals.count))
            case ";":
                guard temporary == nil, controls.isEmpty else { throw mismatch() }; return code
            case "if": controls.append(("if", code.count)); code.append(.branchZero(0))
            case "else":
                guard let (kind, at) = controls.popLast(), kind == "if" else { throw mismatch() }
                code[at] = .branchZero(code.count + 1)
                controls.append(("else", code.count)); code.append(.branch(0))
            case "then":
                guard let (kind, at) = controls.popLast(), kind == "if" || kind == "else" else { throw mismatch() }
                code[at] = kind == "if" ? .branchZero(code.count) : .branch(code.count)
                if temporary != nil && controls.isEmpty { return code }
            case "begin": controls.append(("begin", code.count))
            case "do", "?do":
                controls.append((token.lowercased(), code.count))
                code.append(.doLoop(0, token.lowercased() == "?do"))
            case "loop":
                guard let (kind, at) = controls.popLast(), kind == "do" || kind == "?do" else { throw mismatch() }
                code.append(.loop(at + 1))
                code[at] = .doLoop(code.count, kind == "?do")
                for leave in leaves.removeValue(forKey: at) ?? [] { code[leave] = .leave(code.count) }
                if temporary != nil && controls.isEmpty { return code }
            case "leave":
                guard let (_, at) = controls.last(where: { $0.0 == "do" || $0.0 == "?do" }) else { throw mismatch() }
                leaves[at, default: []].append(code.count)
                code.append(.leave(0))
            case "until", "again":
                guard let (kind, at) = controls.popLast(), kind == "begin" else { throw mismatch() }
                code.append(token.lowercased() == "until" ? .branchZero(at) : .branch(at))
            case "to", "->":
                let name = try parser.requiredName().lowercased()
                if let index = locals[name] { code.append(.assignLocal(index)) }
                else if token.lowercased() == "to" { code.append(.assign(try valueID(name))) }
                else { throw Fault(code: -32, description: "not a Forth local: \(name)") }
            case ".\"": code.append(.output(try parser.string(hexSequences: true)))
            case "[']": code.append(.literal(try executionToken(parser.requiredName())))
            case "\"", "s\"":
                code.append(.string(StringLiteral(try parser.string(hexSequences: token == "\""))))
            case "h#", "d#":
                code.append(.literal(try number(parser.required(), radix: token.lowercased() == "h#" ? 16 : 10)))
            default: code.append(try resolve(token))
            }
        }
        throw mismatch()
    }

    /// Preserve whitespace and case in the source; only word lookup folds case.
    private final class Parser {
        let bytes: [UInt8]
        var index = 0
        init(_ source: String) { bytes = Array(source.utf8) }
        func next() throws -> String? {
            while index < bytes.count {
                while index < bytes.count && bytes[index] <= 32 { index += 1 }
                guard index < bytes.count else { return nil }
                let start = index
                while index < bytes.count && bytes[index] > 32 { index += 1 }
                let token = String(decoding: bytes[start..<index], as: UTF8.self)
                if token == "\\" {
                    while index < bytes.count && bytes[index] != 10 { index += 1 }
                } else if token == "(" {
                    while index < bytes.count && bytes[index] != 41 { index += 1 }
                    guard index < bytes.count else { throw Fault(code: -16, description: "unterminated Forth comment") }
                    index += 1
                } else { return token }
            }
            return nil
        }
        func required() throws -> String {
            guard let token = try next() else { throw Fault(code: -16, description: "missing Forth name") }
            return token
        }
        /// setenv consumes the remaining input buffer, not Forth tokens.
        func configurationText() throws -> [UInt8] {
            guard bytes.count - index <= 65536 else {
                throw Fault(code: -18, description: "configuration input too long")
            }
            defer { index = bytes.count }
            return Array(bytes[index...])
        }
        /// Tick parses a name, without interpreting comment words or numeric literals.
        func requiredName() throws -> String {
            while index < bytes.count && bytes[index] <= 32 { index += 1 }
            let start = index
            while index < bytes.count && bytes[index] > 32 { index += 1 }
            guard start < index else { throw Fault(code: -16, description: "missing Forth name") }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }
        /// IEEE 1275 Annex A: quote followed by '(' starts hexadecimal byte pairs.
        /// Only the word's single delimiter is skipped; string whitespace is data.
        /// Input exhaustion also terminates the string, as with parse.
        func string(hexSequences: Bool) throws -> [UInt8] {
            if index < bytes.count && bytes[index] <= 32 { index += 1 }
            var output: [UInt8] = []
            func hex(_ byte: UInt8) -> UInt8? {
                switch byte {
                case 48...57: return byte - 48
                case 65...70: return byte - 55
                case 97...102: return byte - 87
                default: return nil
                }
            }
            func append(_ byte: UInt8) throws {
                guard output.count < 65536 else { throw Fault(code: -18, description: "Forth string too long") }
                output.append(byte)
            }
            while index < bytes.count {
                let byte = bytes[index]; index += 1
                if byte != 34 { try append(byte); continue }
                if !hexSequences || index == bytes.count { return output }
                if bytes[index] <= 32 { index += 1; return output }
                let escape = bytes[index]; index += 1
                if escape != 40 {
                    switch escape {
                    case 110: try append(10)
                    case 114: try append(13)
                    case 116: try append(9)
                    case 102: try append(12)
                    case 108: try append(10)
                    case 98: try append(8)
                    case 33: try append(7)
                    case 94:
                        guard index < bytes.count else {
                            throw Fault(code: -16, description: "missing Forth control character")
                        }
                        try append(bytes[index] & 31); index += 1
                    default: try append(escape)
                    }
                    continue
                }
                while index < bytes.count && bytes[index] != 41 {
                    guard let high = hex(bytes[index]) else { index += 1; continue }
                    index += 1
                    guard index < bytes.count, let low = hex(bytes[index]) else {
                        throw Fault(code: -16, description: "incomplete Forth hex byte")
                    }
                    index += 1
                    try append(high * 16 + low)
                }
                guard index < bytes.count else {
                    throw Fault(code: -16, description: "unterminated Forth hex sequence")
                }
                index += 1
            }
            return output
        }
    }
}
