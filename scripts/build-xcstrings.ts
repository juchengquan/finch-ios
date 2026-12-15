#!/usr/bin/env bun
// Builds FinchApp/Sources/FinchShared/Resources/Localizable.xcstrings (zh-Hans) from:
//   1. scripts/extracted-keys.json — the authoritative LocalizedStringKey set the
//      Swift compiler extracted (via `xcodebuild -exportLocalizations`, parsed by
//      scripts/xliff-keys.ts). Interpolations are already %@/%lld/%1$@ specifiers.
//   2. scripts/zh-manual.json — hand-authored zh-Hans, the only translation source.
//      iOS owns its Chinese wording: nothing here reads the web app's translation
//      files (34 strings used to come from them; they were copied in once, #882).
//
// Per key: zh-manual.json, else untranslated (English fallback at runtime).
// Re-run after adding UI strings (export to a FRESH directory each time and pass it
// through — a reused one lets a failed export leave a stale xliff that yields a wrong
// key set, silently):
//   LOC=$(mktemp -d)
//   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
//     xcodebuild -exportLocalizations -project FinchApp.xcodeproj -scheme FinchApp \
//     -localizationPath "$LOC" -exportLanguage zh-Hans
//   bun run scripts/xliff-keys.ts "$LOC" > scripts/extracted-keys.json
//   bun run scripts/build-xcstrings.ts
//
// REMOVING a UI string? The export can't see deletions — it emits the union of
// source strings AND existing catalog entries, so a dead key round-trips
// through the catalog forever. Delete it from extracted-keys.json by hand and
// re-run this script (the rebuilt catalog then drops it, which also removes it
// from future exports). Keep extracted-keys.json in JSON.stringify(_, null, 2)
// format — python's json escapes non-ASCII and churns the whole file.
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const REPO = join(import.meta.dir, "..", "..");
const SRC = join(REPO, "ios", "FinchApp", "Sources", "FinchShared");
const OUT = join(SRC, "Resources", "Localizable.xcstrings");

// ---- inputs ----------------------------------------------------------------
const keys: string[] = JSON.parse(readFileSync(join(import.meta.dir, "extracted-keys.json"), "utf8"));
const manualRaw = JSON.parse(readFileSync(join(import.meta.dir, "zh-manual.json"), "utf8"));
const manual: Record<string, string> = {};
for (const [k, v] of Object.entries(manualRaw)) if (!k.startsWith("_")) manual[k] = v as string;

// ---- build catalog ---------------------------------------------------------
const strings: Record<string, any> = {};
let nManual = 0, nFallback = 0;
const fallbacks: string[] = [];
for (const k of [...keys].sort()) {
  let zhVal: string | undefined;
  if (manual[k] !== undefined) { zhVal = manual[k]; nManual++; }
  if (zhVal) {
    strings[k] = { localizations: { "zh-Hans": { stringUnit: { state: "translated", value: zhVal } } } };
  } else {
    strings[k] = {};          // English fallback at runtime
    nFallback++; fallbacks.push(k);
  }
}
const catalog = { sourceLanguage: "en", strings, version: "1.0" };
writeFileSync(OUT, JSON.stringify(catalog, null, 2) + "\n");

console.log(`keys: ${keys.length}`);
console.log(`  manual zh-Hans:   ${nManual}`);
console.log(`  English fallback: ${nFallback}`);
console.log(`\nEnglish-fallback keys (intentional — numbers/symbols/brand or untranslated):`);
for (const f of fallbacks) console.log("  " + JSON.stringify(f));
console.log(`\nwrote ${OUT}`);

// ---- guard: every key a reader sees in words has Chinese --------------------
// The catalog is written first, so it is always reproducible; then the build fails
// if a key with English words in it fell back. Untranslated keys used to ship
// silently: 40 of them (all of reconcile mode, the budget countdown, the split
// errors) read in English in Chinese while every check stayed green. A key whose
// only letters are format specifiers ("%lld%%", "%@ · %@") needs no translation.
const ENGLISH_EVERYWHERE = new Set([
  "A",        // the text-size slider's small and large glyphs
  "i", "v",   // Sparkline's chart value names; a sparkline has no axes to read them
]);
const specifiers = /%(?:\d+\$)?(?:lld|ld|d|@|%)/g;
const untranslated = fallbacks.filter(
  (k) => /[A-Za-z]/.test(k.replace(specifiers, "")) && !ENGLISH_EVERYWHERE.has(k),
);
if (untranslated.length > 0) {
  console.error(`\n${untranslated.length} key(s) have no zh-Hans translation:`);
  for (const k of untranslated) console.error("  " + JSON.stringify(k));
  console.error("\nAdd each to ios/scripts/zh-manual.json, then re-run this script.");
  process.exit(1);
}
