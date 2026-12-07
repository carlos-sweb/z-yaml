#!/usr/bin/env node
// Deterministic YAML 1.2 corpus generator for cross-engine benchmarking.
// Generates 6 representative YAML 1.2 files + manifest.json (size, exact DOM node count, sha256).

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const outDir = process.argv[2] || 'bench/compare/corpus';
fs.mkdirSync(outDir, { recursive: true });

function sha256(str) {
  return crypto.createHash('sha256').update(str, 'utf8').digest('hex').slice(0, 12);
}

// 1. k8s_manifest (~170 KB): Kubernetes-style Deployments/Services/ConfigMaps.
function genK8sManifest() {
  const lines = [
    '# Deterministic Kubernetes-style manifest corpus (YAML 1.2)',
    'apiVersion: apps/v1',
    'kind: DeploymentList',
    'metadata:',
    '  name: prod-cluster',
    '  namespace: core-platform',
    'items:',
  ];
  let nodes = 1; // root map
  nodes += 2; // apiVersion, kind
  nodes += 1 + 2; // metadata map + 2 scalars
  nodes += 1; // items seq

  const N = 140;
  for (let i = 0; i < N; i++) {
    lines.push(
      `  - name: svc-${i}`,
      `    replicas: ${(i % 5) + 1}`,
      `    enabled: ${i % 2 === 0 ? 'true' : 'false'}`,
      `    image: "registry.internal.io/platform/svc-${i}:v1.${i % 12}.${i % 7}"`,
      `    labels:`,
      `      app: svc-${i}`,
      `      tier: ${i % 3 === 0 ? 'frontend' : i % 3 === 1 ? 'backend' : 'worker'}`,
      `      version: "1.${i % 10}"`,
      `    ports:`,
      `      - containerPort: ${8000 + i}`,
      `        protocol: TCP`,
      `      - containerPort: ${9000 + i}`,
      `        protocol: UDP`,
      `    env:`,
      `      - name: LOG_LEVEL`,
      `        value: info`,
      `      - name: MAX_CONNS`,
      `        value: "${100 + i * 10}"`,
      `      - name: FEATURE_FLAG`,
      `        value: ${i % 4 === 0 ? 'null' : '"enabled"'}`,
      `    resources:`,
      `      limits:`,
      `        cpu: "500m"`,
      `        memory: "256Mi"`,
      `      requests:`,
      `        cpu: "100m"`,
      `        memory: "64Mi"`,
    );
    // item map (1) + name, replicas, enabled, image (4)
    // + labels map (1) + 3 scalars
    // + ports seq (1) + 2*(map 1 + 2 scalars = 3) = 7
    // + env seq (1) + 3*(map 1 + 2 scalars = 3) = 10
    // + resources map (1) + limits map (1) + 2 + requests map (1) + 2 = 7
    nodes += 1 + 4 + 4 + 7 + 10 + 7; // = 33 per item
  }
  return { text: lines.join('\n') + '\n', nodes };
}

// 2. github_actions (~150 KB): CI/CD workflows with literal | and folded > block scalars.
function genGithubActions() {
  const lines = [
    '# Deterministic GitHub Actions CI workflow corpus with block scalars (YAML 1.2)',
    'name: Release Pipeline',
    'on:',
    '  push:',
    '    branches: [main, release]',
    '  pull_request:',
    '    branches: [main]',
    'jobs:',
  ];
  // root(1) + name(1) + on(1) + push(1) + branches(1+2=3) + pull_request(1) + branches(1+1=2) + jobs(1) = 11
  let nodes = 11;

  const N = 120;
  for (let i = 0; i < N; i++) {
    lines.push(
      `  job_${i}:`,
      `    runs-on: ubuntu-latest`,
      `    timeout-minutes: ${15 + (i % 45)}`,
      `    continue-on-error: ${i % 5 === 0 ? 'true' : 'false'}`,
      `    description: >`,
      `      Build and verify service module ${i} across Linux`,
      `      and macOS targets with strict lint checks.`,
      `    steps:`,
      `      - name: Checkout ${i}`,
      `        uses: actions/checkout@v4`,
      `      - name: Build and test ${i}`,
      `        run: |`,
      `          set -euo pipefail`,
      `          echo "Building module ${i}..."`,
      `          zig build test -Doptimize=ReleaseSafe`,
      `          echo "Module ${i} passed!"`,
      `      - name: Package ${i}`,
      `        run: |`,
      `          mkdir -p dist/mod_${i}`,
      `          cp zig-out/bin/app dist/mod_${i}/app`,
      `          sha256sum dist/mod_${i}/app > dist/mod_${i}/checksum.txt`,
    );
    // job map(1) + runs-on, timeout, continue, description (4)
    // + steps seq(1) + 3*(map 1 + 2 scalars = 3) = 10
    nodes += 1 + 4 + 10; // = 15 per job
  }
  return { text: lines.join('\n') + '\n', nodes };
}

