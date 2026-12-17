import Foundation
import GRDB

/// One contract step (plans/2026-12-15-contract-and-versions-design.md §5.1), as generated
/// from `contract/steps/<version>/` into `ContractSteps.all`.
public struct ContractStep: Equatable, Sendable {
    public enum Body: Equatable, Sendable {
        /// `up.sql`, run as one multi-statement string.
        case sql(String)
        /// Two implementations under one version; the Swift half is in `ContractPairedSteps.registry`.
        case paired
    }

    public let version: String
    public let minReaderVersion: String
    public let foreignKeysOff: Bool
    public let legacyAlterTable: Bool
    public let summary: String
    /// The §6.6 counts this step may change (`ContractShape.countKeys`); every other count
    /// must be the same after it as before (§5.1.1). step.json's `changes_counts`.
    public let changesCounts: [String]
    public let body: Body

    public init(version: String, minReaderVersion: String, foreignKeysOff: Bool, legacyAlterTable: Bool,
                summary: String, changesCounts: [String] = [], body: Body) {
        self.version = version
        self.minReaderVersion = minReaderVersion
        self.foreignKeysOff = foreignKeysOff
        self.legacyAlterTable = legacyAlterTable
        self.summary = summary
        self.changesCounts = changesCounts
        self.body = body
    }
}

/// The steps of the contract; `all` is generated (`Schema+Generated.swift`).
public enum ContractSteps {}

/// A paired step's Swift half (§5.3): everything clock- or chance-dependent comes in.
public typealias ContractPairedStep = (_ db: Database, _ now: String, _ instanceId: String) throws -> Void

/// The Swift halves of the paired contract steps, by version; each TypeScript half registers
/// in `frontend/lib/db/contract-steps/index.ts`.
public enum ContractPairedSteps {
    public static let registry: [String: ContractPairedStep] = [
        Step20261216T000000Z.version: Step20261216T000000Z.run,
        Step20261217T000000Z.version: Step20261217T000000Z.run,
    ]
}

/// A contract step that failed. The ledger stays at its last completed step.
public struct ContractStepError: LocalizedError, Equatable, CustomStringConvertible {
    public let version: String
    public let sqliteCode: Int32?
    public let detail: String
    public var description: String { "Contract step \(version) failed: \(detail)" }
    /// What the "couldn't upgrade" message shows: the step's version and what failed (§5.4).
    public var errorDescription: String? { description }
}

/// The contract runner (§5.4), the same algorithm as the web's `contract-runner.ts`.
///
/// It applies every step above the ledger's `contract_version`, each in its own
/// transaction, and stamps the three version columns as the step's last statement (S1).
/// It runs **entirely inside `writeWithoutTransaction`**: `write` wraps its closure in a
/// transaction, where `PRAGMA foreign_keys` is a no-op.
/// - Pragma needs are declared by the step. `foreign_keys` goes OFF before BEGIN, and both
///   pragmas are put back to their prior values, not forced to a default.
/// - No error is swallowed: a failed step rolls back and throws a `ContractStepError`.
/// - Only NEW foreign-key breakage fails a step that turns foreign keys off.
public enum ContractRunner {
    public static let stampSQL = """
        UPDATE db_metadata
           SET contract_version   = MAX(COALESCE(contract_version, ''), ?),
               schema_version     = MAX(COALESCE(schema_version, ''), ?),
               min_reader_version = MAX(COALESCE(min_reader_version, ''), ?),
               app_version = ?, updated_at = ?
         WHERE id = 1
        """

    /// The ledger's `contract_version`: "" when the column, the table or the row is absent.
    public static func contractVersion(_ db: Database) throws -> String {
        let cols = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('db_metadata')")
        guard cols.contains("contract_version") else { return "" }
        return try String.fetchOne(db, sql: "SELECT contract_version FROM db_metadata WHERE id = 1") ?? ""
    }

    /// Apply every step above the ledger's contract_version (and at or below `upTo`, when
    /// given), in version order. Returns the versions applied.
    @discardableResult
    public static func run(on writer: some DatabaseWriter, steps: [ContractStep] = ContractSteps.all,
                           now: String, instanceId: String, appVersion: String = FinchCore.version,
                           paired: [String: ContractPairedStep] = ContractPairedSteps.registry,
                           upTo: String? = nil) throws -> [String] {
        try writer.writeWithoutTransaction { db in
            try run(db, steps: steps, now: now, instanceId: instanceId, appVersion: appVersion,
                    paired: paired, upTo: upTo)
        }
    }

    /// The same, on a connection the caller holds outside any transaction.
    @discardableResult
    public static func run(_ db: Database, steps: [ContractStep], now: String, instanceId: String,
                           appVersion: String, paired: [String: ContractPairedStep],
                           upTo: String? = nil) throws -> [String] {
        let current = try contractVersion(db)
        let due = steps
            .filter { $0.version > current && (upTo == nil || $0.version <= upTo!) }
            .sorted { $0.version < $1.version }
        var applied: [String] = []
        for step in due {
            try runOne(db, step, now: now, instanceId: instanceId, appVersion: appVersion, paired: paired)
            applied.append(step.version)
        }
        return applied
    }

    private static func pragmaOn(_ db: Database, _ name: String) throws -> Bool {
        (try Int.fetchOne(db, sql: "PRAGMA \(name)") ?? 0) != 0
    }

    private static func runOne(_ db: Database, _ step: ContractStep, now: String, instanceId: String,
                               appVersion: String, paired: [String: ContractPairedStep]) throws {
        let priorFK = try pragmaOn(db, "foreign_keys")
        let priorLegacy = try pragmaOn(db, "legacy_alter_table")
        defer {
            // Put back what was there; a failure here can't be reported over the step's own.
            try? db.execute(sql: "PRAGMA legacy_alter_table = \(priorLegacy ? "ON" : "OFF")")
            try? db.execute(sql: "PRAGMA foreign_keys = \(priorFK ? "ON" : "OFF")")
        }
        if step.foreignKeysOff {
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            if try pragmaOn(db, "foreign_keys") {
                throw ContractStepError(version: step.version, sqliteCode: nil,
                                        detail: "foreign_keys is still ON: a transaction was already open")
            }
        }
        let brokenBefore = step.foreignKeysOff ? try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count : 0
        do {
            try db.inTransaction(.immediate) {
                if step.legacyAlterTable { try db.execute(sql: "PRAGMA legacy_alter_table = ON") }
                switch step.body {
                case .sql(let sql):
                    try db.execute(sql: sql)
                case .paired:
                    guard let impl = paired[step.version] else {
                        throw ContractStepError(version: step.version, sqliteCode: nil,
                                                detail: "no Swift implementation is registered for this paired step")
                    }
                    try impl(db, now, instanceId)
                }
                if step.foreignKeysOff {
                    let broken = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
                    if broken > brokenBefore {
                        throw ContractStepError(version: step.version, sqliteCode: nil,
                                                detail: "broke \(broken - brokenBefore) foreign key reference(s)")
                    }
                }
                try db.execute(sql: stampSQL, arguments: [step.version, step.version, step.minReaderVersion,
                                                          appVersion, now])
                return .commit
            }
        } catch let e as ContractStepError {
            throw e
        } catch let e as DatabaseError {
            throw ContractStepError(version: step.version, sqliteCode: e.extendedResultCode.rawValue,
                                    detail: e.message ?? "\(e)")
        } catch {
            throw ContractStepError(version: step.version, sqliteCode: nil, detail: "\(error)")
        }
    }
}
