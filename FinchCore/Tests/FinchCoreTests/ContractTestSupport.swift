import Foundation
import GRDB
@testable import FinchCore

/// The repo's `contract/` folder, read through `#filePath` (design §8.1): SwiftPM can't take
/// resources from outside the package root. The test file sits at
/// FinchCore/Tests/FinchCoreTests/, four levels below the repository root.
enum ContractFixtures {
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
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

extension DatabaseQueue {
    /// Make a ledger `runAll` created stand in for one from before the contract: no
    /// `contract_version` or floor, `schema_version` at FROZEN_VERSION. `runAll` then runs
    /// the frozen GRDB list on it (whatever `grdb_migrations` lacks), and the contract steps.
    func makePreContract() throws {
        // A file this build made carries objects later steps add (a changed
        // trigger, a new index). Re-converge it to the baseline first: that is
        // the shape a file from before the contract really has, and the
        // baseline upgrade must be able to reach the baseline from it.
        if let baseline = Schema.baselineVersion {
            _ = try LoweredRecovery.reconverge(self, to: baseline)
        }
        try write {
            try $0.execute(sql: "UPDATE db_metadata SET contract_version = NULL, min_reader_version = NULL, schema_version = ?",
                           arguments: [Schema.frozenVersion])
        }
    }
}
