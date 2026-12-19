# The `.finch` pack format

The normative description of finch's backup and transfer file, shared by both
apps (plans/2026-12-15-contract-and-versions-design.md §8.1). It moved here from
`plans/ios-macos/IOS_MACOS_WIRE_FORMAT.md` §4 when the contract folder was
created; the section numbers are kept (§4.1–§4.7), so a reference to "wire
format §4.2" still finds its section here. Line references are to the code as
the section was last written.

The version rules a reader applies to a pack (format `"2"`, the manifest's
optional `schema_version` and `min_reader_version`, and the database's own
columns winning over them) are in the contract design, §1.1, §1.5 and §1.6.

The export/import container (per `frontend/lib/db/core/pack.ts`).
A `.finch` pack is a ZIP containing a SQLite DB + attachment files
+ a manifest. Readers accept **format versions 1 and 2** (the layout is the
same; `"2"` exists to be refused by builds that can't check a ledger's floor,
design §1.6), and a writer picks between them by the rules of design §1.6.
The iOS app's
`PackCodec` Swift module reads/writes packs using the same format.

### §4.1 — Top-level layout

The pack is a ZIP file with these entries, in this order:

| # | Entry path | Content | Compression |
|---|---|---|---|
| 1 | `finch.sqlite3` | SQLite database (snapshot of live DB) | DEFLATE |
| 2 | `attachments/<tx_id>/<att_id>.<ext>` | Receipt file (JPEG/PDF) | STORE (no compression) |
| 3 | `manifest.json` | Pack metadata + per-file integrity hashes | DEFLATE |

(`pack.ts:104, 119, 146-148`)

- **Order matters** — the manifest is written LAST because it
  contains hashes of the other entries. (JSZip writes entries in
  insertion order, so the on-disk ZIP order matches the table above.)
- **Attachment path convention** — every attachment entry MUST live
  under the `attachments/` prefix (`pack.ts:28`; validated at
  parse time, line 224).
- **Path-traversal guard** — `rel_path` MUST NOT contain `..`
  segments (line 227) and MUST resolve to a path under `destDir`
  (line 291).
- **Optional database sidecars** — a pack MAY also carry
  `finch.sqlite3-wal`, `finch.sqlite3-shm` and/or `finch.sqlite3-journal`
  (DEFLATE), right
  after `finch.sqlite3` and before any attachment. Only iOS/macOS
  writes them, and only when exporting a **kept copy** of a database
  the app couldn't open (#875): when SQLite can open that copy, its
  `-wal` is folded into the database first and the pack has no
  sidecars. They appear only when SQLite can't open the copy, or the
  fold can't finish (the checkpoint fails or reports busy).
  They are the copy's own SQLite files, stored under the database's
  name so an unzipped pack is a folder SQLite reads as one database.
  They are **not listed in the manifest** and have no hash there. A
  reader MAY ignore them, and both readers do: `parsePack`/`extractPack`
  (web) and `Pack.parse`/`Pack.extract` (iOS) never read or extract
  them. No other suffix is allowed (`Pack.dbSidecarSuffixes`).
- **A kept copy's receipts** — a kept-copy export (#875) carries the
  receipts kept with that copy (#878) as ordinary attachment entries
  (row 2), listed in the manifest like any others (§4.2). iOS keeps
  them in a folder beside the copy, laid out as `attachments/` is,
  and lists them from that folder, never from the copy's database,
  which may not open: each `rel_path` is `attachments/` plus the
  file's path in the folder (the path it had live), and each `id` is
  the file name without its extension (the attachment id in
  `<att_id>.<ext>`). Only regular files are packed: hidden files
  and folders, symbolic links, and anything else that isn't a plain
  file are skipped, and so is any name containing `..`, which every
  reader refuses as a `rel_path` (§4.4) and which would make the whole
  pack unreadable. Readers
  never match an item's `id` to an `entry_attachments` row (both use
  it only to name an attachment in an error), so a pack whose ids
  come from file names reads and imports like any other
  (`frontend/lib/db/kept-copy-pack.test.ts`).

