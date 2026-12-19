#!/usr/bin/env bash
# LOCAL-TESTING ONLY — applies the uncommitted patches so a personal-team Debug
# device build seeds the sample dataset AND is allowed to codesign. NEVER commit
# these. Revert with revert-device-patches.sh. Idempotent (safe to re-run).
#
# Set FINCH_ROOT to patch a worktree instead of the main checkout, e.g.
#   FINCH_ROOT=/tmp/finch-fe-device-build ./apply-device-patches.sh
set -euo pipefail
ROOT="${FINCH_ROOT:-/Users/blackmount8/_repository/finch}"
[ -d "$ROOT/ios" ] || { echo "no ios/ under FINCH_ROOT=$ROOT" >&2; exit 1; }
PROJ="$ROOT/ios/project.yml"
APP_ENT="$ROOT/ios/FinchApp/FinchApp.entitlements"
WID_ENT="$ROOT/ios/FinchWidget/FinchWidget.entitlements"
SHR_ENT="$ROOT/ios/FinchShare/FinchShare.entitlements"

# FinchStore.swift moves as the sources get reorganized (it lived in
# Sources/FinchApp/, now Sources/FinchShared/) — LOCATE it, never hardcode.
SRC="$(find "$ROOT/ios/FinchApp/Sources" -name FinchStore.swift -not -path '*/.build/*' | head -1)"
[ -n "$SRC" ] || { echo "FinchStore.swift not found under $ROOT/ios/FinchApp/Sources" >&2; exit 1; }

# Derive the signing team from the on-disk finch provisioning profile — the
# personal team id is not a constant; re-derive it every run.
TEAM="$(for f in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.mobileprovision; do
  security cms -D -i "$f" 2>/dev/null | plutil -extract Entitlements.application-identifier raw - 2>/dev/null
done | grep finch | sed 's/\..*//' | sort -u | head -1)"
[ -n "$TEAM" ] || { echo "could not derive a signing team from the finch provisioning profiles" >&2; exit 1; }
echo "signing team: $TEAM"
echo "store source: ${SRC#$ROOT/}"

# 1) Seed on Debug DEVICE builds too (the demo seed is simulator-only by default).
if grep -q 'targetEnvironment(simulator) || DEBUG' "$SRC"; then
  echo "seed patch: already applied"
else
  # Anchor on the SimulatorDemoSeed.seed call so we only touch the bootstrap seed guard.
  perl -0pi -e 's/#if targetEnvironment\(simulator\)\n((?:[ \t]*\/\/[^\n]*\n)*)([ \t]*do \{ try SimulatorDemoSeed\.seed)/#if targetEnvironment(simulator) || DEBUG\n$1$2/' "$SRC"
  if grep -q 'targetEnvironment(simulator) || DEBUG' "$SRC"; then
    echo "seed patch: applied"
  else
    echo "seed patch: FAILED to match the seed guard — patch $SRC by hand:" >&2
    echo "  change  #if targetEnvironment(simulator)  ->  #if targetEnvironment(simulator) || DEBUG" >&2
    echo "  (the one just above 'do { try SimulatorDemoSeed.seed(live) }')" >&2
    exit 1
  fi
fi

# 2) Let the 3 iOS targets codesign. project.yml ships CODE_SIGNING_ALLOWED: "NO"
#    (the CI/simulator default) — without this the device build produces an
#    unsigned .app the phone refuses. Patch ONLY the iOS app + its two embedded
#    extensions: the watch targets already carry DEVELOPMENT_TEAM upstream, and
#    the macOS target signs on its own terms.
#    NOTE: pass ent/team through the ENV, not shell interpolation — the "/" in the
#    entitlements path breaks a perl regex built by the shell.
for ent in FinchApp/FinchApp.entitlements \
           FinchWidget/FinchWidget.entitlements \
           FinchShare/FinchShare.entitlements; do
  ENT="$ent" TEAM="$TEAM" perl -0777 -pi -e '
    my ($e, $t) = (quotemeta($ENV{ENT}), $ENV{TEAM});
    s{(CODE_SIGN_ENTITLEMENTS: $e\n)([ \t]*)CODE_SIGNING_ALLOWED: "NO"}
     {$1$2DEVELOPMENT_TEAM: $t\n$2CODE_SIGN_STYLE: Automatic};
  ' "$PROJ"
  ENT="$ent" TEAM="$TEAM" perl -0777 -ne '
    my ($e, $t) = (quotemeta($ENV{ENT}), $ENV{TEAM});
    exit(/CODE_SIGN_ENTITLEMENTS: $e\n[ \t]*DEVELOPMENT_TEAM: $t/ ? 0 : 1);
  ' "$PROJ" || {
    echo "signing patch: FAILED for $ent — set DEVELOPMENT_TEAM/CODE_SIGN_STYLE on that target by hand" >&2
    exit 1
  }
done
echo "signing: DEVELOPMENT_TEAM=$TEAM + Automatic on FinchApp/FinchWidget/FinchShare"

# 3) Strip iCloud from the app (personal teams can't provision iCloud). Upstream
#    may already ship an empty dict here — deleting absent keys is a no-op.
for k in com.apple.developer.icloud-container-identifiers \
         com.apple.developer.icloud-services \
         com.apple.developer.ubiquity-container-identifiers; do
  /usr/libexec/PlistBuddy -c "Delete :$k" "$APP_ENT" 2>/dev/null || true
done
echo "entitlements: iCloud stripped from FinchApp"

# 4) Empty the App Group in the extensions (personal teams can't share the app's
#    App Group across app + extensions — the widget's profile won't include it
#    and the build fails).
for f in "$WID_ENT" "$SHR_ENT"; do
  /usr/libexec/PlistBuddy -c "Delete :com.apple.security.application-groups" "$f" 2>/dev/null || true
done
echo "entitlements: App Group removed from FinchWidget + FinchShare"

# 5) Regenerate the (git-ignored) Xcode project so the signing patch takes effect.
( cd "$ROOT/ios" && DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodegen generate >/dev/null )
echo "xcodegen: FinchApp.xcodeproj regenerated"

# 6) Delete any previously built .app. A FAILED build leaves the old one behind
#    and it still passes `codesign --verify` — which once wiped the phone's data
#    to install a stale build. Removing it makes a failed build impossible to miss.
STALE="${FINCH_DD:-/tmp/finch-device-dd}/Build/Products/Debug-iphoneos/FinchApp.app"
if [ -e "$STALE" ]; then
  echo "removed stale build from $(stat -f '%Sm' "$STALE") (build cache kept)"
  rm -rf "$STALE"
fi

echo
echo "Patched (UNCOMMITTED) in $ROOT:"
echo "  ${SRC#$ROOT/} + ios/project.yml + 3 .entitlements"
echo "Next: YOU build+sign in Terminal.app (see SKILL.md step 3). Revert with revert-device-patches.sh."
