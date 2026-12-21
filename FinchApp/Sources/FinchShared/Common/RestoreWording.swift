import Foundation
import FinchCore

/// What the restore and import screens say, on iOS (`BackupsVC`, `ImportButton`,
/// `AboutSettingsVC`'s Force import) and macOS (`SettingsBackupsView`, `ImportButton`,
/// `SettingsTab`'s Force import). Kept here so both platforms say the same thing
/// and the strings are extracted from shared code, not macOS-only code.
enum RestoreWording {

    /// The restore confirmation. When the current file couldn't be opened there is
    /// nothing to back up from, so it must not promise a backup: the swap keeps a
    /// copy of the file instead (`UnopenedCopies`).
    static func confirmation(liveFileUnopened: Bool) -> String {
        liveFileUnopened
            ? String(localized: "This replaces all current data. Your current data couldn't be opened, so it can't be backed up the usual way. finch keeps a copy of the file instead.")
            : String(localized: "This replaces all current data. Your current data is backed up first, so you can restore it back.")
    }

    /// The backup history's footer, which makes the same promise.
    static func historyFooter(liveFileUnopened: Bool) -> String {
        liveFileUnopened
            ? String(localized: "Swipe right on a backup to restore it, left to delete it. Restoring replaces all current data. Your current data couldn't be opened, so finch keeps a copy of the file instead of backing it up.")
            : String(localized: "Swipe right on a backup to restore it, left to delete it. Restoring replaces all current data — your current data is backed up first.")
    }

    /// A failed restore or import. Every backup goes through the same upgrade before
    /// it is swapped in; when that is what fails, the upgrade code may be what's
    /// broken rather than the backup, and only an update helps. So it says to update,
    /// not to try another backup.
    ///
    /// When the copy of a file that couldn't be opened can't be made, the swap is
    /// refused (owner's decision, 2026-12-14) and nothing was replaced; it says so
    /// plainly rather than showing the file-system error.
    static func failure(_ error: Error) -> String {
        if case PackError.migrationFailed = error {
            return String(localized: "This version of finch can't open this backup. Update finch, then try again.")
        }
        if case PackError.checksumMismatch = error {
            return String(localized: "Checksum mismatch — file may be corrupted or tampered with.")
        }
        if error is UnopenedCopies.CopyFailed {
            return String(localized: "finch couldn't keep a copy of your current data, so nothing was replaced. Free up some space and try again.")
        }
        if let refused = error as? ImportRefused {
            return importRefusal(refused.refusal)
        }
        if let warning = error as? FinchStore.OverwriteWarning {
            return overwriteMessage(count: warning.count)
        }
        if error is FinchStore.NothingToForce {
            return String(localized: "This import is no longer available. Import the file again to try it.")
        }
        return i18nMessage(error)
    }

    // MARK: The overwrite warning (contract design §7.4)
    //
    // An import or restore that would lose changes the backup doesn't have asks first.
    // "N changes" has a separate sentence for one, since the catalog has no plural forms.

    /// The title of the question, and its button.
    static var overwriteTitle: String { String(localized: "Replace your ledger anyway?") }
    static var overwriteConfirm: String { String(localized: "Replace anyway") }

    /// What the import would lose: a count when it can be known, else that some may be lost.
    static func overwriteMessage(count: Int64?) -> String {
        switch count {
        case nil: return String(localized: "This ledger may have changes this backup doesn't have, and you'd lose them.")
        case 1?: return String(localized: "You'll lose 1 change made since this backup.")
        case let n?: return String(localized: "You'll lose \(Int(n)) changes made since this backup.")
        }
    }

    /// Force import's confirmation: the audit's warning, and the overwrite warning when the
    /// held pack would lose changes too, so one confirmation covers both (§7.5).
    static func forceImportMessage(overwrite: LedgerTimeline.Verdict?) -> String {
        let base = String(localized: "This replaces your live database with the audit-rejected pack and cannot be undone.")
        guard case .warn(let count)? = overwrite else { return base }
        return base + " " + overwriteMessage(count: count)
    }

    // MARK: The version checks (#892)

    /// Why the ledger on this device wasn't opened at launch (version-checks design
    /// §2.3). Each one says that nothing in it has changed (owner, 2026-12-15): finch
    /// only read it.
    static func launchRefusal(_ refusal: VersionProbe.Refusal) -> String {
        switch refusal {
        case .needsNewerApp:
            return String(localized: "This ledger was saved by a newer version of finch. Update finch to open it. Nothing in it has been changed.")
        case .predatesDoubleEntry:
            return String(localized: "This ledger is from an early version of finch that this version can't open. Restore a backup to carry on. Nothing in it has been changed.")
        case .unreadableVersion, .noLedger, .busy:
            // A live file is never `noLedger` (no file is a new ledger) and busy is
            // not a refusal (`bootstrap`); worded anyway, as the closest case.
            return String(localized: "finch can't tell which version this ledger needs, so it hasn't opened it. Update finch, or restore a backup. Nothing in it has been changed.")
        }
    }

