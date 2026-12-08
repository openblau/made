/*
 * Full performance benchmark for workers/rendezvous (Cloudflare Worker + 3 SQLite DOs).
 *
 * Measures:
 *   1. Bundled Worker size (esbuild unminified & minified, raw / gzip -9 / brotli -q 11)
 *   2. Exact wire payload sizes (signaling JSON, WS control frames, APNs Live Activity JSON vs 4KB limit)
 *   3. Live Miniflare/workerd latency & throughput via opt-in Vitest harness:
 *      - GET /healthz, POST /register, POST /get-peer
 *      - WebSocket /room/:code relay (64B, 4KB, 64KB frames) + DO alarm storage write count
 *      - BuildActivityRoom register/update/end + ES256 JWT signing latency
 *
 * Usage:
 *   node workers/rendezvous/scripts/benchmark.mjs [--output /path/to/report.json]
 */
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants as zlibConstants, gzipSync } from 'node:zlib';

const workerRoot = fileURLToPath(new URL('..', import.meta.url));
const repoRoot = fileURLToPath(new URL('../../..', import.meta.url));

function parseArgs(argv) {
  let output = null;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--output' && i + 1 < argv.length) {
      output = argv[i + 1];
      i += 1;
    }
  }
  return { output };
}

function round(value) {
  return Math.round(value * 10000) / 10000;
}

function compressSizes(buffer) {
  return {
    raw: buffer.length,
    gzip: gzipSync(buffer, { level: 9 }).length,
    brotli: brotliCompressSync(buffer, {
      params: { [zlibConstants.BROTLI_PARAM_QUALITY]: 11 },
    }).length,
  };
}

function addMetric(metrics, key, value, unit, category, description, details = undefined, direction = 'lower_is_better') {
  metrics[key] = {
    value: round(value),
    unit,
    direction,
    suite: 'rendezvous',
    category,
    description,
    ...(details ? { details } : {}),
  };
}

async function bundleWorkerSize(minify) {
  const esbuildPath = join(repoRoot, 'node_modules/.bin/esbuild');
  const args = [
    join(workerRoot, 'src/index.ts'),
    '--bundle',
    '--format=esm',
    '--platform=neutral',
    '--external:cloudflare:workers',
    '--target=es2022',
    ...(minify ? ['--minify'] : []),
  ];
  const res = spawnSync(esbuildPath, args, { cwd: workerRoot, maxBuffer: 16 * 1024 * 1024 });
  if (res.status !== 0) {
    throw new Error(`esbuild failed: ${res.stderr?.toString('utf8')}`);
  }
  return compressSizes(res.stdout);
}

const { output } = parseArgs(process.argv.slice(2));
const metrics = {};

// 1. Worker bundle size
const unminified = await bundleWorkerSize(false);
const minified = await bundleWorkerSize(true);
addMetric(metrics, 'rendezvous.bundle.unminified_raw_bytes', unminified.raw, 'bytes', 'Worker Bundle Size', 'Unminified rendezvous Worker ESM bundle size', unminified);
addMetric(metrics, 'rendezvous.bundle.minified_raw_bytes', minified.raw, 'bytes', 'Worker Bundle Size', 'Minified rendezvous Worker ESM bundle raw bytes', minified);
addMetric(metrics, 'rendezvous.bundle.minified_gzip_bytes', minified.gzip, 'bytes', 'Worker Bundle Size', 'Minified rendezvous Worker ESM bundle gzip -9 bytes (vs 1 MiB Cloudflare free limit)', {
  ...minified,
  limit_bytes: 1_048_576,
  limit_utilization_pct: round((minified.gzip / 1_048_576) * 100),
});

