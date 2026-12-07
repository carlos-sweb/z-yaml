#!/usr/bin/env node
// Official yaml/yaml-test-suite conformance runner for z-yaml.
// Usage: node bench/compare/run_conformance.mjs [decoder_bin] [--verbose]

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const decoder = process.argv[2] || path.resolve('bench/compare/bin/zyaml_yamltest');
const verbose = process.argv.includes('--verbose');
const suiteDir = path.resolve('bench/compare/.deps/yaml-test-suite');

if (!fs.existsSync(suiteDir)) {
  console.error(`Missing ${suiteDir}; run bash bench/compare/prepare.sh first.`);
  process.exit(1);
}

function findCases(dir, out = []) {
  const entries = fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
  const hasInYaml = entries.some((e) => e.isFile() && e.name === 'in.yaml');
  if (hasInYaml) {
    out.push(dir);
    return out;
  }
  for (const e of entries) {
    if (e.isDirectory() && !e.name.startsWith('.') && e.name !== 'name' && e.name !== 'tags') {
      findCases(path.join(dir, e.name), out);
    }
  }
  return out;
}

function deepEqual(a, b) {
  if (a === b) return true;
  if (typeof a === 'number' && typeof b === 'number' && Number.isNaN(a) && Number.isNaN(b)) return true;
  if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a)) {
    if (a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) if (!deepEqual(a[i], b[i])) return false;
    return true;
  }
  const ka = Object.keys(a);
  const kb = Object.keys(b);
  if (ka.length !== kb.length) return false;
  for (const k of ka) {
    if (!Object.prototype.hasOwnProperty.call(b, k)) return false;
    if (!deepEqual(a[k], b[k])) return false;
  }
  return true;
}

// Parse concatenated JSON documents from `in.json` (yaml-test-suite puts one JSON value per YAML doc).
function parseJsonStream(text) {
  const docs = [];
  let i = 0;
  const n = text.length;
  while (i < n) {
    while (i < n && /\s/.test(text[i])) i++;
    if (i >= n) break;
    // Try progressively finding a balanced JSON boundary
    const start = i;
    const ch = text[i];
    if (ch === '{' || ch === '[') {
      let depth = 0;
      let inStr = false;
      let esc = false;
      while (i < n) {
        const c = text[i++];
        if (inStr) {
          if (esc) esc = false;
          else if (c === '\\') esc = true;
          else if (c === '"') inStr = false;
        } else {
          if (c === '"') inStr = true;
          else if (c === '{' || c === '[') depth++;
          else if (c === '}' || c === ']') {
            depth--;
            if (depth === 0) break;
          }
        }
      }
      docs.push(JSON.parse(text.slice(start, i)));
    } else if (ch === '"') {
      i++;
      let esc = false;
      while (i < n) {
        const c = text[i++];
        if (esc) esc = false;
        else if (c === '\\') esc = true;
        else if (c === '"') break;
      }
      docs.push(JSON.parse(text.slice(start, i)));
    } else {
      while (i < n && !/\s/.test(text[i])) i++;
      docs.push(JSON.parse(text.slice(start, i)));
    }
  }
  return docs;
}

const cases = findCases(suiteDir);
let validJsonPass = 0, validJsonFail = 0;
let validNoJsonPass = 0, validNoJsonFail = 0;
let invalidPass = 0, invalidFail = 0;
const failures = [];

for (const cdir of cases) {
  const id = path.relative(suiteDir, cdir);
  const yamlBytes = fs.readFileSync(path.join(cdir, 'in.yaml'));
  const isError = fs.existsSync(path.join(cdir, 'error'));
  const jsonPath = path.join(cdir, 'in.json');
  const hasJson = fs.existsSync(jsonPath);

  const res = spawnSync(decoder, [], { input: yamlBytes, timeout: 1000, maxBuffer: 8 * 1024 * 1024 });

  if (isError) {
    if (res.status !== 0 && !res.error) {
      invalidPass++;
    } else {
      invalidFail++;
      failures.push({ id, kind: 'invalid', detail: 'accepted invalid YAML' });
    }
  } else if (hasJson) {
    let expected;
    try {
      expected = parseJsonStream(fs.readFileSync(jsonPath, 'utf8'));
    } catch {
      continue;
    }
    if (res.status === 0 && !res.error) {
      try {
        const got = JSON.parse(res.stdout.toString('utf8'));
        if (deepEqual(got, expected)) {
          validJsonPass++;
        } else {
          validJsonFail++;
          failures.push({ id, kind: 'valid-json-mismatch', detail: `got=${JSON.stringify(got).slice(0, 120)} exp=${JSON.stringify(expected).slice(0, 120)}` });
        }
      } catch (e) {
        validJsonFail++;
        failures.push({ id, kind: 'valid-json-bad-out', detail: String(e) });
      }
    } else {
      validJsonFail++;
      failures.push({ id, kind: 'valid-json-err', detail: res.stderr.toString('utf8').trim() });
    }
  } else {
    // Valid YAML without JSON representation (e.g., non-string map keys, anchors-only, etc.)
    if (res.status === 0 && !res.error) {
      validNoJsonPass++;
    } else {
      validNoJsonFail++;
      failures.push({ id, kind: 'valid-nojson-err', detail: res.stderr.toString('utf8').trim() });
    }
  }
}

const totalValidJson = validJsonPass + validJsonFail;
const totalInvalid = invalidPass + invalidFail;
const totalAll = totalValidJson + validNoJsonPass + validNoJsonFail + totalInvalid;
const totalPass = validJsonPass + validNoJsonPass + invalidPass;

console.log(`yaml-test-suite conformance (${decoder}):`);
console.log(`  valid (with in.json): ${validJsonPass}/${totalValidJson} (${(100 * validJsonPass / Math.max(1, totalValidJson)).toFixed(1)}%)`);
console.log(`  valid (no in.json):   ${validNoJsonPass}/${validNoJsonPass + validNoJsonFail}`);
console.log(`  invalid (error):      ${invalidPass}/${totalInvalid} (${(100 * invalidPass / Math.max(1, totalInvalid)).toFixed(1)}%)`);
console.log(`  OVERALL:              ${totalPass}/${totalAll} (${(100 * totalPass / Math.max(1, totalAll)).toFixed(1)}%)`);

if (verbose && failures.length > 0) {
  console.log(`\nFirst ${Math.min(40, failures.length)} failures:`);
  for (const f of failures.slice(0, 40)) {
    console.log(`  [${f.kind}] ${f.id}: ${f.detail}`);
  }
}
