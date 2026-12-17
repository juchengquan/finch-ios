import Foundation
import GRDB

/// The write chokepoint dispatcher — the iOS port's mirror of the web's
/// `lib/db/mutate.ts::applyMutation`. Each per-domain module (Tasks 3–15)
/// exposes a `handlers` map of `[ActionName: Handler]`; `registry` merges them
/// into one `ALL`-equivalent, and `apply` routes `(action, args)` to the right
/// handler inside a single write transaction. Unknown/unported actions throw a
/// translatable `I18nError`.
public enum Apply {
    /// A per-domain mutation handler: mutate the DB given the action's args.
    /// Synchronous — GRDB's `write` closure runs on the DB queue.
    public typealias Handler = (Database, Args) throws -> Void

    /// The merged handler registry. Per-domain `handlers` maps are folded in
    /// here as each domain lands (mirrors `mutate.ts`'s spread into `ALL`).
    /// Built once (was a computed `var` that rebuilt the whole map on every
    /// write — e.g. each step of a confirm-all loop).
    static let registry: [ActionName: Handler] = {
        var all: [ActionName: Handler] = [:]
        // Domains fold in their handlers as they are ported (Tasks 3–15):
        all.merge(Transactions.handlers) { _, new in new }
        all.merge(SaveTransaction.handlers) { _, new in new }
        all.merge(Counterparties.handlers) { _, new in new }
        all.merge(Tags.handlers) { _, new in new }
        all.merge(AccountGroups.handlers) { _, new in new }
        all.merge(BudgetGroups.handlers) { _, new in new }
        all.merge(Categories.handlers) { _, new in new }
        all.merge(Holdings.handlers) { _, new in new }
        all.merge(AppDomain.handlers) { _, new in new }
        all.merge(Accounts.handlers) { _, new in new }
        all.merge(Transfers.handlers) { _, new in new }
        all.merge(Interledger.handlers) { _, new in new }
        all.merge(Ledgers.handlers) { _, new in new }
        all.merge(Budgets.handlers) { _, new in new }
        all.merge(Scheduled.handlers) { _, new in new }
        all.merge(Rules.handlers) { _, new in new }
        all.merge(TransactionUndo.handlers) { _, new in new }
        return all
    }()

    /// Who asked for an action (plans/2026-12-15-contract-and-versions-design.md §7.2): the
    /// user, or the app on its own. Marked at the call site, never by action name: the manual
    /// rate sheet and the rate updater both send `setExchangeRate`. A user action whose
    /// handler changed rows adds one to the ledger's `change_count`, which the overwrite
    /// warning reads; an ambient one never does. The default is the user: a forgotten
    /// marking gives a needless warning, never a missed one.
    public enum Origin: Sendable { case user, ambient }

    /// Run `handler` and, for the user, count it when it changed rows: `totalChangesCount`
    /// read immediately before and after the handler alone. An UPDATE that writes the same
    /// values, or a trigger's row, can only overcount.
    static func counting<T>(_ db: Database, _ origin: Origin, _ handler: () throws -> T) throws -> T {
        let before = db.totalChangesCount
        let out = try handler()
        if origin == .user && db.totalChangesCount > before { try LedgerTimeline.noteUserChange(db) }
        return out
    }

    /// Apply a single action to the database. Mirrors the web's
    /// `applyMutation(exec, action, args, { origin })`.
    public static func apply(dbQueue: DatabaseQueue, action: String, args: Args, origin: Origin = .user) throws {
        _ = try applyReturningId(dbQueue: dbQueue, action: action, args: args, origin: origin)
    }

    /// Like `apply`, but returns the new entry id for `addTransaction` (nil for
    /// every other action) so callers can attach a receipt to the fresh entry.
    public static func applyReturningId(dbQueue: DatabaseQueue, action: String, args: Args,
                                        origin: Origin = .user) throws -> String? {
        guard let name = ActionName(rawValue: action) else {
            throw I18nError("error.unknownAction", ["action": action], "Unknown action \"\(action)\"")
        }
        guard let handler = registry[name] else {
            throw I18nError("error.notImplemented", ["action": action],
                            "Action \"\(action)\" is not implemented on iOS yet")
        }
        return try dbQueue.write { db in
            try counting(db, origin) {
                if name == .addTransaction {
                    return try Transactions.addTransactionReturningId(db, args)
                }
                // Same reason as above: the Add sheet needs the new entry id to attach
                // a receipt. Without this the switch returns nil and the receipt is
                // silently dropped — the very failure this special case exists for.
                if name == .saveTransaction {
                    return try SaveTransaction.run(db, args)
                }
                try handler(db, args)
                return nil
            }
        }
    }

    /// Like `apply`, but returns how many rows the action CREATED. Only the
    /// native-first copy actions and `autoPostDueScheduled` report a real count —
    /// they dedup against the target, so "it worked" hides whether anything
    /// actually landed. Every other
    /// action returns 0; callers that care about a count only ever use these.
    public static func applyReturningCount(dbQueue: DatabaseQueue, action: String, args: Args,
                                           origin: Origin = .user) throws -> Int {
        guard let name = ActionName(rawValue: action) else {
            throw I18nError("error.unknownAction", ["action": action], "Unknown action \"\(action)\"")
        }
        guard let handler = registry[name] else {
            throw I18nError("error.notImplemented", ["action": action],
                            "Action \"\(action)\" is not implemented on iOS yet")
        }
        return try dbQueue.write { db in
            try counting(db, origin) {
                switch name {
                case .copyCategories: return try Categories.copyCategoriesReturningCount(db, args)
                case .copyTags:       return try Tags.copyTagsReturningCount(db, args)
                case .autoPostDueScheduled: return try Scheduled.autoPostDueReturningCount(db, args)
                default:
                    try handler(db, args)
                    return 0
                }
            }
        }
    }

    /// `autoPostDueScheduled` with its whole result: what it posted, and each
    /// occurrence it refused and why, for the app to tell the user. Native-only,
    /// like the action. Always ambient (§7.2): any device would post the same
    /// occurrences, so they are never counted as the user's changes.
    public static func applyAutoPostDue(dbQueue: DatabaseQueue, args: Args) throws -> AutoPostRun {
        try dbQueue.write { db in try Scheduled.autoPostDueRun(db, args) }
    }
}
