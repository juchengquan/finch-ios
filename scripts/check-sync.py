#!/usr/bin/env python3
"""Check the synced copy of finch's shared format against `contract/SYNCED.json`.

`contract/` (and the generated schema, the parity fixtures, ...) are owned by
juchengquan/finch and copied here by its `contract/tools/sync-ios.ts`. The
manifest lists every synced file with its sha256 and the finch commit it came
from. This fails when:

  - any listed file is missing or its hash differs (a local edit, or a partial
    sync), or
  - anything under `contract/` is NOT in the manifest (a file added here by
    hand).

Run from the repository root: python3 scripts/check-sync.py
"""

import hashlib
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MANIFEST = os.path.join(ROOT, "contract", "SYNCED.json")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    if not os.path.exists(MANIFEST):
        print("::error::contract/SYNCED.json is missing; run finch's "
              "contract/tools/sync-ios.ts")
        return 1
    with open(MANIFEST) as f:
        manifest = json.load(f)
    files = manifest.get("files", {})
    print(f"synced from finch {manifest.get('finch_commit', 'unknown')}: {len(files)} files")

    bad = []
    for rel in sorted(files):
        path = os.path.join(ROOT, rel)
        if not os.path.exists(path):
            bad.append(f"  missing  {rel}")
        elif sha256(path) != files[rel]:
            bad.append(f"  changed  {rel}")

    # Anything under contract/ that the manifest does not list was added here.
    for dirpath, _dirnames, filenames in os.walk(os.path.join(ROOT, "contract")):
        for name in filenames:
            rel = os.path.relpath(os.path.join(dirpath, name), ROOT)
            if rel == os.path.join("contract", "SYNCED.json"):
                continue
            if rel not in files:
                bad.append(f"  extra    {rel}")

    if bad:
        print("\n".join(bad))
        print("::error::the shared format here does not match finch's copy. Change it in "
              "juchengquan/finch and run contract/tools/sync-ios.ts; never edit it here.")
        return 1
    print("ok: every synced file matches the manifest")
    return 0


if __name__ == "__main__":
    sys.exit(main())
