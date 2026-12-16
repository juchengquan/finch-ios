// FinchCore/FinchCore.swift — the public API. Phase 1.0 ships the read-only
// surface (schema load, projection, audit, pack); Phases 1.5+ extend it.
import Foundation
import GRDB

public enum FinchCore {
    /// The version of the iOS port. Mirrors the web's `app_version` in the
    /// pack manifest (`db_metadata.app_version`).
    public static let version: String = "1.0.0"

    /// The `.finch` pack format this build writes, shown in Settings › About. Every ledger
    /// it opens is at least at the baseline upgrade, whose floor is above FROZEN_VERSION, so
    /// every pack it writes is "2", which builds from before the version checks refuse
    /// (contract design §1.6). It reads "1" and "2" (`Pack.formatVersions`).
    public static let packFormatVersion: String = "2"
}
