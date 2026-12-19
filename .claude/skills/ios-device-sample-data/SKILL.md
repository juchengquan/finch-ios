---
name: ios-device-sample-data
description: Install the finch iOS app on a PHYSICAL iPhone preloaded with the full sample/demo dataset. Local-testing only — the patches it uses are never committed. Use when asked to put finch on my phone / real device / physical iPhone with sample data, update the device test app with demo data, or side-load a signed dev build to a connected iPhone.
---

# Install finch on a physical iPhone with sample data

Local-testing only. The patches here are **never committed** (reverted in the last step).
Bundle id `com.juchengquan.finch`. Repo `/Users/blackmount8/_repository/finch`. Pair with
`ios-build-launch` (that skill is the simulator path; this one is a real device).

**Three hard constraints make this fiddly:**
1. The sample/demo seed is **simulator-only** (`#if targetEnvironment(simulator)` in
   `FinchStore.swift`) and only runs on an **EMPTY database** → needs a Debug seed patch + a fresh install.
2. The **agent's shell cannot codesign** — it's outside the GUI keychain session
   (`errSecInternalComponent` / "User interaction is not allowed"). So **YOU run the signed build**
   in Terminal.app/Xcode; the agent does the rest (`devicectl` needs no keychain).
3. `project.yml` ships **`CODE_SIGNING_ALLOWED: "NO"`** on the iOS targets (the CI/simulator default),
   so signing has to be patched *in* — and the `.xcodeproj` regenerated — or the build yields an
   unsigned `.app` the phone refuses.

**Work in a worktree.** The user edits the main checkout concurrently; these patches would collide.
Make a worktree off the branch being tested and point `FINCH_ROOT` at it — every script here honors it:
```bash
git worktree add /tmp/finch-fe-device-build -b <throwaway-branch> origin/feat/frontend
# or reuse+refresh an existing one, after checking `git merge-base --is-ancestor` that it has no unique commits:
cd /tmp/finch-fe-device-build && git reset --hard origin/feat/frontend
```
The main repo then stays untouched, and the patches are physically unable to reach a real branch.

Signing is a **personal (free) team** → can't provision iCloud/CloudKit or share an App Group across
extensions → those entitlements get stripped for the local build (app still runs; CloudKit is guarded).

## Roles — who runs what

- 🤖 **AGENT**: detect device, apply/revert patches, uninstall + install + launch (`devicectl`).
- 🧑 **YOU**: run the one signed `xcodebuild` (needs the keychain), and trust the cert on the phone.

## Steps

**1. 🤖 Detect device + signing team**
```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun devicectl list devices                     # note the iPhone's identifier (a UUID)
# Signing TEAM = app-id prefix of the on-disk finch profile — DERIVE it, don't hardcode
# (currently 2WDR2437MU, a personal/free team); plug it into DEVELOPMENT_TEAM in step 3:
for f in ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.mobileprovision; do
  security cms -D -i "$f" 2>/dev/null | plutil -extract Entitlements.application-identifier raw - 2>/dev/null
done | grep finch | sed 's/\..*//' | sort -u        # -> the team id(s)
```
🤖 Substitute the derived **team** and the **device identifier** into the commands you hand the user
(step 3) and run yourself (step 4) — verify them each run; the values shown are examples, not constants.

**2. 🤖 Apply the local patches** (uncommitted)
```bash
FINCH_ROOT=/tmp/finch-fe-device-build \
  /Users/blackmount8/_repository/finch/.claude/skills/ios-device-sample-data/scripts/apply-device-patches.sh
```
Applies: `FinchStore.swift` seed guard `… || DEBUG`; `DEVELOPMENT_TEAM` + Automatic signing on the 3
iOS targets in `project.yml`; iCloud stripped from `FinchApp.entitlements`; App Group emptied in
`FinchWidget`/`FinchShare`. Then regenerates the `.xcodeproj` and deletes any previously built `.app`.
It derives the team and locates `FinchStore.swift` itself, and fails loudly rather than half-patching.