### §4.2 — The manifest schema

```typescript
// frontend/lib/db/core/pack.ts:33
export interface ManifestAttachment {
  id: string;
  /** Entry path inside the zip; mirrored on disk under dbDir on extract.
   *  Always forward-slashed (`path.posix`) for cross-platform interop. */
  rel_path: string;
  byte_size: number;
  sha256: string;
}

export interface PackManifest {
  pack_format_version: string;       // '1' or '2' (PACK_FORMAT_VERSIONS)
  app_name: string;                   // 'finch' (line 126)
  app_version: string;                // input.meta.appVersion
  schema_version?: string;            // input.meta.schemaVersion; optional to a reader
  min_reader_version?: string;        // input.meta.minReaderVersion; omitted when none
  exported_at: string;                // ISO 8601, e.g. '2026-06-12T18:42:00Z'
  exported_from?: {
    device: 'web' | 'ios' | 'macos';
    device_id?: string;
    device_name?: string;
  };
  db: {
    filename: string;                 // 'finch.sqlite3' (PACK_DB_FILENAME, line 22)
    byte_size: number;
    sha256: string;                   // hex (lowercase), SHA-256 of the DB bytes
    row_counts: Record<string, number>;  // { 'accounts': N, 'entries': M, ... }
  };
  attachments: {
    count: number;
    total_bytes: number;
    items: ManifestAttachment[];      // sorted by rel_path (line 108-110)
  };
}
```

**Field rules**:

- `pack_format_version` — string, `'1'` or `'2'`. Both have the same
  layout. A writer uses `'2'` when the exported database's floor is
  above `FROZEN_VERSION` (`2026-10-19T00:00:00Z`), and for every
  database the probe doesn't admit (one that needs a newer finch,
  predates double-entry, has a malformed version, or can't be read
  even after the recovery open), so that builds that can't check a
  floor refuse it; otherwise `'1'`
  (plans/2026-12-15-contract-and-versions-design.md §1.6). Builds from
  before the version checks read only `'1'`. The receiver refuses any
  version it doesn't understand (`PACK_FORMAT_VERSIONS`,
  `Pack.formatVersions`).
- `app_name` — string. MUST be `'finch'`; the receiver refuses
  anything else (line 208-210).
- `app_version` — string. The web sets this from
  `package.json`'s `version`. The iOS port sets it from
  `Bundle.main.infoDictionary["CFBundleShortVersionString"]`.
- `schema_version` — string, optional to a reader. Copied from the
  exported database: its `db_metadata.contract_version` when it has
  one, otherwise its `db_metadata.schema_version`, never the
  exporter's own constant (design §3.1, S6). For a database the exporter couldn't
  open (an iOS/macOS kept-copy export, §4.1; or, on the web, the as-is
  export of a ledger it refused and the `finch-<stamp>.kept.finch.bak`
  copy it keeps before replacing one, design §2.3), it is `"unknown"`: the
  exporter never upgraded the database, so it can't vouch for its
  version. Readers take the version from the database itself
  (`db_metadata.schema_version`, after the import's own upgrade) and
  never from this field. **iOS/macOS** read it **before any upgrade**:
  the version check runs on the unpacked database before
  `Migrations.runAll` and refuses one this build can't read (design
  §1.5, §2.2). The iOS/macOS **Export a copy** of a live database the
  version check refused (design §2.3) is an as-is export too, and
  every iOS/macOS as-is pack's `pack_format_version` is the one the
  database inside calls for, by the rule above, or `'2'` when it can't
  be read at all.
- `min_reader_version` — string, optional. Copied from the exported
  database's `db_metadata.min_reader_version`; omitted when it has
  none, and for an as-is export. The database is authoritative: this
  copy only allows an early refusal, the stricter of the two wins, and
  a value that isn't a `YYYY-MM-DDTHH:MM:SSZ` version (or is
  `"unknown"`) makes no claim (design §1.1, §1.5).