// 2. Exact deterministic wire payloads
const sampleRegister = JSON.stringify({
  token: 'ABCDEFGH0123456789abcdef0123456789abcdef',
  publicKey: Buffer.alloc(32, 7).toString('base64'),
  port: 41234,
});
const samplePeerReply = JSON.stringify({
  publicKey: Buffer.alloc(32, 9).toString('base64'),
  ip: '203.0.113.10',
  port: 41234,
});
const sampleApnsUpdate = JSON.stringify({
  aps: {
    timestamp: 1765000000,
    event: 'update',
    'stale-date': 1765000120,
    'content-state': {
      status: 'in_progress',
      startedAt: 1764999940,
      checkedAt: 1765000000,
    },
  },
});
const sampleApnsEnd = JSON.stringify({
  aps: {
    timestamp: 1765000100,
    event: 'end',
    'dismissal-date': 1765001000,
    'content-state': {
      status: 'completed',
      conclusion: 'success',
      startedAt: 1764999940,
      finishedAt: 1765000100,
      checkedAt: 1765000100,
    },
  },
});
addMetric(metrics, 'rendezvous.wire.register_request_bytes', Buffer.byteLength(sampleRegister), 'bytes', 'Rendezvous Wire Size', 'POST /register JSON request bytes');
addMetric(metrics, 'rendezvous.wire.peer_response_bytes', Buffer.byteLength(samplePeerReply), 'bytes', 'Rendezvous Wire Size', 'POST /register & /get-peer IPv4 JSON response bytes');
addMetric(metrics, 'rendezvous.wire.apns_update_payload_bytes', Buffer.byteLength(sampleApnsUpdate), 'bytes', 'Rendezvous Wire Size', 'APNs Live Activity update JSON payload bytes (limit: 4,096 B)', {
  limit_bytes: 4096,
  utilization_pct: round((Buffer.byteLength(sampleApnsUpdate) / 4096) * 100),
});
addMetric(metrics, 'rendezvous.wire.apns_end_payload_bytes', Buffer.byteLength(sampleApnsEnd), 'bytes', 'Rendezvous Wire Size', 'APNs Live Activity end JSON payload bytes (limit: 4,096 B)', {
  limit_bytes: 4096,
  utilization_pct: round((Buffer.byteLength(sampleApnsEnd) / 4096) * 100),
});

// 3. Run live Miniflare / workerd Vitest benchmark harness
const vitestCandidates = [
  join(workerRoot, 'node_modules/.bin/vitest'),
  join(repoRoot, 'node_modules/.bin/vitest'),
];
const vitestBin = vitestCandidates.find((candidate) => existsSync(candidate)) ?? 'vitest';
const childEnv = { ...process.env, WRANGLER_LOG_PATH: '/tmp/made-wrangler-bench.log' };
delete childEnv.PWD;
const res = spawnSync(
  vitestBin,
  ['run', '--config', 'vitest.benchmark.config.ts'],
  {
    cwd: workerRoot,
    env: childEnv,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  },
);
if (res.error) {
  throw res.error;
}
if (res.status !== 0) {
  process.stderr.write(res.stdout ?? '');
  process.stderr.write(res.stderr ?? '');
  throw new Error(`Rendezvous runtime benchmark failed with exit ${res.status}`);
}
const marker = 'MADE_RENDEZVOUS_BENCH_JSON:';
const combined = `${res.stdout ?? ''}\n${res.stderr ?? ''}`;
const markerLine = combined.split('\n').find((line) => line.includes(marker));
if (!markerLine) {
  throw new Error('Rendezvous runtime benchmark did not emit MADE_RENDEZVOUS_BENCH_JSON');
}
const runtimeSummary = JSON.parse(markerLine.slice(markerLine.indexOf(marker) + marker.length));
for (const [key, entry] of Object.entries(runtimeSummary.metrics ?? {})) {
  metrics[key] = entry;
}

const report = {
  version: 1,
  suite: 'rendezvous',
  bundle: { unminified, minified },
  runtime: runtimeSummary,
  metrics,
};

const json = `${JSON.stringify(report, null, 2)}\n`;
if (output) {
  await mkdir(dirname(output), { recursive: true });
  await writeFile(output, json, 'utf8');
} else {
  process.stdout.write(json);
}
