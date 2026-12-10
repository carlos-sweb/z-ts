#!/usr/bin/env node
// Official TypeScript conformance runner for z-ts.
//
// Evaluates z-ts against microsoft/TypeScript's `tests/cases/conformance/`
// using Node's native V8 parser (`vm.Script` / `vm.SourceTextModule`) and
// `module.stripTypeScriptTypes` as an objective syntax oracle.
//
// Usage:
//   node --experimental-vm-modules tools/conformance.mjs \
//     --suite /tmp/ts-conformance/tsc/testdata/tests/cases/conformance \
//     [--strip-only] [--limit N]

import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { spawnSync } from 'node:child_process';
import { stripTypeScriptTypes } from 'node:module';

const args = process.argv.slice(2);
function getArg(name, def = null) {
  const i = args.indexOf(name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : def;
}
const suiteDir = getArg('--suite', '/tmp/ts-conformance/tsc/testdata/tests/cases/conformance');
const stripOnly = args.includes('--strip-only');
const cliBin = getArg('--cli', path.resolve('zig-out/bin/zts-cli'));
const outDir = getArg('--out-dir', '/tmp/zts-conformance-out');

function walkTs(dir, base = dir, acc = []) {
  for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, ent.name);
    if (ent.isDirectory()) {
      walkTs(full, base, acc);
    } else if (ent.isFile() && ent.name.endsWith('.ts') && !ent.name.endsWith('.d.ts')) {
      acc.push({ rel: path.relative(base, full), full });
    }
  }
  return acc;
}