- `exported_at` — ISO 8601 with timezone (e.g., `'2026-06-12T18:42:00Z'`).
  The iOS port uses `ISO8601DateFormatter` with
  `.withInternetDateTime` options.
- `exported_from.device` — enum: `'web' | 'ios' | 'macos'`. The
  iOS port always sets `'ios'` (or `'macos'` on Mac).
- `db.sha256` — 64-character lowercase hex (SHA-256 of the DB
  bytes, computed before compression; line 100-101).
- `db.byte_size` — the **uncompressed** byte size of the DB
  (matches the size in the manifest and the size post-decompression
  in the receiver; lines 133, 265-269).
- `db.row_counts` — `Record<string, number>` (e.g.,
  `{'accounts': 4, 'entries': 1842, 'postings': 3700, ...}`). It is
  `{}` for a database the exporter couldn't open (see
  `schema_version`). It is informational: no reader checks it.
- `attachments.sha256` — 64-character lowercase hex per file
  (line 230 validates `length === 64`).
- `attachments.items` — sorted by `rel_path` (line 108-110) so
  the manifest is byte-deterministic. In a kept-copy export, each
  item's `id` comes from its file name, not a database row (§4.1);
  the web's as-is exports list its receipts folder the same way.

### §4.3 — Build pipeline

```typescript
// frontend/lib/db/core/pack.ts:99
export async function buildPack(input: BuildPackInput): Promise<BuiltPack> {
  const zip = new JSZip();
  const dbSha = sha256Hex(input.dbBytes);

  // DB: DEFLATE-compressed
  zip.file(PACK_DB_FILENAME, input.dbBytes, { compression: 'DEFLATE' });

  // Attachments: STORE (already compressed), sorted by rel_path
  const sorted = [...input.attachmentFiles].sort((a, b) =>
    a.relPath.localeCompare(b.relPath),
  );
  const items: ManifestAttachment[] = [];
  let totalBytes = 0;
  for (const att of sorted) {
    if (!att.relPath.startsWith(PACK_ATTACHMENTS_PREFIX)) {
      throw new Error(`Attachment relPath outside ${PACK_ATTACHMENTS_PREFIX}: ${att.relPath}`);
    }
    const bytes = new Uint8Array(await readFile(att.absPath));
    const sha = sha256Hex(bytes);
    zip.file(att.relPath, bytes, { compression: 'STORE' });
    items.push({ id: att.id, rel_path: att.relPath, byte_size: bytes.length, sha256: sha });
    totalBytes += bytes.length;
  }

  const manifest: PackManifest = { ... };

  // Manifest LAST in zip order
  zip.file(PACK_MANIFEST_FILENAME, JSON.stringify(manifest, null, 2), {
    compression: 'DEFLATE',
  });

  const bytes = await zip.generateAsync({
    type: 'uint8array',
    compression: 'DEFLATE',
    compressionOptions: { level: 6 },
  });

  return { bytes, manifest };
}
```

(`pack.ts:99-157`)

**iOS port notes** (Swift implementation):

