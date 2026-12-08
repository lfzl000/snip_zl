import Foundation
import SnipZLCore
import Testing

@Suite("ExtensionManager Tests")
@MainActor
struct ExtensionManagerTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnipZLTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Rejects corrupted payload with SHA-256 mismatch")
    func rejectsChecksumMismatch() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = ExtensionManager(baseDirectory: tempDir)
        let entry = ExtensionManifestEntry(
            id: .ocr,
            version: "1.0.0",
            minAppVersion: "0.1.0",
            downloadURL: URL(string: "https://example.com/ocr-helper")!,
            sizeBytes: 12,
            sha256: String(repeating: "0", count: 64),
            executableName: "snipzl-ocr-helper"
        )

        #expect(throws: ExtensionManagerError.self) {
            _ = try manager.installPayload(Data("bad payload".utf8), for: entry)
        }
        #expect(!manager.isInstalled(.ocr))
    }

    @Test("Installs verified payload outside app bundle, reloads cleanly, and uninstalls completely")
    func installReloadAndUninstall() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data("#!/bin/sh\necho ok\n".utf8)
        let expectedHash = ExtensionManager.sha256Hex(of: payload)
        let entry = ExtensionManifestEntry(
            id: .ocr,
            version: "1.0.0",
            minAppVersion: "0.1.0",
            downloadURL: URL(string: "https://example.com/ocr-helper")!,
            sizeBytes: Int64(payload.count),
            sha256: expectedHash,
            executableName: "snipzl-ocr-helper"
        )

        let manager = ExtensionManager(baseDirectory: tempDir)
        let meta = try manager.installPayload(payload, for: entry)
        #expect(meta.id == .ocr)
        #expect(manager.isInstalled(.ocr))

        let execURL = try manager.executableURL(for: .ocr)
        #expect(FileManager.default.isExecutableFile(atPath: execURL.path))
        #expect(manager.totalInstalledSizeBytes() == Int64(payload.count))

        // Fresh manager instance discovers persisted installation
        let reloaded = ExtensionManager(baseDirectory: tempDir)
        #expect(reloaded.isInstalled(.ocr))

        // Uninstall removes module directory cleanly
        try reloaded.uninstall(.ocr)
        #expect(!reloaded.isInstalled(.ocr))
        #expect(!FileManager.default.fileExists(atPath: reloaded.moduleDirectory(for: .ocr).path))
    }
}
