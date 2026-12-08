import CleanupKit
import Foundation
import XCTest

final class APFSVolumeIndexTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macdefier-apfs-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func writeBytes(_ count: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(repeating: 0x5A, count: count)
        try data.write(to: url, options: .atomic)
    }

    func testIncrementalPatchMatchesFullScanAcrossMutations() throws {
        let root = tempDir.appendingPathComponent("tree", isDirectory: true)
        let dbURL = tempDir.appendingPathComponent("index.sqlite")
        let dirA = root.appendingPathComponent("alpha", isDirectory: true)
        let dirB = root.appendingPathComponent("beta", isDirectory: true)
        let nested = dirA.appendingPathComponent("deep", isDirectory: true)

        try writeBytes(16_384, to: root.appendingPathComponent("root-file.bin"))
        try writeBytes(32_768, to: dirA.appendingPathComponent("a1.bin"))
        try writeBytes(65_536, to: nested.appendingPathComponent("d1.bin"))
        try writeBytes(24_576, to: dirB.appendingPathComponent("b1.bin"))

        let index = APFSVolumeIndex(databaseURL: dbURL)
        defer { index.invalidateAll(removePersisted: false) }

        // 1. Cold scan populates in-memory watch + SQLite WAL snapshot.
        let cold = index.scanInteractive(root: root)
        let ground0 = DiskUsageScanner.scanInteractive(root: root)
        XCTAssertEqual(cold.root?.allocatedBytes, ground0.root?.allocatedBytes)
        XCTAssertEqual(cold.root?.logicalBytes, ground0.root?.logicalBytes)

        // 2. Warm no-change scan returns exact totals immediately.
        let warm0 = index.scanInteractive(root: root)
        XCTAssertEqual(warm0.root?.allocatedBytes, ground0.root?.allocatedBytes)
        XCTAssertEqual(warm0.root?.logicalBytes, ground0.root?.logicalBytes)

        // 3. Add a file directly in root + grow a file inside beta + add brand-new dir gamma.
        let newRootFile = root.appendingPathComponent("root-extra.bin")
        let betaFile = dirB.appendingPathComponent("b1.bin")
        let dirGamma = root.appendingPathComponent("gamma", isDirectory: true)
        let gammaFile = dirGamma.appendingPathComponent("g1.bin")
        try writeBytes(40_960, to: newRootFile)
        try writeBytes(98_304, to: betaFile)
        try writeBytes(50_000, to: gammaFile)

        index.markDirty(paths: [newRootFile.path, betaFile.path, dirGamma.path])
        let patched1 = index.scanInteractive(root: root)
        let ground1 = DiskUsageScanner.scanInteractive(root: root)
        XCTAssertEqual(patched1.root?.logicalBytes, ground1.root?.logicalBytes)
        XCTAssertEqual(patched1.root?.allocatedBytes, ground1.root?.allocatedBytes)
        XCTAssertEqual(patched1.nodes[PathGate.standardizeOnly(dirGamma.path)]?.logicalBytes, 50_000)
        XCTAssertEqual(patched1.nodes[PathGate.standardizeOnly(dirB.path)]?.logicalBytes, 98_304)

        // 4. Delete entire subdirectory alpha and verify subtraction propagates to root.
        try FileManager.default.removeItem(at: dirA)
        index.markDirty(paths: [dirA.path])
        let patched2 = index.scanInteractive(root: root)
        let ground2 = DiskUsageScanner.scanInteractive(root: root)
        XCTAssertNil(patched2.nodes[PathGate.standardizeOnly(dirA.path)])
        XCTAssertNil(patched2.nodes[PathGate.standardizeOnly(nested.path)])
        XCTAssertEqual(patched2.root?.logicalBytes, ground2.root?.logicalBytes)
        XCTAssertEqual(patched2.root?.allocatedBytes, ground2.root?.allocatedBytes)

        // 5. Verify SQLite persistence wrote the database file cleanly.
        index.flushPersistence()
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbURL.path))
    }

    func testAppBundleSizeCacheHitsAndInvalidatesOnChange() throws {
        let dbURL = tempDir.appendingPathComponent("apps.sqlite")
        let appDir = tempDir.appendingPathComponent("Demo.app", isDirectory: true)
        let infoPlist = appDir.appendingPathComponent("Contents/Info.plist")
        try writeBytes(256, to: infoPlist)

        let index = APFSVolumeIndex(databaseURL: dbURL)
        defer { index.invalidateAll(removePersisted: false) }

        XCTAssertNil(index.cachedAppBundleSize(at: appDir.path, version: "1.0"))
        index.storeAppBundleSize(at: appDir.path, version: "1.0", bytes: 12_345_678)
        XCTAssertEqual(index.cachedAppBundleSize(at: appDir.path, version: "1.0"), 12_345_678)
        // Different version must miss.
        XCTAssertNil(index.cachedAppBundleSize(at: appDir.path, version: "1.1"))
        index.flushPersistence()

        // New instance pointing to the same SQLite DB must hydrate from disk.
        let reloaded = APFSVolumeIndex(databaseURL: dbURL)
        XCTAssertEqual(reloaded.cachedAppBundleSize(at: appDir.path, version: "1.0"), 12_345_678)

        // Modifying Info.plist changes fingerprint -> cache miss.
        try writeBytes(512, to: infoPlist)
        XCTAssertNil(reloaded.cachedAppBundleSize(at: appDir.path, version: "1.0"))

        // Re-store and confirm markDirty invalidates.
        reloaded.storeAppBundleSize(at: appDir.path, version: "1.0", bytes: 99_000)
        XCTAssertEqual(reloaded.cachedAppBundleSize(at: appDir.path, version: "1.0"), 99_000)
        reloaded.markDirty(paths: [appDir.path])
        XCTAssertNil(reloaded.cachedAppBundleSize(at: appDir.path, version: "1.0"))
    }
}
