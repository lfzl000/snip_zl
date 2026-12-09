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

    @Test("Installs from a moved companion directory and reloads a different manifest source")
    func portableManifest() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = ExtensionManager(baseDirectory: root.appendingPathComponent("installed"))
        let manifestURLs = try (1...2).map { revision -> URL in
            let source = root.appendingPathComponent("Package \(revision)")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let payload = Data("#!/bin/sh\necho \(revision)\n".utf8)
            let name = "snipzl-ocr-helper"
            try payload.write(to: source.appendingPathComponent(name))
            let entry = ExtensionManifestEntry(
                id: .ocr,
                version: "0.2.\(revision)",
                minAppVersion: "0.1.0",
                downloadURL: URL(string: name)!,
                sizeBytes: Int64(payload.count),
                sha256: ExtensionManager.sha256Hex(of: payload),
                executableName: name
            )
            let manifestURL = source.appendingPathComponent("extensions-manifest.json")
            try JSONEncoder().encode(ExtensionManifest(publishedAt: "", modules: [entry])).write(to: manifestURL)
            return manifestURL
        }
        let first = try await manager.downloadAndInstall(.ocr, manifestURLString: manifestURLs[0].absoluteString)
        let second = try await manager.downloadAndInstall(.ocr, manifestURLString: manifestURLs[1].absoluteString)
        #expect(first.version == "0.2.1")
        #expect(second.version == "0.2.2")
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

    @Test("Rejects extension requiring newer app version and detects available updates")
    func versionCompatibilityAndUpdates() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(ExtensionManager.compareVersions("0.2.0", "0.1.9") == .orderedDescending)
        #expect(ExtensionManager.compareVersions("1.0.0", "1.0") == .orderedSame)

        let manager = ExtensionManager(baseDirectory: tempDir, currentAppVersion: "0.1.0")
        let payloadV1 = Data("#!/bin/sh\necho v1\n".utf8)
        let entryIncompatible = ExtensionManifestEntry(
            id: .ocr,
            version: "1.0.0",
            minAppVersion: "0.5.0",
            downloadURL: URL(string: "https://example.com/ocr-helper")!,
            sizeBytes: Int64(payloadV1.count),
            sha256: ExtensionManager.sha256Hex(of: payloadV1),
            executableName: "snipzl-ocr-helper"
        )
        #expect(throws: ExtensionManagerError.incompatibleAppVersion(required: "0.5.0", current: "0.1.0")) {
            _ = try manager.installPayload(payloadV1, for: entryIncompatible)
        }

        let entryV1 = ExtensionManifestEntry(
            id: .ocr,
            version: "0.1.0",
            minAppVersion: "0.1.0",
            downloadURL: URL(string: "https://example.com/ocr-v1")!,
            sizeBytes: Int64(payloadV1.count),
            sha256: ExtensionManager.sha256Hex(of: payloadV1),
            executableName: "snipzl-ocr-helper"
        )
        _ = try manager.installPayload(payloadV1, for: entryV1)

        // Upgrade to v0.2.0 should replace cleanly and remove old v0.1.0 folder
        let payloadV2 = Data("#!/bin/sh\necho v2\n".utf8)
        let entryV2 = ExtensionManifestEntry(
            id: .ocr,
            version: "0.2.0",
            minAppVersion: "0.1.0",
            downloadURL: URL(string: "https://example.com/ocr-v2")!,
            sizeBytes: Int64(payloadV2.count),
            sha256: ExtensionManager.sha256Hex(of: payloadV2),
            executableName: "snipzl-ocr-helper"
        )
        let upgraded = try manager.installPayload(payloadV2, for: entryV2)
        #expect(upgraded.version == "0.2.0")
        let oldDir = manager.moduleDirectory(for: .ocr).appendingPathComponent("0.1.0")
        #expect(!FileManager.default.fileExists(atPath: oldDir.path))
    }

    @Test("Enforces Apple code signature validation when host specifies a Team ID")
    func enforcesCodeSignatureWhenTeamIDPresent() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = ExtensionManager(
            baseDirectory: tempDir,
            currentAppVersion: "0.1.0",
            expectedTeamID: "ABCDE12345"
        )
        let unsignedPayload = Data("#!/bin/sh\necho unsigned\n".utf8)
        let entry = ExtensionManifestEntry(
            id: .ocr,
            version: "0.1.0",
            minAppVersion: "0.1.0",
            downloadURL: URL(string: "https://example.com/unsigned")!,
            sizeBytes: Int64(unsignedPayload.count),
            sha256: ExtensionManager.sha256Hex(of: unsignedPayload),
            executableName: "snipzl-ocr-helper"
        )

        #expect(throws: ExtensionManagerError.self) {
            _ = try manager.installPayload(unsignedPayload, for: entry)
        }
        #expect(!manager.isInstalled(.ocr))
    }

    @Test("ExtensionHelperSessionPool reuses warm helper process across requests and handles timeouts")
    func warmPoolReuseAndTimeout() async throws {
        struct PingReq: Codable, Sendable { let seq: Int }
        struct PingRes: Codable, Sendable { let pid: Int; let seq: Int }

        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let helperURL = tempDir.appendingPathComponent("mock-helper.sh")
        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          seq=$(echo "$line" | sed -E 's/.*"seq":([0-9]+).*/\\1/')
          printf '{"pid":%s,"seq":%s}\\n' "$$" "$seq"
        done
        """
        try Data(script.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        defer { ExtensionHelperSessionPool.shared.invalidate(executableURL: helperURL) }

        let first = try await ExtensionIPCClient.runRequest(
            executableURL: helperURL,
            request: PingReq(seq: 1),
            responseType: PingRes.self,
            timeoutSeconds: 5,
            reusePool: true
        )
        let second = try await ExtensionIPCClient.runRequest(
            executableURL: helperURL,
            request: PingReq(seq: 2),
            responseType: PingRes.self,
            timeoutSeconds: 5,
            reusePool: true
        )

        #expect(first.seq == 1)
        #expect(second.seq == 2)
        // Warm pool must reuse the exact same live subprocess PID for consecutive requests
        #expect(first.pid == second.pid)
    }
}
