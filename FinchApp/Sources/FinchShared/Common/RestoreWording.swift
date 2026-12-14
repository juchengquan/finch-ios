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
}
