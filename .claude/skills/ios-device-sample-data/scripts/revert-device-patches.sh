#!/usr/bin/env bash
# Revert ONLY the device-build patches (by name), leaving any other uncommitted
# changes in the working tree untouched. Set FINCH_ROOT to revert a worktree.
set -euo pipefail
ROOT="${FINCH_ROOT:-/Users/blackmount8/_repository/finch}"
cd "$ROOT"
# FinchStore.swift moves between source dirs — locate it rather than hardcode.
SRC="$(find ios/FinchApp/Sources -name FinchStore.swift -not -path '*/.build/*' | head -1)"
[ -n "$SRC" ] || { echo "FinchStore.swift not found under ios/FinchApp/Sources" >&2; exit 1; }
git checkout -- \
  "$SRC" \
  ios/project.yml \
  ios/FinchApp/FinchApp.entitlements \
  ios/FinchWidget/FinchWidget.entitlements \
  ios/FinchShare/FinchShare.entitlements
echo "Reverted the device-build patches ($SRC, project.yml, 3 .entitlements)."
echo "NOTE: ios/FinchApp.xcodeproj is still the signing-patched one — re-run"
echo "      'cd ios && xcodegen generate' before a normal simulator/CI build."
echo "Remaining working-tree changes:"
git status --short -- ios/ | sed 's/^/  /' || true
