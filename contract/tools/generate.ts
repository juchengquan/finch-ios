// contract/tools/generate.ts — build both apps' copies of the contract.
//
// Reads contract/ (versions.json, schema.sql, baseline.sql, known-extras.json
// and the steps in contract/steps/) and writes:
//   ios/FinchCore/Sources/FinchCore/Storage/Schema+Generated.swift
//   frontend/lib/db/core/contract.generated.ts
// (plans/2026-12-15-contract-and-versions-design.md §4.2).
//
//   bun contract/tools/generate.ts           write both files
//   bun contract/tools/generate.ts --check   fail if either differs (CI: the
//                                            `guards` job, and ci-local.sh)
//   … --validate [--root DIR]                only read and check a contract folder
//                                            (default contract/), print its shape
//                                            hashes; writes nothing (for tests)
//
// The step list is built from contract/steps/ directly, and the shape hashes
// (CONTRACT_SHAPE_SHA256, check 5) by running the web's contract runner on an
// in-memory database. It never imports contract.generated.ts, the file it
// writes, so a stale or half-written output can't feed its own regeneration.
//
// After split day this runs only in `finch`: `finch-ios` receives the
// generated Swift file with contract/, and runs only the hash tests.
import * as fs from 'node:fs';
import * as path from 'node:path';
import { createHash } from 'node:crypto';
import { buildShape, CONTRACT_COUNT_KEYS, fingerprintLines, fingerprintOfDdl, fingerprintSha256 } from '../../frontend/lib/db/core/contract-shape';
import type { ContractStep } from '../../frontend/lib/db/core/contract-runner';
import { PAIRED_STEPS } from '../../frontend/lib/db/contract-steps/index';

export const REPO_ROOT = path.join(import.meta.dir, '..', '..');
const CONTRACT = path.join(REPO_ROOT, 'contract');
export const SWIFT_OUT = path.join(REPO_ROOT, 'ios/FinchCore/Sources/FinchCore/Storage/Schema+Generated.swift');
export const TS_OUT = path.join(REPO_ROOT, 'frontend/lib/db/core/contract.generated.ts');

const ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;
const sha256 = (s: string) => createHash('sha256').update(s).digest('hex');

export class ContractError extends Error {}
const fail = (msg: string): never => {
  throw new ContractError(msg);
};

interface Versions {
  frozen_version: string;
  baseline_version: string | null;
  baseline_sha256: string;
}

interface KnownExtrasFile {
  tables: string[];
  indexes: string[];
  triggers: string[];
}

/** Text both generated files embed verbatim: no backticks, no Swift raw-string terminator or interpolation. */
function assertEmbeddable(file: string, text: string): void {
  if (text.includes('`')) fail(`${file}: backticks are not allowed`);
  if (text.includes('"""#')) fail(`${file}: """# is not allowed`);
  if (text.includes('\\#')) fail(`${file}: \\# is not allowed`);
  if (text.includes('\r')) fail(`${file}: carriage returns are not allowed`);
}

