import XCTest
import CryptoKit
import zlib
@testable import BeigeBoxCore

final class MediaPatchTests: XCTestCase {
    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func fixture(_ body: (URL, URL, URL, [String: Any]) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.iso")
        let output = folder.appendingPathComponent("output.iso")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: source)
        let manifest: [String: Any] = [
            "id": "test", "title": "Test", "status": "Test only",
            "source": ["size": 4, "sha256": hash(bytes)],
            "result": ["size": 4, "sha256": hash(Data([1, 9, 3, 4]))],
            "copy_source_to_offset": 0,
            "hunks": [["offset": 1, "before_hex": "02", "after_hex": "09"]]
        ]
        try body(folder, source, output, manifest)
    }

    private func decode(_ manifest: [String: Any]) throws -> MediaPatch {
        try JSONDecoder().decode(MediaPatch.self, from: JSONSerialization.data(withJSONObject: manifest))
    }

    func testHexPatchAndSourcePreserved() throws {
        try fixture { folder, source, output, manifest in
            let patch = try decode(manifest)
            try patch.apply(source: source, destination: output, catalog: folder)
            XCTAssertEqual(try Data(contentsOf: output), Data([1, 9, 3, 4]))
            XCTAssertEqual(try Data(contentsOf: source), Data([1, 2, 3, 4]))
            XCTAssertEqual(try MediaPatch.fingerprint(output), patch.result)
        }
    }

    func testWrongSourceCreatesNothing() throws {
        try fixture { folder, source, output, manifest in
            try Data([5]).write(to: source)
            XCTAssertThrowsError(try decode(manifest).apply(source: source, destination: output, catalog: folder))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testExistingDestinationAndInPlaceAndSymlinkRefused() throws {
        try fixture { folder, source, output, manifest in
            let patch = try decode(manifest)
            try Data([8]).write(to: output)
            XCTAssertThrowsError(try patch.apply(source: source, destination: output, catalog: folder))
            XCTAssertEqual(try Data(contentsOf: output), Data([8]))
            XCTAssertThrowsError(try patch.apply(source: source, destination: source, catalog: folder))
            let link = folder.appendingPathComponent("link.iso")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
            XCTAssertThrowsError(try patch.apply(source: source, destination: link, catalog: folder))
            XCTAssertEqual(try Data(contentsOf: source), Data([1, 2, 3, 4]))
        }
    }

    func testInvalidExpectedBytesAndResultRemoveOutput() throws {
        try fixture { folder, source, output, manifest in
            var bad = manifest
            bad["hunks"] = [["offset": 1, "before_hex": "ff", "after_hex": "09"]]
            XCTAssertThrowsError(try decode(bad).apply(source: source, destination: output, catalog: folder))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            bad = manifest
            bad["result"] = ["size": 4, "sha256": String(repeating: "0", count: 64)]
            XCTAssertThrowsError(try decode(bad).apply(source: source, destination: output, catalog: folder))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testShiftedCopyAndCompressedPayload() throws {
        try fixture { folder, source, output, manifest in
            let payload = Data([8, 9, 10])
            var length = compressBound(uLong(payload.count))
            var compressed = Data(count: Int(length))
            let code = compressed.withUnsafeMutableBytes { out in
                payload.withUnsafeBytes { input in
                    compress(out.bindMemory(to: Bytef.self).baseAddress!, &length,
                             input.bindMemory(to: Bytef.self).baseAddress!, uLong(payload.count))
                }
            }
            XCTAssertEqual(code, Z_OK)
            compressed.count = Int(length)
            try compressed.write(to: folder.appendingPathComponent("payload.zlib"))
            var shifted = manifest
            shifted["copy_source_to_offset"] = 2
            shifted["result"] = ["size": 7, "sha256": hash(Data([8, 9, 1, 2, 3, 4, 10]))]
            shifted["payload"] = "payload.zlib"
            shifted["payload_sha256"] = hash(payload)
            shifted["hunks"] = [["offset": 0, "payload_offset": 0, "length": 2],
                                ["offset": 6, "payload_offset": 2, "length": 1]]
            try decode(shifted).apply(source: source, destination: output, catalog: folder)
            XCTAssertEqual(try Data(contentsOf: output), Data([8, 9, 1, 2, 3, 4, 10]))
            try FileManager.default.removeItem(at: output)
            shifted["payload_sha256"] = "bad"
            XCTAssertThrowsError(try decode(shifted).apply(source: source, destination: output, catalog: folder))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testInvalidRangesRefused() throws {
        try fixture { folder, source, output, manifest in
            var bad = manifest
            bad["hunks"] = [["offset": 4, "before_hex": "02", "after_hex": "09"]]
            XCTAssertThrowsError(try decode(bad).apply(source: source, destination: output, catalog: folder))
            bad = manifest
            bad["copy_source_to_offset"] = 1
            XCTAssertThrowsError(try decode(bad).apply(source: source, destination: output, catalog: folder))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testPantherCatalogEntry() throws {
        let catalog = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("patches")
        let patch = try MediaPatch.load(catalog.appendingPathComponent("panther-direct-boot.json"))
        XCTAssertEqual(patch.launch?["--direct-boot"], "flat")
        XCTAssertEqual(patch.launch?["--boot-args"], "/boot-disk:9,\\mach_kernel -v rd=disk1s0s9")
        XCTAssertEqual(patch.result.size, 679_452_672)
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_PANTHER_TEST_SOURCE"] else {
            throw XCTSkip("Set BEIGEBOX_PANTHER_TEST_SOURCE to the original Panther Disk 1 for full reconstruction")
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iso")
        defer { try? FileManager.default.removeItem(at: output) }
        try patch.apply(source: URL(fileURLWithPath: path), destination: output, catalog: catalog)
        XCTAssertEqual(try MediaPatch.fingerprint(output), patch.result)
    }

    func testLocalTigerCatalogReconstruction() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_PATCH_TEST_SOURCE"] else {
            throw XCTSkip("Set BEIGEBOX_PATCH_TEST_SOURCE to the original Tiger DVD for full reconstruction")
        }
        let catalog = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("patches")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var source = URL(fileURLWithPath: path)
        for name in ["tiger-direct-boot", "tiger-legacy-size-check"] {
            let patch = try MediaPatch.load(catalog.appendingPathComponent(name + ".json"))
            let output = folder.appendingPathComponent(name + ".iso")
            try patch.apply(source: source, destination: output, catalog: catalog)
            XCTAssertEqual(try MediaPatch.fingerprint(output), patch.result)
            source = output
        }
    }
}
