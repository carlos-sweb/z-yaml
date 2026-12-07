#!/usr/bin/env node
// Interleaved cross-engine YAML benchmark runner & reporter for z-yaml.
// Usage: node bench/compare/run.mjs [rounds=5] [out_json]

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';

const rounds = Number(process.argv[2] || 5);
const outJson = process.argv[3] || 'bench/compare/raw/results.json';
const cmpDir = path.resolve('bench/compare');
const binDir = path.join(cmpDir, 'bin');
const corpusDir = path.join(cmpDir, 'corpus');

const CASE_IDS = [
  'k8s_manifest',
  'github_actions',
  'docker_compose',
  'openapi_spec',
  'numbers_and_flow',
  'small_config',
];

const ENGINES = [
  { id: 'zyaml_doc',   label: 'zyaml_doc', cmd: path.join(binDir, 'zyaml_xbench'),    args: [corpusDir, '--mode', 'doc'] },
  { id: 'zyaml_gpa',   label: 'zyaml_gpa', cmd: path.join(binDir, 'zyaml_xbench'),    args: [corpusDir, '--mode', 'gpa'] },
  { id: 'zyaml_arena', label: 'zyaml_arn', cmd: path.join(binDir, 'zyaml_xbench'),    args: [corpusDir, '--mode', 'arena'] },
  { id: 'libyaml',     label: 'libyaml',   cmd: path.join(binDir, 'libyaml_bench'),   args: [corpusDir] },
  { id: 'rapidyaml',   label: 'rapidyaml', cmd: path.join(binDir, 'rapidyaml_bench'), args: [corpusDir] },
  { id: 'yaml_rs',     label: 'yaml_rs',   cmd: path.join(binDir, 'yaml_rs_bench'),   args: [corpusDir] },
  { id: 'go_yaml',     label: 'go_yaml',   cmd: path.join(binDir, 'go_yaml_bench'),   args: [corpusDir] },
];

const manifest = JSON.parse(fs.readFileSync(path.join(corpusDir, 'manifest.json'), 'utf8'));
const versions = {};
const samples = {};
for (const e of ENGINES) {
  samples[e.id] = {};
  for (const cid of CASE_IDS) {
    samples[e.id][cid] = {
      parse_mbps: [], parse_ns: [], stringify_mbps: [], stringify_ns: [],
      stringify_bytes: null, checksum: null,
    };
  }
}

for (let r = 0; r < rounds; r++) {
  const order = ENGINES.map((_, idx) => ENGINES[(idx + r) % ENGINES.length]);
  for (const eng of order) {
    const raw = execFileSync(eng.cmd, eng.args, { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
    const parsed = JSON.parse(raw);
    versions[eng.id] = parsed.version;
    for (const cid of CASE_IDS) {
      const c = parsed.cases[cid];
      const expectedNodes = manifest.cases[cid].nodes;
      if (c.checksum !== null && c.checksum !== expectedNodes) {
        throw new Error(`Checksum mismatch: ${eng.id} on ${cid}: got ${c.checksum}, expected ${expectedNodes}`);
      }
      const bucket = samples[eng.id][cid];
      if (c.parse_mbps !== null) {
        bucket.parse_mbps.push(c.parse_mbps);
        bucket.parse_ns.push(c.parse_ns);
      }
      if (c.stringify_mbps !== null) {
        bucket.stringify_mbps.push(c.stringify_mbps);
        bucket.stringify_ns.push(c.stringify_ns);
        bucket.stringify_bytes = c.stringify_bytes;
      }
      bucket.checksum = c.checksum;
    }
  }
  process.stderr.write(`round ${r + 1}/${rounds} done (all checksums verified)\n`);
}

function summarize(arr, higherIsBetter) {
  if (!arr.length) return null;
  const sorted = [...arr].sort((a, b) => a - b);
  return {
    best: higherIsBetter ? sorted[sorted.length - 1] : sorted[0],
    median: sorted[Math.floor(sorted.length / 2)],
    min: sorted[0],
    max: sorted[sorted.length - 1],
    n: sorted.length,
  };
}

const summary = {};
for (const e of ENGINES) {
  summary[e.id] = {};
  for (const cid of CASE_IDS) {
    const b = samples[e.id][cid];
    summary[e.id][cid] = {
      bytes: manifest.cases[cid].bytes,
      nodes: manifest.cases[cid].nodes,
      stringify_bytes: b.stringify_bytes,
      parse_mbps: summarize(b.parse_mbps, true),
      parse_ns: summarize(b.parse_ns, false),
      stringify_mbps: summarize(b.stringify_mbps, true),
      stringify_ns: summarize(b.stringify_ns, false),
    };
  }
}

fs.mkdirSync(path.dirname(outJson), { recursive: true });
fs.writeFileSync(outJson, JSON.stringify({
  generated: new Date().toISOString(),
  rounds,
  cpu: os.cpus()[0]?.model || 'unknown',
  versions,
  manifest: manifest.cases,
  summary,
}, null, 2) + '\n');

const fmtM = (obj) => obj ? obj.best.toFixed(1).padStart(9) : '      n/a';
const fmtN = (obj) => obj ? obj.best.toFixed(0).padStart(9) : '      n/a';
const header = 'case'.padEnd(20) + ' ' + ENGINES.map((e) => e.label.padStart(9)).join(' ');
const rule = '-'.repeat(header.length);

console.log(`\n=== PARSE Throughput (MB/s, best of ${rounds} interleaved rounds) ===`);
console.log(header);
console.log(rule);
for (const cid of CASE_IDS) {
  const cols = ENGINES.map((e) => fmtM(summary[e.id][cid].parse_mbps)).join(' ');
  console.log(`${cid.padEnd(20)} ${cols}`);
}

console.log(`\n=== STRINGIFY Throughput (MB/s, best of ${rounds} interleaved rounds) ===`);
console.log(header);
console.log(rule);
for (const cid of CASE_IDS) {
  const cols = ENGINES.map((e) => fmtM(summary[e.id][cid].stringify_mbps)).join(' ');
  console.log(`${cid.padEnd(20)} ${cols}`);
}

console.log(`\n=== small_config Latency (ns/op, best of ${rounds} rounds; lower is better) ===`);
console.log(header);
console.log(rule);
console.log(`${'parse_ns'.padEnd(20)} ${ENGINES.map((e) => fmtN(summary[e.id].small_config.parse_ns)).join(' ')}`);
console.log(`${'stringify_ns'.padEnd(20)} ${ENGINES.map((e) => fmtN(summary[e.id].small_config.stringify_ns)).join(' ')}`);
console.log(`\nSaved JSON report to ${outJson}`);