    /// Why a backup, a file or a kept copy wasn't imported (design §2.4). The ledger
    /// on this device is as it was, and each one says so.
    static func importRefusal(_ refusal: VersionProbe.Refusal) -> String {
        switch refusal {
        case .needsNewerApp:
            return String(localized: "This backup was saved by a newer version of finch. Update finch to import it. Your ledger wasn't replaced, and nothing in it has been changed.")
        case .noLedger:
            return String(localized: "This file has no ledger in it. Your ledger wasn't replaced, and nothing in it has been changed.")
        case .busy:
            return String(localized: "finch is busy with this ledger. Try again in a moment. Your ledger wasn't replaced, and nothing in it has been changed.")
        case .predatesDoubleEntry:
            return String(localized: "This backup is from an early version of finch that this version can't import. Your ledger wasn't replaced, and nothing in it has been changed.")
        case .unreadableVersion:
            return String(localized: "finch can't tell which version this backup needs, so it hasn't imported it. Your ledger wasn't replaced, and nothing in it has been changed.")
        }
    }

    /// The title of the alert that shows `dataError`: "Update finch" while it is
    /// the launch refusal of a ledger a newer finch saved (owner, 2026-12-15),
    /// "Data problem" for everything else.
    /// `message` is the one being shown, when the caller has it; else `dataError`.
    @MainActor static func dataErrorTitle(_ store: FinchStore, message: String? = nil) -> String {
        if let refusal = store.liveFileRefusal, case .needsNewerApp = refusal,
           (message ?? store.dataError) == launchRefusal(refusal) {
            return String(localized: "Update finch")
        }
        if let hold = store.liveFileHold, (message ?? store.dataError) == olderVersionHeld(newProblems: hold.newProblems) {
            return String(localized: "Ledger not opened")
        }
        return String(localized: "Data problem")
    }

    // MARK: After an older version of finch opened the ledger (contract design §2.6.2)
    //
    // Open question 12, worded as the owner chose it (design §10). finch says "N problems"
    // with a separate sentence for one, since the catalog has no plural forms.

    /// Q12 (a) and (b): the one-time notice once finch has recovered the ledger.
    static func olderVersionChecked(problems: Int) -> String {
        switch problems {
        case 0: return String(localized: "An older version of finch opened this ledger. finch has checked it and found no problems.")
        case 1: return String(localized: "An older version of finch opened this ledger. finch found 1 problem: see Settings › About › Database.")
        default: return String(localized: "An older version of finch opened this ledger. finch found \(problems) problems: see Settings › About › Database.")
        }
    }

    /// Q12 (c): the ledger is held.
    static func olderVersionHeld(newProblems: Int) -> String {
        newProblems == 1
            ? String(localized: "An older version of finch changed this ledger, and finch found 1 new problem. Upgrade anyway (finch keeps a copy first), restore a backup, or export a copy to keep it.")
            : String(localized: "An older version of finch changed this ledger, and finch found \(newProblems) new problems. Upgrade anyway (finch keeps a copy first), restore a backup, or export a copy to keep it.")
    }

    /// An audit problem's title in the Settings list: its code, as the web names it, except
    /// the one kind that isn't about the books, which says what it is.
    static func auditProblemTitle(_ code: Audit.Code) -> String {
        code == .broughtBackTable ? String(localized: "Data an older finch left behind") : code.rawValue
    }

    /// The title over the one-time notice.
    static var olderVersionCheckedTitle: String { String(localized: "finch checked this ledger") }

    /// The button that upgrades a held ledger, keeping a copy first.
    static var upgradeAnyway: String { String(localized: "Upgrade anyway") }

    /// The Backups screens' row for the ledger this version refused, shown only then.
    static var exportRefusedRow: String { String(localized: "Export a copy") }

    static var exportRefusedFooter: String {
        String(localized: "This version of finch can't open the ledger on this device. Export a copy to keep it safe, or to open it in a newer version of finch.")
    }

    /// Database info: the newest ledger version this build reads, so you can tell
    /// which of your devices has the newest finch (design §2.5, open question 15).
    static var readsUpToLabel: String { String(localized: "Reads up to") }

    // MARK: The kept copies (#875)

    /// The Backups screens' section of the copies a restore kept of a file that
    /// couldn't be opened (`UnopenedCopies`), shown only when there is one.
    static var keptCopiesHeader: String { String(localized: "Kept copies") }

    static var keptCopiesFooter: String {
        String(localized: "finch couldn't open these files, so it kept a copy of each one a restore replaced. Export a copy to open it in a newer version of finch. Swipe right on a copy to restore it, left to export or delete it.")
    }

    /// A row: the date the copy was kept, already formatted.
    static func keptCopyRow(keptOn date: String) -> String {
        String(localized: "Couldn't be opened, kept on \(date)")
    }

    /// A copy of a ledger a newer finch saved: never removed to make room
    /// (design §2.3), so it says why it is there.
    static func keptCopyRow(_ copy: UnopenedCopies.Copy, keptOn date: String) -> String {
        copy.needsNewerApp
            ? String(localized: "Saved by a newer finch, kept on \(date)")
            : keptCopyRow(keptOn: date)
    }

    static func keptCopyRestoreTitle(keptOn date: String) -> String {
        String(localized: "Restore the copy kept on \(date)?")
    }

    static var keptCopyDeleteTitle: String { String(localized: "Delete this copy?") }

    static func keptCopyDeleteMessage(keptOn date: String) -> String {
        String(localized: "The copy kept on \(date) will be removed from this device. This can’t be undone.")
    }
}