1. **DB snapshot via `VACUUM INTO`** — the web uses SQLite's
   `VACUUM INTO` to get a clean snapshot of the live DB (per
   `lib/db/core/server.ts`). GRDB.swift doesn't have a direct
   `vacuum(into:)` API; the iOS port uses one of:
   - **(a)** `sqlite3` C API: `sqlite3_exec(db, "VACUUM INTO '/path/to/finch.sqlite3'", ...)`.
   - **(b)** `DatabasePool.writeWithoutTransaction { db in
     try db.execute(sql: "VACUUM INTO ?", arguments: [path]) }` —
     GRDB's `execute(sql:)` doesn't support `VACUUM INTO` because
     it's a statement that produces a file (not rows), so this
     won't work.
   - **(c)** `FileManager.copyItem` after `PRAGMA wal_checkpoint(TRUNCATE)` —
     simpler than (a) but produces a non-`VACUUM`-ed copy (still
     works because the schema is the same; just bigger).

   The iOS port uses **(a)** for parity with the web (the cleanest
   snapshot). The Swift code:

   ```swift
   // ios/FinchCore/Storage/PackCodec.swift
   import SQLite3

   func vacuumSnapshot(at dbPath: String, to snapshotPath: String) throws {
       var db: OpaquePointer?
       guard sqlite3_open(dbPath, &db) == SQLITE_OK else { throw ... }
       defer { sqlite3_close(db) }
       let sql = "VACUUM INTO '\(snapshotPath)'"
       guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
           throw ...  // capture sqlite3_errmsg(db)
       }
   }
   ```

2. **ZIP via `ZIPFoundation`** — the iOS port uses
   [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) (a
   pure-Swift ZIP library) for archive read/write. The
   `compression(.deflate)` and `compression(.none)` options map
   to the web's `DEFLATE` and `STORE`.

3. **sha256 via `CryptoKit`** — the iOS port uses
   `import CryptoKit` and `SHA256.hash(data:)`. The hex encoding
   is lowercase: `hash.map { String(format: "%02x", $0) }.joined()`.

4. **DB filename: `finch.sqlite3`** — `PACK_DB_FILENAME` constant
   (`pack.ts:22`). The iOS port mirrors this.

5. **DB byte_size** is the **uncompressed** size (the manifest
   reports the size before compression; line 133-134). The iOS
   port computes `Data` length after `vacuumSnapshot` (before
   ZIP compression).

### §4.4 — Parse pipeline

```typescript
// frontend/lib/db/core/pack.ts:179
export async function parsePack(zipBytes: Uint8Array): Promise<ParsedPack> {
  let zip: JSZip;
  try {
    zip = await JSZip.loadAsync(zipBytes);
  } catch (err) {
    throw new PackError(`Not a valid zip: ${(err as Error).message}`);
  }

  const manifestEntry = zip.file(PACK_MANIFEST_FILENAME);
  if (!manifestEntry) throw new PackError('Missing manifest.json');
  let manifest: PackManifest;
  try {
    const text = await manifestEntry.async('string');
    manifest = JSON.parse(text) as PackManifest;
  } catch (err) {
    throw new PackError(`manifest.json is not valid JSON: ${(err as Error).message}`);
  }

  // Schema sanity checks
  if (typeof manifest.pack_format_version !== 'string') {
    throw new PackError('manifest.pack_format_version missing');
  }
  if (!PACK_FORMAT_VERSIONS.includes(manifest.pack_format_version)) {
    throw new PackError(
      `Unsupported pack format version ${manifest.pack_format_version} ` +
        `(this app understands ${PACK_FORMAT_VERSIONS.join(', ')})`,
    );
  }
  if (manifest.app_name !== 'finch') {
    throw new PackError(`Not a Finch pack (app_name=${manifest.app_name})`);
  }
  if (!manifest.db || typeof manifest.db.sha256 !== 'string') {
    throw new PackError('manifest.db.sha256 missing');
  }
  if (!manifest.attachments || !Array.isArray(manifest.attachments.items)) {
    throw new PackError('manifest.attachments.items missing');
  }
  if (!zip.file(PACK_DB_FILENAME)) {
    throw new PackError(`Pack missing ${PACK_DB_FILENAME}`);
  }

  // Path-traversal guard
  for (const item of manifest.attachments.items) {
    if (typeof item.rel_path !== 'string' || !item.rel_path.startsWith(PACK_ATTACHMENTS_PREFIX)) {
      throw new PackError(`Bad attachment rel_path: ${item.rel_path}`);
    }
    if (item.rel_path.includes('..')) {
      throw new PackError(`Attachment rel_path contains ..: ${item.rel_path}`);
    }
    if (typeof item.sha256 !== 'string' || item.sha256.length !== 64) {
      throw new PackError(`Bad attachment sha256: ${item.id}`);
    }
    if (typeof item.byte_size !== 'number' || item.byte_size < 0) {
      throw new PackError(`Bad attachment byte_size: ${item.id}`);
    }
    if (!zip.file(item.rel_path)) {
      throw new PackError(`Pack manifest references missing entry: ${item.rel_path}`);
    }
  }

  return { manifest, zip };
}
```