const stripComments = (sql: string) => sql.replace(/--[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '');

function assertNoPragma(file: string, sql: string): void {
  if (/\bPRAGMA\b/i.test(stripComments(sql))) fail(`${file}: PRAGMA lines are not allowed (the runner owns the pragmas)`);
}

/** `20270110T000000Z` <-> `2027-01-10T00:00:00Z`. */
export const folderOf = (version: string) => version.replace(/[-:]/g, '');

export function readSteps(stepsDir: string, frozen: string): ContractStep[] {
  const steps: ContractStep[] = [];
  if (!fs.existsSync(stepsDir)) return steps;
  const folders = fs
    .readdirSync(stepsDir, { withFileTypes: true })
    .filter((d) => d.isDirectory())
    .map((d) => d.name)
    .sort();
  let previous = frozen;
  for (const folder of folders) {
    const dir = path.join(stepsDir, folder);
    const rel = `contract/steps/${folder}`;
    const meta = JSON.parse(fs.readFileSync(path.join(dir, 'step.json'), 'utf8')) as Record<string, unknown>;
    const version = String(meta.version ?? '');
    const minReader = String(meta.min_reader_version ?? '');
    if (!ISO.test(version)) fail(`${rel}/step.json: version "${version}" is not YYYY-MM-DDTHH:MM:SSZ`);
    if (folderOf(version) !== folder) fail(`${rel}: the folder must be named ${folderOf(version)}`);
    if (!ISO.test(minReader)) fail(`${rel}/step.json: min_reader_version "${minReader}" is not YYYY-MM-DDTHH:MM:SSZ`);
    if (minReader > version) fail(`${rel}/step.json: min_reader_version is above the step's own version`);
    if (version <= previous) {
      fail(`${rel}: version ${version} must be above ${previous} (versions are unique and increasing, above FROZEN_VERSION)`);
    }
    previous = version;
    const kind = meta.kind;
    if (kind !== 'sql' && kind !== 'paired') fail(`${rel}/step.json: kind must be "sql" or "paired"`);
    for (const flag of ['foreign_keys_off', 'legacy_alter_table']) {
      if (typeof meta[flag] !== 'boolean') fail(`${rel}/step.json: ${flag} must be true or false`);
    }
    const changes = meta.changes_counts ?? [];
    if (!Array.isArray(changes) || changes.some((k) => typeof k !== 'string' || !CONTRACT_COUNT_KEYS.includes(k))) {
      fail(`${rel}/step.json: changes_counts must list keys from: ${CONTRACT_COUNT_KEYS.join(', ')}`);
    }
    const step: ContractStep = {
      version,
      minReaderVersion: minReader,
      kind: kind as 'sql' | 'paired',
      foreignKeysOff: meta.foreign_keys_off as boolean,
      legacyAlterTable: meta.legacy_alter_table as boolean,
      summary: String(meta.summary ?? ''),
      changesCounts: [...(changes as string[])].sort(),
    };
    if (kind === 'sql') {
      const sql = fs.readFileSync(path.join(dir, 'up.sql'), 'utf8');
      assertEmbeddable(`${rel}/up.sql`, sql);
      assertNoPragma(`${rel}/up.sql`, sql);
      if (/\b(date|datetime|julianday|strftime|time)\s*\(\s*'now'|\brandom\s*\(/i.test(stripComments(sql))) {
        fail(`${rel}/up.sql: nothing may depend on the clock or chance; make it a paired step that takes \`now\``);
      }
      step.sql = sql;
    } else {
      for (const f of ['README.md', 'fixture/before.sql']) {
        if (!fs.existsSync(path.join(dir, f))) fail(`${rel}: a paired step needs ${f}`);
      }
      if (!PAIRED_STEPS[version]) fail(`${rel}: no TypeScript half registered in frontend/lib/db/contract-steps/index.ts`);
    }
    steps.push(step);
  }
  return steps;
}

export interface Contract {
  versions: Versions;
  schemaSql: string;
  baselineSql: string;
  knownExtras: KnownExtrasFile;
  steps: ContractStep[];
  frozenVersion: string;
  baselineVersion: string | null;
  schemaVersion: string;
  minReaderVersion: string;
  shapeSha256: Record<string, string>;
}

export async function readContract(root = CONTRACT): Promise<Contract> {
  const read = (f: string) => fs.readFileSync(path.join(root, f), 'utf8');
  const versions = JSON.parse(read('versions.json')) as Versions;
  if (!ISO.test(versions.frozen_version)) fail('versions.json: frozen_version is not YYYY-MM-DDTHH:MM:SSZ');
  const schemaSql = read('schema.sql');
  const baselineSql = read('baseline.sql');
  assertEmbeddable('contract/schema.sql', schemaSql);
  assertEmbeddable('contract/baseline.sql', baselineSql);
  assertNoPragma('contract/schema.sql', schemaSql);
  assertNoPragma('contract/baseline.sql', baselineSql);
  if (sha256(baselineSql) !== versions.baseline_sha256) {
    fail(`contract/baseline.sql is frozen: its sha256 is ${sha256(baselineSql)}, versions.json pins ${versions.baseline_sha256}`);
  }
  const knownExtras = JSON.parse(read('known-extras.json')) as KnownExtrasFile;
  const steps = readSteps(path.join(root, 'steps'), versions.frozen_version);
  if (steps.length === 0) {
    if (versions.baseline_version !== null) fail('versions.json: baseline_version is set, but contract/steps/ has no step');
    if (schemaSql !== baselineSql) {
      fail('contract/schema.sql differs from baseline.sql: until the first step exists the two are the same file');
    }
  } else if (versions.baseline_version !== steps[0].version) {
    fail(`versions.json: baseline_version must be the first step's version, ${steps[0].version}`);
  }
  const schemaVersion = steps.length ? steps[steps.length - 1].version : versions.frozen_version;
  const minReaderVersion = steps.reduce((m, s) => (s.minReaderVersion > m ? s.minReaderVersion : m), versions.frozen_version);

  // Check 5: every intermediate shape, the baseline's included (keyed by
  // FROZEN_VERSION: no step is at or below it, so shapeAt(FROZEN) is the baseline).
  const src = { baselineDdl: baselineSql, steps, paired: PAIRED_STEPS, knownExtras };
  const shapeSha256: Record<string, string> = {};
  for (const v of [versions.frozen_version, ...steps.map((s) => s.version)]) {
    try {
      shapeSha256[v] = fingerprintSha256(await buildShape(src, v));
    } catch (e) {
      // The first step must also give db_metadata the columns its stamp writes (S1).
      fail(`building shapeAt(${v}) on an empty baseline failed: ${(e as Error).message}`);
    }
  }
  // Check 4: fresh equals upgraded.
  const fresh = await fingerprintOfDdl(schemaSql);
  if (fingerprintSha256(fresh) !== shapeSha256[schemaVersion]) {
    const upgraded = new Set(fingerprintLines(await buildShape(src, schemaVersion)));
    const freshLines = new Set(fingerprintLines(fresh));
    const only = (a: Set<string>, b: Set<string>) => [...a].filter((x) => !b.has(x)).slice(0, 5);
    fail(
      'contract/schema.sql does not give the shape that baseline.sql plus every step gives\n' +
        `  only in schema.sql: ${only(freshLines, upgraded).join('\n    ')}\n` +
        `  only in baseline + steps: ${only(upgraded, freshLines).join('\n    ')}`,
    );
  }
  return {
    versions,
    schemaSql,
    baselineSql,
    knownExtras,
    steps,
    frozenVersion: versions.frozen_version,
    baselineVersion: versions.baseline_version,
    schemaVersion,
    minReaderVersion,
    shapeSha256,
  };
}

const HEADER =
  'GENERATED by contract/tools/generate.ts from contract/. Do not edit: change contract/ and run\n' +
  '//   bun contract/tools/generate.ts\n' +
  '// (plans/2026-12-15-contract-and-versions-design.md §4.2). The hash tests on both apps fail on a hand edit.';

/** A Swift string literal. */
function swiftString(s: string): string {
  let out = '"';
  for (const ch of s) {
    const c = ch.codePointAt(0)!;
    if (ch === '"') out += '\\"';
    else if (ch === '\\') out += '\\\\';
    else if (ch === '\n') out += '\\n';
    else if (ch === '\t') out += '\\t';
    else if (c < 0x20 || c === 0x7f) out += `\\u{${c.toString(16)}}`;
    else out += ch;
  }
  return out + '"';
}

/** A Swift raw multi-line literal holding `text` byte for byte. */
const swiftRaw = (text: string) => `#"""\n${text}\n"""#`;

const swiftStringArray = (xs: readonly string[], indent: string) =>
  xs.length === 0 ? '[]' : `[\n${xs.map((x) => `${indent}    ${swiftString(x)},`).join('\n')}\n${indent}]`;

export function renderSwift(c: Contract): string {
  const steps = c.steps.map((s) => {
    const body = s.kind === 'sql' ? `.sql(${swiftRaw(s.sql ?? '')})` : '.paired';
    return (
      `        ContractStep(version: ${swiftString(s.version)}, minReaderVersion: ${swiftString(s.minReaderVersion)},\n` +
      `                     foreignKeysOff: ${s.foreignKeysOff}, legacyAlterTable: ${s.legacyAlterTable},\n` +
      `                     summary: ${swiftString(s.summary)},\n` +
      `                     changesCounts: [${(s.changesCounts ?? []).map(swiftString).join(', ')}],\n` +
      `                     body: ${body}),`
    );
  });
  const shapes = Object.entries(c.shapeSha256).map(([v, h]) => `        ${swiftString(v)}: ${swiftString(h)},`);
  return `// ${HEADER}

import Foundation

extension Schema {
    /// The last version before the contract (§1.3): every existing file carries it or less.
    public static let frozenVersion = ${swiftString(c.frozenVersion)}
    /// The first contract step, the baseline upgrade; nil until it exists.
    public static let baselineVersion: String? = ${c.baselineVersion === null ? 'nil' : swiftString(c.baselineVersion)}
    /// SCHEMA_VERSION: the newest step's version (FROZEN_VERSION before any step). What this
    /// build stamps, and the newest floor it reads.
    public static let version = ${swiftString(c.schemaVersion)}
    /// What a fresh file's floor is: the highest min_reader_version any step declares.
    public static let minReaderVersion = ${swiftString(c.minReaderVersion)}

    /// contract/schema.sql, byte for byte: the DDL of a brand-new file.
    public static let ddl = ${swiftRaw(c.schemaSql)}
    public static let ddlSHA256 = ${swiftString(sha256(c.schemaSql))}
}

/// contract/baseline.sql, byte for byte: frozen at the first contract step, and what the
/// frozen GRDB list and the steps build from.
public enum BaselineSchema {
    public static let ddl = ${swiftRaw(c.baselineSql)}
    public static let sha256 = ${swiftString(sha256(c.baselineSql))}
}

extension ContractSteps {
    /// Every contract step, in version order (contract/steps/).
    public static let all: [ContractStep] = ${steps.length ? `[\n${steps.join('\n')}\n    ]` : '[]'}
}

/// CONTRACT_SHAPE_SHA256: for each step version (and FROZEN_VERSION, the baseline), the
/// sha256 of the shape fingerprint \`shapeAt(v)\` gives (§4.2 check 5).
public enum ContractShapes {
    public static let sha256: [String: String] = ${shapes.length ? `[\n${shapes.join('\n')}\n    ]` : '[:]'}
}

/// contract/known-extras.json (§6.5).
public enum ContractKnownExtras {
    public static let tables: [String] = ${swiftStringArray(c.knownExtras.tables, '    ')}
    public static let indexes: [String] = ${swiftStringArray(c.knownExtras.indexes, '    ')}
    public static let triggers: [String] = ${swiftStringArray(c.knownExtras.triggers, '    ')}
}
`;
}

const js = (v: unknown) => JSON.stringify(v);

export function renderTs(c: Contract): string {
  const steps = c.steps.map((s) => `  ${js(s)},`);
  return `// ${HEADER}

import type { ContractStep } from './contract-runner';

/** The last version before the contract (§1.3): every existing file carries it or less. */
export const FROZEN_VERSION = ${js(c.frozenVersion)};
/** The first contract step, the baseline upgrade; null until it exists. */
export const BASELINE_VERSION: string | null = ${js(c.baselineVersion)};
/** The newest step's version (FROZEN_VERSION before any step): what this build stamps, and the newest floor it reads. */
export const SCHEMA_VERSION = ${js(c.schemaVersion)};
/** A fresh file's floor: the highest min_reader_version any step declares. */
export const MIN_READER_VERSION = ${js(c.minReaderVersion)};

/** contract/schema.sql, byte for byte. */
export const CONTRACT_SCHEMA_DDL = ${js(c.schemaSql)};
export const CONTRACT_SCHEMA_SHA256 = ${js(sha256(c.schemaSql))};

/** contract/baseline.sql, byte for byte. */
export const BASELINE_DDL = ${js(c.baselineSql)};
export const BASELINE_SHA256 = ${js(sha256(c.baselineSql))};

/** Every contract step, in version order (contract/steps/). */
export const CONTRACT_STEPS: readonly ContractStep[] = [${steps.length ? `\n${steps.join('\n')}\n` : ''}];

/** sha256 of the shape fingerprint shapeAt(v) gives, per step version and FROZEN_VERSION (§4.2 check 5). */
export const CONTRACT_SHAPE_SHA256: Readonly<Record<string, string>> = ${js(c.shapeSha256)};

/** contract/known-extras.json (§6.5). */
export const KNOWN_EXTRAS = {
  tables: ${js(c.knownExtras.tables)},
  indexes: ${js(c.knownExtras.indexes)},
  triggers: ${js(c.knownExtras.triggers)},
} as const;
`;
}

async function main(): Promise<number> {
  const args = process.argv.slice(2);
  const check = args.includes('--check');
  const rootAt = args.indexOf('--root');
  const root = rootAt >= 0 ? path.resolve(args[rootAt + 1]) : CONTRACT;
  let contract: Contract;
  try {
    contract = await readContract(root);
  } catch (e) {
    if (e instanceof ContractError) {
      console.error(`generate: ${e.message}`);
      return 1;
    }
    throw e;
  }
  if (args.includes('--validate')) {
    console.log(JSON.stringify(contract.shapeSha256));
    return 0;
  }
  const outputs: [string, string][] = [
    [SWIFT_OUT, renderSwift(contract)],
    [TS_OUT, renderTs(contract)],
  ];
  if (check) {
    const stale = outputs.filter(([f, text]) => !fs.existsSync(f) || fs.readFileSync(f, 'utf8') !== text);
    if (stale.length) {
      for (const [f] of stale) console.error(`generate --check: ${path.relative(REPO_ROOT, f)} is stale`);
      console.error('Regenerate from contract/ with:  bun contract/tools/generate.ts');
      return 1;
    }
    console.log('generate --check: both generated copies match contract/.');
    return 0;
  }
  for (const [f, text] of outputs) fs.writeFileSync(f, text);
  console.log(`generate: wrote ${outputs.map(([f]) => path.relative(REPO_ROOT, f)).join(', ')}`);
  return 0;
}

if (import.meta.main) {
  main().then(
    (code) => process.exit(code),
    (e) => {
      console.error(e);
      process.exit(1);
    },
  );
}
