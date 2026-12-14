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
        if error is UnopenedCopies.CopyFailed {
            return String(localized: "finch couldn't keep a copy of your current data, so nothing was replaced. Free up some space and try again.")
        }
        return i18nMessage(error)
    }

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

    static func keptCopyRestoreTitle(keptOn date: String) -> String {
        String(localized: "Restore the copy kept on \(date)?")
    }

    static var keptCopyDeleteTitle: String { String(localized: "Delete this copy?") }

    static func keptCopyDeleteMessage(keptOn date: String) -> String {
        String(localized: "The copy kept on \(date) will be removed from this device. This can’t be undone.")
    }
}