(`pack.ts:179-242`)

**Parse errors throw `PackError`** (a subclass of `Error`, line
163-169). The iOS port defines an equivalent:

```swift
// ios/FinchCore/Storage/PackError.swift
public struct PackError: Error, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}
```

### §4.5 — Extract pipeline

```typescript
// frontend/lib/db/core/pack.ts:256
export async function extractPack(parsed: ParsedPack, destDir: string): Promise<ExtractedPack> {
  await mkdir(destDir, { recursive: true });

  // DB
  const dbBytes = await mustRead(parsed.zip, PACK_DB_FILENAME);
  const dbSha = sha256Hex(dbBytes);
  if (dbSha !== parsed.manifest.db.sha256) {
    throw new PackError(`DB sha256 mismatch: expected ${parsed.manifest.db.sha256}, got ${dbSha}`);
  }
  if (dbBytes.length !== parsed.manifest.db.byte_size) {
    throw new PackError(
      `DB byte_size mismatch: expected ${parsed.manifest.db.byte_size}, got ${dbBytes.length}`,
    );
  }
  const dbPath = path.join(destDir, PACK_DB_FILENAME);
  await writeFile(dbPath, dbBytes);

  // Attachments
  const attachmentsRoot = path.join(destDir, 'attachments');
  await mkdir(attachmentsRoot, { recursive: true });
  for (const item of parsed.manifest.attachments.items) {
    const bytes = await mustRead(parsed.zip, item.rel_path);
    const sha = sha256Hex(bytes);
    if (sha !== item.sha256) {
      throw new PackError(`Attachment ${item.id} sha256 mismatch`);
    }
    if (bytes.length !== item.byte_size) {
      throw new PackError(
        `Attachment ${item.id} byte_size mismatch: expected ${item.byte_size}, got ${bytes.length}`,
      );
    }
    const absPath = path.join(destDir, ...item.rel_path.split('/'));
    const resolved = path.resolve(absPath);
    if (!resolved.startsWith(path.resolve(destDir) + path.sep)) {
      throw new PackError(`Attachment escapes destDir: ${item.rel_path}`);
    }
    await mkdir(path.dirname(absPath), { recursive: true });
    await writeFile(absPath, bytes);
  }

  return { dbPath, attachmentsDir: attachmentsRoot, manifest: parsed.manifest };
}
```

(`pack.ts:256-299`)

**Extract invariants** (all MUST be honored by the iOS port):

1. **DB sha256 matches** — else `PackError("DB sha256 mismatch")`.
2. **DB byte_size matches** — else `PackError("DB byte_size mismatch")`.
3. **Each attachment's sha256 matches** — else
   `PackError("Attachment ${id} sha256 mismatch")`.
4. **Each attachment's byte_size matches** — else
   `PackError("Attachment ${id} byte_size mismatch")`.
5. **Path-traversal guard** — `absPath` MUST resolve under
   `destDir`. The web uses
   `resolved.startsWith(path.resolve(destDir) + path.sep)`. The
   iOS port uses the equivalent Swift check.

**iOS port notes**:

