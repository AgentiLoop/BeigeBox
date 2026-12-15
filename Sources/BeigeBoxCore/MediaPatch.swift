import Foundation
import CryptoKit
import zlib
import Darwin

/// A version-specific, copy-only media transformation from the patches catalog.
public struct MediaPatch: Decodable, Sendable {
    public struct Fingerprint: Codable, Equatable, Sendable {
        public let size: UInt64
        public let sha256: String
    }
    public struct Hunk: Decodable, Sendable {
        let offset: UInt64
        let payload_offset: Int?
        let length: Int?
        let before_hex: String?
        let after_hex: String?
    }
    public let id: String
    public let title: String
    public let description: String?
    public let status: String
    public let source: Fingerprint
    public let result: Fingerprint
    /// Command-line options the patched image boots with (e.g. `--direct-boot`, `--boot-args`),
    /// offered by the Media Patches menu for the next Start.
    public let launch: [String: String]?
    let copy_source_to_offset: UInt64
    let payload: String?
    let payload_sha256: String?
    let hunks: [Hunk]

    public enum Failure: LocalizedError {
        case invalid(String)
        public var errorDescription: String? {
            switch self { case .invalid(let message): message }
        }
    }

    public static func load(_ url: URL) throws -> MediaPatch {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    public static func fingerprint(_ url: URL) throws -> Fingerprint {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try fingerprint(file)
    }

    private static func fingerprint(_ file: FileHandle) throws -> Fingerprint {
        try file.seek(toOffset: 0)
        var hash = SHA256()
        var size: UInt64 = 0
        while let block = try file.read(upToCount: 1_048_576), !block.isEmpty {
            hash.update(data: block)
            size += UInt64(block.count)
        }
        return Fingerprint(size: size, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private static func hex(_ text: String) throws -> Data {
        let chars = Array(text.utf8)
        guard chars.count.isMultiple(of: 2) else { throw Failure.invalid("Invalid patch bytes") }
        var data = Data()
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let byte = UInt8(String(decoding: chars[i...i+1], as: UTF8.self), radix: 16) else {
                throw Failure.invalid("Invalid patch bytes")
            }
            data.append(byte)
        }
        return data
    }

    /// Runs off the main thread. Destination creation is exclusive, including symlinks.
    public func apply(source sourceURL: URL, destination: URL, catalog: URL,
                      progress: @Sendable (String) -> Void = { _ in }) throws {
        guard copy_source_to_offset <= result.size,
              source.size <= result.size - copy_source_to_offset else {
            throw Failure.invalid("Invalid source placement")
        }
        var payloadData = Data()
        if let payload {
            guard payload == URL(fileURLWithPath: payload).lastPathComponent,
                  payload != ".", payload != ".." else { throw Failure.invalid("Invalid payload filename") }
            let compressed = try Data(contentsOf: catalog.appendingPathComponent(payload))
            let capacity = try hunks.reduce(0) { size, hunk in
                if hunk.after_hex != nil && hunk.before_hex != nil { return size }
                guard let start = hunk.payload_offset, let count = hunk.length,
                      start >= 0, count >= 0, start <= 64 * 1024 * 1024,
                      count <= 64 * 1024 * 1024 - start else {
                    throw Failure.invalid("Invalid payload range (maximum 64 MiB)")
                }
                return max(size, start + count)
            }
            payloadData = Data(count: max(1, capacity))
            var length = uLongf(payloadData.count)
            let code = payloadData.withUnsafeMutableBytes { output in
                compressed.withUnsafeBytes { input in
                    uncompress(output.bindMemory(to: Bytef.self).baseAddress!, &length,
                               input.bindMemory(to: Bytef.self).baseAddress, uLong(compressed.count))
                }
            }
            guard code == Z_OK else { throw Failure.invalid("Cannot decompress patch payload") }
            payloadData.count = Int(length)
            let hash = SHA256.hash(data: payloadData).map { String(format: "%02x", $0) }.joined()
            guard hash == payload_sha256 else { throw Failure.invalid("Payload hash mismatch") }
        }
        var edits: [(UInt64, Data?, Data)] = []
        for hunk in hunks {
            let before: Data?
            let after: Data
            if let text = hunk.after_hex, let original = hunk.before_hex {
                before = try Self.hex(original)
                after = try Self.hex(text)
                guard before?.count == after.count else { throw Failure.invalid("Patch changes instruction length") }
            } else {
                guard let start = hunk.payload_offset, let count = hunk.length,
                      start >= 0, count >= 0, start <= payloadData.count,
                      count <= payloadData.count - start else { throw Failure.invalid("Invalid payload range") }
                before = nil
                after = payloadData.subdata(in: start..<start + count)
            }
            guard hunk.offset <= result.size, UInt64(after.count) <= result.size - hunk.offset else {
                throw Failure.invalid("Patch outside output image")
            }
            edits.append((hunk.offset, before, after))
        }
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        progress("Verifying source image…")
        guard try Self.fingerprint(input) == source else {
            throw Failure.invalid("Source size or SHA-256 does not match this patch. Select the required original image or apply its prerequisite first. No output was created.")
        }
        let fd = open(destination.path, O_RDWR | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Failure.invalid("Cannot create new output: \(String(cString: strerror(errno))). Existing files are never replaced.") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var verified = false
        defer {
            try? output.close()
            if !verified { try? FileManager.default.removeItem(at: destination) }
        }
        progress("Copying image and applying patch…")
        try output.truncate(atOffset: result.size)
        try output.seek(toOffset: copy_source_to_offset)
        try input.seek(toOffset: 0)
        while let block = try input.read(upToCount: 1_048_576), !block.isEmpty {
            try output.write(contentsOf: block)
        }
        for (offset, before, after) in edits {
            try output.seek(toOffset: offset)
            if let before {
                guard try output.read(upToCount: before.count) == before else {
                    throw Failure.invalid("Original instruction bytes do not match")
                }
                try output.seek(toOffset: offset)
            }
            try output.write(contentsOf: after)
        }
        try output.synchronize()
        progress("Verifying patched image…")
        guard try Self.fingerprint(output) == result else { throw Failure.invalid("Output size or SHA-256 mismatch") }
        verified = true
    }
}
