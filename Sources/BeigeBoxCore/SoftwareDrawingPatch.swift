import Foundation
import CryptoKit

/// Suppresses only the verified ATI Graphics Accelerator 3.4 INIT in guest RAM.
/// The display driver and the extension on disk are untouched.
public enum SoftwareDrawingPatch {
    static let prefix: [UInt8] = [
        0x60, 0x0A, 0, 0, 0x49, 0x4E, 0x49, 0x54, 0, 0, 0, 0,
        0x48, 0xE7, 0xE0, 0xC8, 0x4E, 0xBA, 0, 0xF2,
        0x41, 0xFA, 0xFF, 0xEA, 0x20, 0x08, 0xA0, 0x55,
        0x4E, 0xBA, 0, 0x90, 0x4C, 0xDF, 0x13, 0x07,
        0x4E, 0xFA, 0x01, 0x08
    ]
    static let length = 1022
    static let digest = "1f3a5e187039ea14a72db89bca2052bafea26eeaf5e9a91a94b525287063983f"

    /// Replace the INIT entry branch with RTS only when the entire resource matches.
    /// Unknown extension versions keep their original code, never a guessed patch.
    @discardableResult
    public static func patch(ram: UnsafeMutablePointer<UInt8>, size: Int) -> Int {
        var start = 0, patched = 0
        while size - start >= length {
            let match = prefix.withUnsafeBytes { bytes -> UnsafeMutableRawPointer? in
                guard let base = bytes.baseAddress else { return nil }
                return memmem(ram + start, size - start, base, bytes.count)
            }
            guard let match else { break }
            let offset = UnsafeRawPointer(match) - UnsafeRawPointer(ram)
            start = offset + prefix.count
            guard size - offset >= length else { break }
            let data = Data(bytes: ram + offset, count: length)
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else { continue }
            ram[offset] = 0x4E
            ram[offset + 1] = 0x75
            patched += 1
        }
        return patched
    }
}