// Classify whether a conformance file is in scope or skipped (transparently counted).
function classifyFile(rel, src) {
  // Multi-file harness directives (`// @filename: ...`)
  if (/^\s*\/\/\s*@filename\s*:/im.test(src)) return 'multi_file';
  // Explicitly unsupported directives/features documented in z-run README
  if (/^\s*\/\/\s*@experimentalDecorators\s*:\s*true/im.test(src)) return 'experimental_decorators';
  if (/^\s*\/\/\s*@jsx\s*:/im.test(src)) return 'jsx_directive';
  if (/^\s*\/\/\s*@allowJs\s*:\s*true/im.test(src)) return 'allow_js';
  if (/^\s*\/\/\s*@module\s*:\s*(commonjs|amd|system|umd)\b/im.test(src)) return 'legacy_module_directive';
  // Legacy CJS TypeScript syntax (`import x = require(...)`, `export = ...`)
  if (/^\s*(?:export\s+)?import\s+\w+\s*=\s*require\s*\(/m.test(src)) return 'cjs_import_require';
  if (/^\s*export\s*=\s*/m.test(src)) return 'cjs_export_assign';
  // Directory-level out-of-scope suites
  const topDir = rel.split(path.sep)[0];
  if (topDir === 'jsx' || topDir === 'jsdoc' || topDir === 'salsa') return `dir_${topDir}`;

  // Use Node's own TypeScript parser as objective oracle for valid TS syntax:
  // - If Node strips cleanly -> valid erasable TS!
  // - If Node rejects with ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX -> valid non-erasable TS (enum/namespace/param-props);
  //   skip in `--strip-only`, keep in default transform mode!
  // - If Node rejects with syntax/parse error -> negative syntax test -> skip!
  try {
    const nodeJs = stripTypeScriptTypes(src, { mode: 'strip' });
    if (!isValidJs(nodeJs)) return 'invalid_js_syntax';
    return null; // eligible (erasable)
  } catch (e) {
    const code = e?.code || '';
    const msg = String(e?.message || '');
    if (code === 'ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX') {
      if (stripOnly) return 'non_erasable_in_strip_only';
      // Skip legacy `import A = B.C` alias (not supported) and parameter decorators `@dec`
      if (/import\s+\w+\s*=/.test(src)) return 'import_equals_alias';
      if (/\bexperimentalDecorators\b|@\w+\s*\(/.test(src) && /constructor\s*\([^)]*@/.test(src)) return 'param_decorator';
      return null; // eligible (transform: enum / namespace / param props)
    }
    return 'ts_syntax_error_test';
  }
}

function isValidJs(code) {
  try {
    new vm.Script(code);
    return true;
  } catch {
    try {
      new vm.SourceTextModule(code);
      return true;
    } catch {
      return false;
    }
  }
}

function getJsSyntaxError(code) {
  let err1 = null;
  try {
    new vm.Script(code);
    return null;
  } catch (e) {
    err1 = e;
  }
  try {
    new vm.SourceTextModule(code);
    return null;
  } catch (e2) {
    // Prefer module error if source looks like an ES module
    const isMod = /^\s*(import|export)\b/m.test(code);
    const err = isMod ? e2 : err1;
    return String(err?.message || err).split('\n')[0];
  }
}

const allFiles = walkTs(suiteDir).sort((a, b) => a.rel.localeCompare(b.rel));
const skipCounts = new Map();
const eligible = [];

for (const f of allFiles) {
  const src = fs.readFileSync(f.full, 'utf8');
  const skipReason = classifyFile(f.rel, src);
  if (skipReason) {
    skipCounts.set(skipReason, (skipCounts.get(skipReason) || 0) + 1);
  } else {
    eligible.push(f);
  }
}

// Run zts-cli in batch mode across all eligible files in a single process.
fs.rmSync(outDir, { recursive: true, force: true });
fs.mkdirSync(outDir, { recursive: true });

const batchInput = eligible.map((f) => `${f.rel}\t${f.full}`).join('\n') + '\n';
const cliArgs = ['--batch'];
if (stripOnly) cliArgs.push('--strip-only');
cliArgs.push(outDir);

const res = spawnSync(cliBin, cliArgs, {
  input: batchInput,
  encoding: 'utf8',
  maxBuffer: 64 * 1024 * 1024,
  timeout: 15000,
});
if (res.error?.code === 'ETIMEDOUT') {
  console.error('zts-cli timed out after 15s');
  process.exit(1);
}
if (res.status !== 0) {
  console.error('zts-cli failed:', res.stderr);
  process.exit(1);
}

let pass = 0;
let fail = 0;
let ztsErr = 0;
const byArea = new Map();
const failCauses = new Map();
const failSamples = new Map();

for (const line of res.stdout.split('\n')) {
  if (!line) continue;
  const parts = line.split('\t');
  const status = parts[0];
  const rel = parts[1];
  const area = rel.split(path.sep)[0];
  if (!byArea.has(area)) byArea.set(area, { pass: 0, fail: 0 });

  if (status === 'ERR') {
    ztsErr++;
    fail++;
    byArea.get(area).fail++;
    const cause = `zts:${parts[2]} ${parts[5] || ''}`.trim();
    failCauses.set(cause, (failCauses.get(cause) || 0) + 1);
    if (!failSamples.has(cause)) failSamples.set(cause, `${rel}:${parts[3]}:${parts[4]}`);
    continue;
  }

  const outPath = parts[2];
  const js = fs.readFileSync(outPath, 'utf8');
  const synErr = getJsSyntaxError(js);
  if (synErr === null) {
    pass++;
    byArea.get(area).pass++;
  } else {
    fail++;
    byArea.get(area).fail++;
    const cause = `js:${synErr}`;
    failCauses.set(cause, (failCauses.get(cause) || 0) + 1);
    if (!failSamples.has(cause)) failSamples.set(cause, rel);
  }
}

const totalSkipped = [...skipCounts.values()].reduce((a, b) => a + b, 0);
const pct = eligible.length ? ((pass / eligible.length) * 100).toFixed(2) : '0.00';

console.log(`=== z-ts Official TypeScript Conformance (${stripOnly ? 'strip-only' : 'transform'}) ===`);
console.log(`Total .ts files: ${allFiles.length}`);
console.log(`Skipped:         ${totalSkipped}`);
for (const [reason, count] of [...skipCounts.entries()].sort((a, b) => b[1] - a[1])) {
  console.log(`  - ${reason}: ${count}`);
}
console.log(`Eligible:        ${eligible.length}`);
console.log(`PASS:            ${pass} (${pct}%)`);
console.log(`FAIL:            ${fail} (zts errors: ${ztsErr}, JS syntax errors: ${fail - ztsErr})`);

console.log('\n=== Top FAIL causes ===');
for (const [cause, count] of [...failCauses.entries()].sort((a, b) => b[1] - a[1]).slice(0, 15)) {
  console.log(`  [${String(count).padStart(4)}] ${cause}   (e.g. ${failSamples.get(cause)})`);
}

console.log('\n=== Breakdown by conformance area (areas with FAIL > 0) ===');
for (const [area, st] of [...byArea.entries()].sort((a, b) => b[1].fail - a[1].fail)) {
  if (st.fail === 0) continue;
  const apct = ((st.pass / (st.pass + st.fail)) * 100).toFixed(1);
  console.log(`  ${area.padEnd(28)} ${String(st.pass).padStart(4)}/${String(st.pass + st.fail).padEnd(4)} (${apct}%)  FAIL=${st.fail}`);
}