**3. 🧑 YOU: build + sign in your own Terminal.app** (the agent's shell can't reach the keychain —
`!` in the Claude Code prompt is the *same* session, so that doesn't work either)
```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project /tmp/finch-fe-device-build/ios/FinchApp.xcodeproj \
  -scheme FinchApp -configuration Debug \
  -destination 'generic/platform=iOS' -allowProvisioningUpdates \
  -derivedDataPath /tmp/finch-device-dd \
  DEVELOPMENT_TEAM=2WDR2437MU CODE_SIGN_STYLE=Automatic CODE_SIGNING_ALLOWED=YES \
  build
```
Tell the agent once it prints **`** BUILD SUCCEEDED **`**. (Debug config is required — that's what
triggers the `|| DEBUG` seed. Xcode ⌘R works too: set Automatic signing + your team + Code Signing Allowed = Yes.)

**4. 🤖 Uninstall → install → launch** — ⚠️ uninstall **WIPES the phone's current data** (confirm with the
user first; the seed only runs on an empty DB):
```bash
DEV=<iPhone-identifier-from-step-1>
APP=/tmp/finch-device-dd/Build/Products/Debug-iphoneos/FinchApp.app
# GUARD: a FAILED build still leaves a stale $APP — never trust that the folder exists.
# (Step 2 deletes it up front, so this catches a build that failed just now.)
codesign --verify "$APP" || { echo "invalid/failed build — STOP, do NOT uninstall"; exit 1; }
stat -f 'built: %Sm' "$APP"     # sanity: must be from the build you just asked for
xcrun devicectl device uninstall app   --device "$DEV" com.juchengquan.finch   # wipes data
xcrun devicectl device install   app   --device "$DEV" "$APP"
xcrun devicectl device process launch  --device "$DEV" com.juchengquan.finch
```
> **Expect the launch to FAIL** with *"…invalid code signature, inadequate entitlements or its
> profile has not been explicitly trusted…"* — that's normal, not a real error. It happens on a fresh
> personal-team profile **and after every uninstall**: removing the last app from that developer also
> drops the phone's trust entry, so a previously-trusted cert needs re-trusting. 🤖 **When it happens (or right after install), the agent must relay step 5 to the user
> verbatim and WAIT** for the user to say "trusted" before re-running the launch. Don't move on silently.

**5. 🧑 YOU: trust the developer on the phone.** 🤖 The agent tells you to do this; you do it on the
device, then reply "trusted":

> On the iPhone: **Settings → General → VPN & Device Management → "Apple Development: <you>" → Trust**
> (confirm). If it's a new device, also enable **Developer Mode** (Settings → Privacy & Security →
> Developer Mode → toggle on → restart). Free-team trust must be redone each ~7 days.

Once trusted, tap finch (or 🤖 agent re-runs the step-4 launch). The **first** launch on the now-empty
DB seeds the full sample dataset. If nothing seeds, the DB wasn't empty — uninstall and reinstall.

**6. 🤖 Revert the patches** (once confirmed on the phone)
```bash
FINCH_ROOT=/tmp/finch-fe-device-build \
  /Users/blackmount8/_repository/finch/.claude/skills/ios-device-sample-data/scripts/revert-device-patches.sh
```
Only needed if you patched a **live** checkout. A throwaway worktree can just be deleted
(`git worktree remove --force /tmp/finch-fe-device-build`) or left for the next device build.

## Restore / clean up afterward
- The revert restores the 5 **source** files only; `git status` should return to just the user's own
  edits (their CLAUDE.md etc.). Never commit any of the patches. Note the generated
  `FinchApp.xcodeproj` still has signing baked in — re-run `xcodegen generate` before a normal build.
- The **patched test build stays installed on the phone** (no iCloud sync, non-functional widget)
  until it's replaced — that's fine for local testing; it also self-expires in ~7 days (free team).
- To put the **normal** app back on the device: delete finch on the phone and reinstall the usual
  build — a proper **paid-team** build *with* iCloud/CloudKit via the normal Xcode run. The
  personal-team test build can't carry iCloud, so a plain reinstall of this build won't restore sync.

## Gotchas (learned the hard way)
- **Guard on the BUILD result, not the `.app` folder.** A failed build still leaves `FinchApp.app`
  on disk — `[ -d "$APP" ]` is NOT enough and once wiped the phone's data against an invalid build.
  Require `codesign --verify "$APP"` (or `BUILD SUCCEEDED`) before uninstalling.
- **Agent can't codesign.** `errSecInternalComponent` = the agent's session isn't in the GUI keychain
  session; no `security unlock`/`set-key-partition-list` fixes it (the restriction is the session, not
  the key ACL). YOU run the build; the agent installs.
- **Seed needs an EMPTY DB.** Reinstalling over existing data won't re-seed — uninstall first.
- **Personal team ≠ iCloud.** Free teams can't provision iCloud/CloudKit or share App Groups across
  extensions; stripped for this build. App runs fine (sync off; widget shows no live data).
- **Free-team builds expire in ~7 days** and need re-trust after.
- **devicectl needs no keychain** — uninstall/install/launch all run from the agent's shell.
- **Never commit the patches.** `.claude/` is gitignored (this skill is local); revert the 5 source
  files in step 6 — by name, so the user's other uncommitted edits stay intact.
- **Uninstalling revokes trust.** Any uninstall/reinstall cycle re-triggers the step-5 trust prompt,
  even mid-session on a cert the phone accepted minutes earlier.
- **The tree moves under this skill — don't hardcode paths.** `FinchStore.swift` lived in
  `Sources/FinchApp/`, now `Sources/FinchShared/`; the watch targets grew their own
  `DEVELOPMENT_TEAM` upstream, which broke a saved `project.yml` patch. The scripts now *find*
  the file and patch `project.yml` per-target by its `CODE_SIGN_ENTITLEMENTS` anchor. If a step
  fails, re-derive from the current tree rather than editing the old path back in.
