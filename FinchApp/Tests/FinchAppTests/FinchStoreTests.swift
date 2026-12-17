import XCTest
@testable import FinchApp
import FinchCore

/// DESIGN §4 — the import pipeline. Both packs are web-built, by the web's
/// `buildPack` in `frontend/scripts/export-fixtures.ts` (`sample.finch` has
/// been since #565; it was briefly built from SimulatorDemoSeed before that):
/// `sample.finch` is a CLEAN pack, so these tests prove a web-exported pack
/// imports; `dirty.finch` holds one unbalanced entry, so they prove one still
/// hits the audit gate. Regenerate both with
/// `cd frontend && bun scripts/export-fixtures.ts`; CI fails when the committed
/// copies don't match a fresh export.
final class FinchStoreTests: XCTestCase {
    /// Resources are bundled via a folder reference (preserves the
    /// `Fixtures/roundtrip/` hierarchy); reach them through the test bundle.
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
    }

    @MainActor
    func test_loadPackProjectsAndPersists() async throws {
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: fixture("sample")), confirmOverwrite: true)

        // Projected state is populated...
        XCTAssertFalse(store.txns.isEmpty)
        XCTAssertFalse(store.accounts.isEmpty)
        // ...and the DB was swapped into Application Support (persists).
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.liveDBURL.path))
    }

    @MainActor
    func test_loadPackThrowsAuditFailedOnDirtyPack() async throws {
        let store = FinchStore()
        do {
            try await store.loadPack(from: try Data(contentsOf: fixture("dirty")), confirmOverwrite: true)
            XCTFail("expected auditFailed")
        } catch PackError.auditFailed(let problems) {
            XCTAssertFalse(problems.isEmpty)
        }
    }
}
