import XCTest
import FinchCore
@testable import FinchApp

/// Editing an account keeps its stored colour unless a swatch was pressed (#20):
/// the sheet never loaded the colour, so saving any other change wiped it.
@MainActor
final class AccountColorTests: XCTestCase {
    private let blue = "#1f3a5f"
    private let green = "#2e7d32"

    private func storeWithAccount(color: String) async throws -> (store: FinchStore, id: String) {
        let packURL = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "sample", withExtension: "finch", subdirectory: "Fixtures/roundtrip"))
        let store = FinchStore()
        try await store.loadPack(from: try Data(contentsOf: packURL), confirmOverwrite: true)
        let id = "color-\(UUID().uuidString.prefix(6))"
        try store.apply(.createAccount, Args([
            "id": .string(id), "ledgerId": .string(store.activeLedgerId), "name": .string("Cash"),
            "type": .string("cash"), "currency": .string(store.baseCurrency), "color": .string(color)]))
        return (store, id)
    }

    private func account(_ store: FinchStore, _ id: String) throws -> AccountRow {
        try XCTUnwrap(store.accounts.first { $0.id == id })
    }

    /// Open the sheet on the account, press `swatches`, and save a new name through the
    /// patch the sheet itself builds. Returns that patch.
    @discardableResult
    private func rename(_ store: FinchStore, _ id: String, pressing swatches: [String] = []) throws -> [String: JSONValue] {
        let sheet = AccountSheet(account: try account(store, id))
        var choice = sheet.color
        for hex in swatches { choice.tap(hex) }
        let patch = sheet.editPatch(name: "Wallet", color: choice)
        try store.apply(.updateAccount, Args(["id": .string(id), "patch": .object(patch)]))
        return patch
    }

    func test_theSheetShowsTheStoredColourAsSelected() async throws {
        let (store, id) = try await storeWithAccount(color: blue)
        XCTAssertEqual(AccountSheet(account: try account(store, id)).color.selected, blue)
        XCTAssertNil(AccountSheet().color.selected, "a new account starts with none")
    }

    func test_renamingAnAccountSendsNoColourAndKeepsIt() async throws {
        let (store, id) = try await storeWithAccount(color: blue)
        let patch = try rename(store, id)
        XCTAssertFalse(patch.keys.contains("color"))
        XCTAssertEqual(try account(store, id).name, "Wallet")
        XCTAssertEqual(try account(store, id).color, blue)
    }

    func test_pressingTheSelectedSwatchClearsTheColour() async throws {
        let (store, id) = try await storeWithAccount(color: blue)
        let patch = try rename(store, id, pressing: [blue])
        XCTAssertEqual(patch["color"], .null)
        XCTAssertNil(try account(store, id).color)
    }

    func test_pressingAnotherSwatchChangesTheColour() async throws {
        let (store, id) = try await storeWithAccount(color: blue)
        try rename(store, id, pressing: [green])
        XCTAssertEqual(try account(store, id).color, green)
    }

    /// A colour with no swatch of its own is left alone too.
    func test_aColourOutsideThePaletteIsKept() async throws {
        let (store, id) = try await storeWithAccount(color: "#123456")
        try rename(store, id)
        XCTAssertEqual(try account(store, id).color, "#123456")
    }
}