- **Best-effort cleanup on error** — the web comment says "Throws
  (after best-effort cleanup) on any mismatch" (line 254-255). The
  iOS port must do the same: if a sha256 fails, delete any files
  that were already extracted to `destDir` (so a partial extract
  doesn't leave stale files behind).
- **Atomic swap** — after a successful extract, the iOS port
  swaps the new DB into place (per `IOS_MACOS_PHASE_1_DESIGN.md` §4
  step 5). The web's `lib/db/core/server.ts` does the same.

### §4.6 — `detectFileKind` (magic-byte detection)

```typescript
// frontend/lib/db/core/pack.ts:310
export function detectFileKind(head: Uint8Array): 'zip' | 'sqlite' | 'unknown' {
  if (head.length >= 4 && head[0] === 0x50 && head[1] === 0x4b && head[2] === 0x03 && head[3] === 0x04) {
    return 'zip';
  }
  if (head.length >= 16) {
    const magic = Buffer.from(head.subarray(0, 15)).toString('latin1');
    if (magic === 'SQLite format 3' && head[15] === 0) return 'sqlite';
  }
  return 'unknown';
}
```

(`pack.ts:310-319`)

**Magic bytes**:
- ZIP: `50 4B 03 04` (the local-file header signature `'PK\x03\x04'`)
- SQLite: `'SQLite format 3\x00'` (16 bytes: `"SQLite format 3"` + null byte)

The iOS port mirrors this:

```swift
// ios/FinchCore/Storage/FileKind.swift
public enum FileKind: Sendable {
    case zip, sqlite, unknown
}

public func detectFileKind(head: Data) -> FileKind {
    if head.count >= 4 &&
       head[head.startIndex]     == 0x50 &&  // 'P'
       head[head.startIndex + 1] == 0x4B &&  // 'K'
       head[head.startIndex + 2] == 0x03 &&
       head[head.startIndex + 3] == 0x04 {
        return .zip
    }
    if head.count >= 16 {
        let magic = head.prefix(15)
        let magicStr = String(data: magic, encoding: .latin1) ?? ""
        if magicStr == "SQLite format 3" && head[head.startIndex + 15] == 0 {
            return .sqlite
        }
    }
    return .unknown
}
```

**Usage**: the import route handler in `app/api/import` and the
iOS Phase 1.0 import flow both use `detectFileKind` to route raw
`.db` vs `.finch` pack bodies. The first 4-16 bytes of the file
are read; the rest of the file is processed accordingly.

### §4.7 — Cross-app import/export flow

The import + export flow is described in `IOS_MACOS_PHASE_1_DESIGN.md`
§2 and `IOS_MACOS_PHASE_5_DESIGN.md` §2-§3. The wire contract is
the pack format (§4 of this annex). The cross-app import pipeline:

1. **Read first 16 bytes** of the file. Call `detectFileKind`.
2. **If `.zip`** — call `parsePack(zipBytes)`, then `extractPack`
   to a `tmp/` directory. After sha256s pass, atomically swap the
   extracted DB into place (Phase 1.0 §4 step 5).
3. **If `.sqlite`** — the file is a raw DB. Open it directly with
   GRDB.swift, run `auditLedger`. If clean, swap into place. If
   not clean, show the audit-gate error and (per Phase 1.0 §4
   step 6) the "Force import" recovery hatch.
4. **If `.unknown`** — show "Not a valid finch file" error.

Before any swap, both apps judge the staged copy, after its upgrade and audit,
against the live ledger (the overwrite warning, contract design §7.4, §7.5):
an import that would lose changes the file doesn't have asks first. The
database carries what the verdict reads (`db_metadata.instance_id`,
`change_count`, `lineage`); the manifest carries none of it. A swapped-in copy
starts a timeline of its own holding the pack's.

The reverse (export) flow:

1. Take the live DB (or `VACUUM INTO` snapshot).
2. List all attachment files under `Application Support/attachments/`.
3. Call `buildPack(...)` to produce a `Uint8Array` / `Data`.
4. Write to `tmp/<ledger-slug>-<yyyy-mm-dd>.finch`.
5. Show a `ShareLink` / `UIActivityViewController` with the file.
