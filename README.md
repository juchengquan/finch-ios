# finch for iOS, macOS and watchOS

The native finch app: iPhone, iPad, Mac (`FinchMac`), Apple Watch, the Widget and the
Share extension, over **`FinchCore`**, a SwiftPM package holding the read-side engine and
the write chokepoint.

The web app and the **shared database format** live in
[juchengquan/finch](https://github.com/juchengquan/finch). Both apps read and write the
same ledger files, so `contract/` here is a **synced copy** of finch's format
description: never edit it here (see below).

Design docs: `plans/` (start at `plans/IOS_MACOS_INDEX.md`). UI convention: SwiftUI
first, see [`swiftui-vs-uikit.md`](swiftui-vs-uikit.md).

## Layout

- `FinchCore/` — the SwiftPM package: schema, projection, audit, pack, selectors, the
  write chokepoint, plus `FinchCoreTests` and the macOS parity target (`ParityTests`).
- `FinchApp/` — the app target, built via the Xcode projects (XcodeGen), not SwiftPM.
  `FinchShared/` (store, routing, notifications, string catalogs), `FinchAppSwiftUI/`,
  `FinchAppUIKit/` (iOS only).
- `FinchWidget/`, `FinchWatch/`, `FinchWatchComplication/`, `FinchShare/` — extensions.
- `Shared/` — Foundation-only types the phone and the Watch both compile.
- `scripts/` — the local gate (`ci-local.sh`), the string-catalog build, and the
  UIKit string guard.

## Build and test

```bash
swift build
swift test
xcodegen generate --spec project.yml,project-mac.yml
scripts/ci-local.sh --all --ui        # the full local gate on this machine
```

The Xcode projects are generated and git-ignored; run `xcodegen` after changing
`project.yml` or `project-mac.yml`.

## The shared database format

`contract/` (schema, baseline, versions, upgrade steps, fixtures) and the generated
schema file `FinchCore/Sources/FinchCore/Storage/Schema+Generated.swift` are **owned by
finch** and carried here by its sync script:

```bash
# in a finch checkout
bun contract/tools/sync-ios.ts <path to this repo>            # sync
bun contract/tools/sync-ios.ts <path to this repo> --status   # what a sync would change
```

`contract/SYNCED.json` records every synced file's sha256 and the finch commit it came
from. CI fails when any of them differs (a local edit, or a partial sync), so a format
change starts in finch, never here.
