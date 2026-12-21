#!/usr/bin/env bun
// Carry the shared format and the fixtures only the web engine can make from
// this repository (finch) into the native app's repository (finch-ios).
//
//   bun contract/tools/sync-ios.ts <path to a finch-ios checkout>
//   bun contract/tools/sync-ios.ts <path to a finch-ios checkout> --status
//
// `contract/` is finch's: the schema, the steps, the era corpus. The native
// app's copy is never edited there (finch-ios's scripts/check-sync.py fails on
// any local edit). The parity and round-trip fixtures, and the version-probe
// and era ledgers, are also made by web code, so they travel the same way.
//
// Every run writes contract/SYNCED.json in the target: each synced file's
// sha256, and the finch commit it came from. finch-ios's CI recomputes them.
//
// `--status` changes nothing; it prints what a sync would add, change or
// remove, and exits 1 when the target is not already in sync (0 when it is),
// so it can be used as a check. Exit code 2 is a usage error.

import { createHash } from 'node:crypto';
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join, relative, sep } from 'node:path';

const FINCH_ROOT = join(import.meta.dir, '..', '..');

/** Each tree finch owns, and where it lands in finch-ios. `exclude` keeps a
 *  subtree of `contract/` out of finch-ios's contract copy: the parity and
 *  round-trip fixtures live under contract/fixtures in finch, but in finch-ios
 *  they are bundled with the test targets, so they travel to those paths. */
const SOURCES: { from: string; to: string; exclude?: string[] }[] = [
  { from: 'contract', to: 'contract', exclude: ['fixtures/parity', 'fixtures/roundtrip', 'generated'] },
  { from: 'contract/fixtures/parity', to: 'FinchCore/Tests/ParityTests/Fixtures' },
  { from: 'contract/fixtures/roundtrip', to: 'FinchApp/Tests/FinchAppTests/Fixtures/roundtrip' },
  { from: 'contract/generated/Schema+Generated.swift',
    to: 'FinchCore/Sources/FinchCore/Storage/Schema+Generated.swift' },
];

const MANIFEST = 'contract/SYNCED.json';
const posix = (p: string) => p.split(sep).join('/');

function filesUnder(root: string, base = root): string[] {
  if (!existsSync(base)) return [];
  if (!statSync(base).isDirectory()) return [posix(relative(root, base))];
  return readdirSync(base).sort().flatMap((name) => {
    const p = join(base, name);
    return statSync(p).isDirectory() ? filesUnder(root, p) : [posix(relative(root, p))];
  });
}

/** Target-relative path -> absolute source path, for every file to carry. */
function plan(): Map<string, string> {
  const out = new Map<string, string>();
  for (const { from, to, exclude = [] } of SOURCES) {
    const src = join(FINCH_ROOT, from);
    if (!existsSync(src)) throw new Error(`missing source: ${from}`);
    for (const rel of filesUnder(src)) {
      if (rel.endsWith('.DS_Store') || rel === MANIFEST) continue;
      if (exclude.some((e) => rel === e || rel.startsWith(`${e}/`))) continue;
      out.set(posix(join(to, rel)), join(src, rel));
    }
  }
  return out;
}

const sha256 = (p: string) => createHash('sha256').update(readFileSync(p)).digest('hex');

interface Manifest { finch_commit: string; files: Record<string, string> }

function readManifest(target: string): Manifest | null {
  const p = join(target, MANIFEST);
  return existsSync(p) ? (JSON.parse(readFileSync(p, 'utf8')) as Manifest) : null;
}

/** Compares the target's disk (not just its manifest) with what finch has now.
 *  `removed` is deduplicated: a stale file can appear both in the manifest and
 *  under contract/ on disk, and was collected twice before. */