// 3. docker_compose (~120 KB): Services, networks, volumes, flow arrays & strings.
function genDockerCompose() {
  const lines = [
    '# Deterministic docker-compose corpus (YAML 1.2)',
    'version: "3.9"',
    'services:',
  ];
  let nodes = 1 + 1 + 1; // root + version + services map

  const N = 180;
  for (let i = 0; i < N; i++) {
    lines.push(
      `  service_${i}:`,
      `    image: "ghcr.io/org/service-${i}:2.${i % 10}.0"`,
      `    restart: always`,
      `    ports: ["${8000 + i}:8080", "${9000 + i}:9090"]`,
      `    depends_on: [postgres, redis, nats]`,
      `    environment:`,
      `      NODE_ENV: production`,
      `      SERVICE_ID: ${i}`,
      `      API_URL: "https://api.example.com/v1/svc/${i}#health"`,
      `      DEBUG: false`,
      `    volumes:`,
      `      - "/var/data/svc_${i}:/app/data"`,
      `      - "/etc/certs:/app/certs:ro"`,
    );
    // service map(1) + image, restart (2)
    // + ports seq(1+2=3) + depends_on seq(1+3=4)
    // + environment map(1+4=5) + volumes seq(1+2=3)
    nodes += 1 + 2 + 3 + 4 + 5 + 3; // = 18 per service
  }
  return { text: lines.join('\n') + '\n', nodes };
}

// 4. openapi_spec (~180 KB): Deeply structured OpenAPI-like schema document.
function genOpenApiSpec() {
  const lines = [
    '# Deterministic OpenAPI-shaped schema corpus (YAML 1.2)',
    'openapi: "3.1.0"',
    'info:',
    '  title: Platform Core API',
    '  version: "2.4.0"',
    'paths:',
  ];
  let nodes = 1 + 1 + (1 + 2) + 1; // root + openapi + info(3) + paths(1) = 6

  const N = 160;
  for (let i = 0; i < N; i++) {
    lines.push(
      `  "/v1/resources/item_${i}":`,
      `    get:`,
      `      operationId: getItem${i}`,
      `      summary: "Fetch resource item ${i}"`,
      `      deprecated: ${i % 10 === 0 ? 'true' : 'false'}`,
      `      tags: [resources, v1, "group-${i % 8}"]`,
      `      parameters:`,
      `        - name: id`,
      `          in: path`,
      `          required: true`,
      `          schema: {type: string, minLength: 1, maxLength: 64}`,
      `        - name: limit`,
      `          in: query`,
      `          required: false`,
      `          schema: {type: integer, minimum: 1, maximum: 500}`,
      `      responses:`,
      `        "200":`,
      `          description: OK`,
      `        "404":`,
      `          description: Not Found`,
    );
    // path map(1) + get map(1) + opId, summary, deprecated (3) + tags seq(1+3=4)
    // + parameters seq(1) + 2*(map 1 + name, in, required (3) + schema map(1+3=4) = 8) = 17
    // + responses map(1) + "200" map(1+1=2) + "404" map(1+1=2) = 5
    nodes += 1 + 1 + 3 + 4 + 17 + 5; // = 31 per path
  }
  return { text: lines.join('\n') + '\n', nodes };
}

// 5. numbers_and_flow (~180 KB): Dense numeric arrays & flow maps.
function genNumbersAndFlow() {
  const lines = [
    '# Deterministic numeric and flow collections corpus (YAML 1.2)',
    'dataset: telemetry-v2',
    'rows:',
  ];
  let nodes = 1 + 1 + 1; // root + dataset + rows seq

  const N = 450;
  for (let i = 0; i < N; i++) {
    const f1 = ((i * 37) % 1000 / 100.0 + 0.125).toFixed(3);
    const f2 = (((i * 91) % 500) / 10.0 - 25.5).toFixed(2);
    const sci = `${(i % 9) + 1}.${(i * 7) % 100}e${(i % 7) - 3}`;
    lines.push(
      `  - {id: ${i}, ok: ${i % 2 === 0 ? 'true' : 'false'}, err: ${i % 7 === 0 ? 'null' : '0'}, vals: [${i}, ${-i * 3}, ${i * 1000 + 7}, ${f1}, ${f2}, ${sci}, ${i + 1}, ${i + 2}, ${i + 3}, ${i + 4}]}`,
    );
    // row map(1) + id, ok, err (3) + vals seq(1 + 10 = 11) = 15
    nodes += 15;
  }
  return { text: lines.join('\n') + '\n', nodes };
}

// 6. small_config (~320 B): Typical small config file for pure latency measurement.
function genSmallConfig() {
  const text = [
    'name: z-yaml-demo',
    'version: "1.0.0"',
    'debug: false',
    'server:',
    '  host: 127.0.0.1',
    '  port: 8080',
    '  timeout: 30.5',
    '  tls: true',
    'features:',
    '  - simd',
    '  - yaml-1.2',
    '  - fast',
    'limits: {max_conns: 1024, retries: 3}',
    'notes: null',
    '',
  ].join('\n');
  // root(1) + name, version, debug (3)
  // + server(1) + host, port, timeout, tls (4)
  // + features(1) + 3 = 4
  // + limits(1) + 2 = 3
  // + notes(1)
  // total = 1 + 3 + 5 + 4 + 3 + 1 = 17
  return { text, nodes: 17 };
}

const generators = {
  k8s_manifest: genK8sManifest,
  github_actions: genGithubActions,
  docker_compose: genDockerCompose,
  openapi_spec: genOpenApiSpec,
  numbers_and_flow: genNumbersAndFlow,
  small_config: genSmallConfig,
};

const manifest = { cases: {} };
for (const [id, fn] of Object.entries(generators)) {
  const { text, nodes } = fn();
  const filePath = path.join(outDir, `${id}.yaml`);
  fs.writeFileSync(filePath, text, 'utf8');
  const bytes = Buffer.byteLength(text, 'utf8');
  const hash = sha256(text);
  manifest.cases[id] = { bytes, nodes, sha256: hash };
  console.log(`${id.padEnd(20)} ${String(bytes).padStart(8)} B  nodes=${String(nodes).padStart(8)}  sha256=${hash}`);
}
fs.writeFileSync(path.join(outDir, 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n');
