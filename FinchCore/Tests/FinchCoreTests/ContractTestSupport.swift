import Foundation

/// The repo's `contract/` folder, read through `#filePath` (design §8.1): SwiftPM can't take
/// resources from outside the package root.
enum ContractFixtures {
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let contract = repo.appendingPathComponent("contract")
    static let eras = contract.appendingPathComponent("fixtures/eras")

    static func json(_ relative: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: contract.appendingPathComponent(relative)),
                                         options: [.fragmentsAllowed])
    }

    static func text(_ relative: String) throws -> String {
        try String(contentsOf: contract.appendingPathComponent(relative), encoding: .utf8)
    }
}