function diff(target: string, planMap: Map<string, string>, have: Manifest | null) {
  const added: string[] = [], changed: string[] = [];
  const removed = new Set<string>();
  const want = new Map<string, string>();
  for (const [rel, src] of planMap) want.set(rel, sha256(src));

  for (const [rel, hash] of [...want.entries()].sort(([a], [b]) => a.localeCompare(b))) {
    const dst = join(target, rel);
    if (!existsSync(dst)) added.push(rel);
    else if (sha256(dst) !== hash) changed.push(rel);
  }
  for (const rel of Object.keys(have?.files ?? {}).sort()) {
    if (!want.has(rel) && existsSync(join(target, rel))) removed.add(rel);
  }
  // Anything under contract/ that finch does not have was added in the target;
  // scripts/check-sync.py fails on it, so a sync clears it.
  for (const rel of filesUnder(join(target, 'contract'))) {
    const full = `contract/${rel}`;
    if (full !== MANIFEST && !want.has(full)) removed.add(full);
  }
  // A present SYNCED.json that disagrees with the files on disk (a stale hash,
  // a listed path finch no longer carries, a missing entry) is out of sync too.
  const manifestIssues: string[] = [];
  if (have) {
    const listed = have.files ?? {};
    for (const rel of Object.keys(listed).sort()) {
      if (!want.has(rel)) { manifestIssues.push(`extra manifest entry ${rel}`); continue; }
      const dst = join(target, rel);
      if (!existsSync(dst)) manifestIssues.push(`manifest entry has no file ${rel}`);
      else if (sha256(dst) !== listed[rel]) manifestIssues.push(`manifest hash mismatch ${rel}`);
    }
    for (const rel of [...want.keys()].sort()) {
      if (!(rel in listed) && existsSync(join(target, rel))) manifestIssues.push(`missing manifest entry ${rel}`);
    }
  }
  return { want, added, changed, removed: [...removed].sort(), manifestIssues };
}

function main() {
  const [target, ...rest] = process.argv.slice(2);
  const status = rest[0] === '--status';
  if (!target || (rest.length && !status)) {
    console.error('usage: bun contract/tools/sync-ios.ts <finch-ios checkout> [--status]');
    process.exit(2);
  }
  if (!existsSync(target) || !statSync(target).isDirectory()) {
    console.error(`not a directory: ${target}`);
    process.exit(2);
  }

  let commit = 'unknown';
  try {
    const out = Bun.spawnSync(['git', 'rev-parse', 'HEAD'], { cwd: FINCH_ROOT }).stdout;
    commit = new TextDecoder().decode(out).trim() || 'unknown';
  } catch { /* not a git checkout: the hashes still hold */ }

  const planMap = plan();
  const have = readManifest(target);
  const { want, added, changed, removed, manifestIssues } = diff(target, planMap, have);
  const total = added.length + changed.length + removed.length;

  if (status) {
    if (have && have.finch_commit !== commit) {
      console.log(`target synced from finch ${have.finch_commit.slice(0, 12)}; finch is at ${commit.slice(0, 12)}`);
    }
    if (!have) console.log(`  missing       ${MANIFEST}`);
    for (const rel of added) console.log(`  would add     ${rel}`);
    for (const rel of changed) console.log(`  would change  ${rel}`);
    for (const rel of removed) console.log(`  would remove  ${rel}`);
    for (const issue of manifestIssues) console.log(`  manifest      ${issue}`);
    // A target with no manifest is not in sync even when every file matches:
    // check-sync.py needs the hashes, and the next sync writes them.
    const differences = total + (have ? 0 : 1) + manifestIssues.length;
    console.log(differences === 0 ? 'in sync' : `${differences} difference(s)`);
    process.exit(differences === 0 ? 0 : 1);
  }

  for (const [rel, src] of planMap) {
    const dst = join(target, rel);
    mkdirSync(dirname(dst), { recursive: true });
    copyFileSync(src, dst);
  }
  for (const rel of removed) rmSync(join(target, rel), { force: true });
  const files: Record<string, string> = {};
  for (const rel of [...want.keys()].sort()) files[rel] = want.get(rel)!;
  writeFileSync(join(target, MANIFEST), JSON.stringify({ finch_commit: commit, files }, null, 2) + '\n');
  console.log(`synced ${want.size} files from finch ${commit.slice(0, 12)} into ${target}`);
  console.log(`  added ${added.length}, changed ${changed.length}, removed ${removed.length}`);
}

main();
