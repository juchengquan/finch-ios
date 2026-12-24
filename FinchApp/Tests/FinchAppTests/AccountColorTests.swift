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

    /// Save as the sheet does: a new name, plus whatever the swatches say.
    private func rename(_ store: FinchStore, _ id: String, _ choice: AccountColorChoice) throws {
        var patch: [String: JSONValue] = ["name": .string("Wallet")]
        patch.merge(choice.patch) { $1 }
        try store.apply(.updateAccount, Args(["id": .string(id), "patch": .object(patch)]))
    }

    func test_renamingAnAccountKeepsItsColour() async throws {
        let (store, id) = try await storeWithAccount(color: blue)
        let choice = AccountColorChoice(stored: try account(store, id).color)
        XCTAssertEqual(choice.selected, blue, "the sheet shows the stored colour as selected")

        try rename(store, id, choice)

        XCTAssertEqual(try account(store, id).name, "Wallet")
        XCTAssertEqual(try account(store, id).color, blue)
    }

    func test_pressingTheSelectedSwatchClearsTheColour() async throws {
        let (store, id) = try await storeWithAccount(color: blue)
        var choice = AccountColorChoice(stored: try account(store, id).color)
        choice.tap(blue)

        try rename(store, id, choice)

        XCTAssertNil(try account(store, id).color)
    }

    func test_pressingAnotherSwatchChangesTheColour() async throws {
        let (store, id) = try await storeWithAccount(color: blue)
        var choice = AccountColorChoice(stored: try account(store, id).color)
        choice.tap(green)

        try rename(store, id, choice)

        XCTAssertEqual(try account(store, id).color, green)
    }

    /// A colour with no swatch of its own (set on the web) is left alone too.
    func test_aColourOutsideThePaletteIsKept() async throws {
        let (store, id) = try await storeWithAccount(color: "#123456")
        try rename(store, id, AccountColorChoice(stored: try account(store, id).color))
        XCTAssertEqual(try account(store, id).color, "#123456")
    }
}
