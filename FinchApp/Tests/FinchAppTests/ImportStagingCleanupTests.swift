import XCTest
import FinchCore
@testable import FinchApp

/// Every import unpacks its pack into `import-staging/` in the app's temporary folder.
/// A finished import left that folder behind, a full copy of the ledger and its
/// receipts each time, and nothing removed them (#896).
@MainActor
final class ImportStagingCleanupTests: XCTestCase {

    private var root: URL { FinchStore.importStagingRoot }

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: "finch", subdirectory: "Fixtures/roundtrip")))
    }

    /// This run's staging folders. Not the whole root: the test host's own launch
    /// removes earlier runs' folders in the background, while these tests run.
    private func staged() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix(FinchStore.stagingRun + "-") })
    }

    /// A folder `name` in the staging root with a file in it, as an earlier run left one.
    private func plant(_ name: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("left over".utf8).write(to: folder.appendingPathComponent("finch.sqlite3"))
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    // MARK: - A finished import

    func test_anImportLeavesNothingStaged() async throws {
        let before = staged()
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        XCTAssertFalse(store.accounts.isEmpty, "the pack was imported")
        XCTAssertEqual(staged(), before)
    }

    /// A restore loads a backup's bytes the same way.
    func test_aRestoreLeavesNothingStaged() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let backup = try await store.buildPack()
        let before = staged()
        try await store.loadPack(from: backup, confirmOverwrite: true)
        XCTAssertFalse(store.accounts.isEmpty, "the backup was restored")
        XCTAssertEqual(staged(), before)
    }

    func test_aForceImportLeavesNothingStaged() async throws {
        let before = staged()
        let store = FinchStore()
        do {
            try await store.loadPack(from: try fixture("dirty"), confirmOverwrite: true)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}
        XCTAssertEqual(staged().subtracting(before).count, 1, "the rejected pack is held for Force import")

        try store.forceImportCurrentPack()

        XCTAssertFalse(store.accounts.isEmpty, "the rejected pack was forced in")
        XCTAssertEqual(staged(), before)
    }

    /// Nothing holds a pack whose swap failed: the next try unpacks it again.
    func test_aFailedSwapLeavesNothingStaged() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let before = staged()
        let pack = try FinchStore.stage(try fixture("sample"))
        try FileManager.default.removeItem(at: pack.dbPath)

        XCTAssertThrowsError(try store.swapInAndProject(stagedDB: pack.dbPath,
                                                        stagedAttachments: pack.attachmentsDir,
                                                        problems: []))

        XCTAssertEqual(staged(), before)
        XCTAssertNotNil(store.dbQueue, "the live database is still open")
    }

    /// The tidy-up removes a staging folder only: a database swapped in from anywhere
    /// else leaves its folder alone.
    func test_aSwapFromOutsideStagingRemovesNothing() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appendingPathComponent("other.txt")
        try Data("keep".utf8).write(to: other)

        XCTAssertThrowsError(try store.swapInAndProject(
            stagedDB: folder.appendingPathComponent("finch.sqlite3"), stagedAttachments: nil, problems: []))

        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: FileManager.default.temporaryDirectory.path))
    }

    /// A database straight in the temporary folder: its folder is the temporary folder
    /// itself, which holds the tests' live database (`finch-tests/`).
    func test_aSwapFromTheTemporaryFolderItselfRemovesNothing() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try fixture("sample"), confirmOverwrite: true)
        let tmp = FileManager.default.temporaryDirectory
        XCTAssertTrue(FinchStore.dataDirectory.standardizedFileURL.path
            .hasPrefix(tmp.standardizedFileURL.path), "the live test database is in the temporary folder")

        XCTAssertThrowsError(try store.swapInAndProject(
            stagedDB: tmp.appendingPathComponent("no-such-\(UUID().uuidString).sqlite3"),
            stagedAttachments: nil, problems: []))

        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: FinchStore.dataDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.liveDBURL.path))
    }

    // MARK: - At launch

    func test_launchRemovesStagingFromEarlierRuns_andAHeldRejectedPackStillForces() async throws {
        let store = FinchStore()
        do {
            try await store.loadPack(from: try fixture("dirty"), confirmOverwrite: true)
            XCTFail("expected the audit gate to stop the import")
        } catch PackError.auditFailed {}
        let held = try XCTUnwrap(store.pendingRejected).stagedDB.deletingLastPathComponent()
        // One named the way staging was before #896, one as another run names it.
        let unnamed = try plant(UUID().uuidString)
        let earlierRun = try plant("\(UUID().uuidString)-\(UUID().uuidString)")

        FinchStore.removeEarlierImportStaging()

        XCTAssertFalse(FileManager.default.fileExists(atPath: unnamed.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: earlierRun.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: held.path), "this run's held pack stays")

        try store.forceImportCurrentPack()
        XCTAssertFalse(store.accounts.isEmpty, "the held pack was forced in")
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
    }
}
