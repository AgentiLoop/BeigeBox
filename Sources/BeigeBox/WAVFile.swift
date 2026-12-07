import Foundation

/// Diagnostic recording of the guest's sound output: 16-bit stereo PCM in a WAV file. The
/// header carries the rate of the first block; a later change of rate is not represented.
final class WAVFile {
    private let handle: FileHandle
    private var rate = 0, bytes = 0

    init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: Data(count: 44)),
              let handle = FileHandle(forWritingAtPath: path) else { return nil }
        self.handle = handle
        handle.seekToEndOfFile()
    }

    func append(_ samples: [Int16], rate: Int) {
        if self.rate == 0 { self.rate = rate }
        samples.withUnsafeBytes { handle.write(Data($0)) } // host order is little-endian, as WAV needs
        bytes += samples.count * 2
    }

    /// Writes the header; the file is complete after this.
    func close() {
        var header = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { header.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { header.append(contentsOf: $0) } }
        header.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); header.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(1); u16(2); u32(max(rate, 1)); u32(max(rate, 1) * 4); u16(4); u16(16)
        header.append(contentsOf: Array("data".utf8)); u32(bytes)
        handle.seek(toFileOffset: 0)
        handle.write(header)
        handle.seekToEndOfFile()
    }
}
