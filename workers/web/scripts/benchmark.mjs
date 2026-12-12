/*
 * Full performance benchmark for workers/web (Astro + Cloudflare Static Assets).
 *
 * Measures:
 *   - Astro build duration (ms)
 *   - Every emitted asset category in dist/ with exact raw, gzip -9, and brotli -q 11 bytes
 *   - HTML inline QR SVG overhead
 *   - Reachable JS module graph (initial, deferred, unreferenced dead React client)
 *   - Visitor transfer payloads (critical path light/dark, deferred idle, full scroll light/dark)
 *   - Budget utilization % against workers/web/scripts/check-build-size.mjs
 *   - Headless Three.js cockpit scene init latency (ms)
 *
 * Usage:
 *   node workers/web/scripts/benchmark.mjs [--skip-build] [--output /path/to/report.json]
 */
import { spawnSync } from 'node:child_process';
import { mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
import { dirname, extname, join, relative } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants as zlibConstants, gzipSync } from 'node:zlib';
import { analyzeScripts, isGlassScript } from './script-graph.mjs';

const webRoot = fileURLToPath(new URL('..', import.meta.url));
const distDir = join(webRoot, 'dist');
const base = '/made';

function parseArgs(argv) {
  let skipBuild = false;
  let output = null;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--skip-build') skipBuild = true;
    else if (argv[i] === '--output' && i + 1 < argv.length) {
      output = argv[i + 1];
      i += 1;
    }
  }
  return { skipBuild, output };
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

async function listFiles(directory) {
  const results = [];
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    const full = join(directory, entry.name);
    if (entry.isDirectory()) results.push(...await listFiles(full));
    else results.push(full);
  }
  return results.sort();
}

function sumSizes(items) {
  return items.reduce(
    (acc, item) => ({
      count: acc.count + 1,
      raw: acc.raw + item.raw,
      gzip: acc.gzip + item.gzip,
      brotli: acc.brotli + item.brotli,
    }),
    { count: 0, raw: 0, gzip: 0, brotli: 0 },
  );
}

function addMetric(metrics, key, value, unit, category, description, details = undefined, direction = 'lower_is_better') {
  metrics[key] = {
    value: round(value),
    unit,
    direction,
    suite: 'web',
    category,
    description,
    ...(details ? { details } : {}),
  };
}

const { skipBuild, output } = parseArgs(process.argv.slice(2));
const metrics = {};

let astroBuildMs = null;
if (!skipBuild) {
  const buildStart = performance.now();
  const res = spawnSync('bun', ['run', 'build'], {
    cwd: webRoot,
    env: { ...process.env, ASTRO_TELEMETRY_DISABLED: '1' },
    encoding: 'utf8',
  });
  astroBuildMs = performance.now() - buildStart;
  if (res.status !== 0) {
    process.stderr.write(res.stdout ?? '');
    process.stderr.write(res.stderr ?? '');
    process.exit(res.status ?? 1);
  }
  addMetric(
    metrics,
    'web.build.total_ms',
    astroBuildMs,
    'ms',
    'Web Build Speed',
    'Full workers/web build (astro build + size check + headers check + worker asset prep)',
  );
}

const allFiles = await listFiles(distDir);
const scriptGraph = await analyzeScripts(distDir, base);
const scriptGroupByRel = new Map();
for (const [groupName, group] of [
  ['initial', scriptGraph.initial],
  ['deferred', scriptGraph.deferred],
  ['unreferenced', scriptGraph.unreferenced],
]) {
  for (const item of group.files) {
    const rel = item.url.replace(/^\/made\//, '');
    scriptGroupByRel.set(rel, groupName === 'deferred' && isGlassScript(item.url) ? 'glass' : groupName);
  }
}

const fileRecords = [];
const byRel = new Map();
for (const fullPath of allFiles) {
  const rel = relative(distDir, fullPath).split('\\').join('/');
  const buffer = await readFile(fullPath);
  const measured = compressSizes(buffer);
  const ext = extname(rel).toLowerCase();
  let category = 'other';
  if (ext === '.html') category = 'html';
  else if (ext === '.css') category = 'css';
  else if (ext === '.js' || ext === '.mjs') category = `js_${scriptGroupByRel.get(rel) ?? 'other'}`;
  else if (ext === '.woff2' || ext === '.woff') category = 'fonts';
  else if (rel.startsWith('screenshots/cockpit/') && ext === '.png') category = 'cockpit_screenshots';
  else if (rel.startsWith('apps/') && ext === '.webp') category = 'app_webp';
  else if (ext === '.jpg' || ext === '.jpeg' || ext === '.png' || ext === '.webp' || ext === '.svg') category = 'other_images';

  const rec = { rel, category, ...measured };
  fileRecords.push(rec);
  byRel.set(rel, { ...rec, buffer });
}

const categories = [
  'html',
  'css',
  'js_initial',
  'js_deferred',
  'js_glass',
  'js_unreferenced',
  'fonts',
  'app_webp',
  'cockpit_screenshots',
  'other_images',
  'other',
];
const categoryTotals = {};
for (const cat of categories) {
  categoryTotals[cat] = sumSizes(fileRecords.filter((item) => item.category === cat));
}
const distTotal = sumSizes(fileRecords);

// Inspect primary HTML for inline SVG (QR codes) overhead
const indexHtml = byRel.get('index.html');
let inlineSvgBytes = 0;
let inlineSvgCount = 0;
if (indexHtml) {
  const text = indexHtml.buffer.toString('utf8');
  for (const match of text.matchAll(/<svg\b[\s\S]*?<\/svg>/gi)) {
    inlineSvgCount += 1;
    inlineSvgBytes += Buffer.byteLength(match[0], 'utf8');
  }
}

// Compute single-visit transfer payloads (single theme: light or dark)
function sumFiles(rels) {
  const items = rels.map((rel) => byRel.get(rel)).filter(Boolean);
  return sumSizes(items);
}

const initialJsRels = fileRecords.filter((f) => f.category === 'js_initial').map((f) => f.rel);
const deferredJsRels = fileRecords.filter((f) => f.category === 'js_deferred' || f.category === 'js_glass').map((f) => f.rel);
const cssRels = fileRecords.filter((f) => f.category === 'css').map((f) => f.rel);
const latinFontRel = fileRecords.find((f) => f.category === 'fonts' && f.rel.includes('latin-wght'))?.rel;
const lazyIconRels = ['apps/Copilot.webp', 'apps/Walkie.webp', 'apps/Trigger.webp', 'apps/Drone.webp'];

function themeTransfer(theme) {
  const hero = `screenshots/cockpit/cockpit-workspace-${theme}.png`;
  const criticalRels = [
    'index.html',
    ...cssRels,
    ...initialJsRels,
    ...(latinFontRel ? [latinFontRel] : []),
    'apps/Pilot.webp',
    'pilot-sky.webp',
    hero,
    'favicon.svg',
  ];
  const screenshotRels = fileRecords
    .filter((f) => f.category === 'cockpit_screenshots' && f.rel !== hero && f.rel.endsWith(`-${theme}.png`))
    .map((f) => f.rel);
  const critical = sumFiles(criticalRels);
  const deferredJs = sumFiles(deferredJsRels);
  const lazyMedia = sumFiles([...lazyIconRels, ...screenshotRels, 'pilot-cockpit.webp', 'pilot-gauges.webp', 'pilot-terrain.webp']);
  const fullScroll = {
    count: critical.count + deferredJs.count + lazyMedia.count,
    raw: critical.raw + deferredJs.raw + lazyMedia.raw,
    gzip: critical.gzip + deferredJs.gzip + lazyMedia.gzip,
    brotli: critical.brotli + deferredJs.brotli + lazyMedia.brotli,
  };
  return { critical, deferredJs, lazyMedia, fullScroll };
}

const lightTransfer = themeTransfer('light');
const darkTransfer = themeTransfer('dark');

// Record canonical flat metrics
addMetric(metrics, 'web.dist.total_raw_bytes', distTotal.raw, 'bytes', 'Web Dist Footprint', 'Total uncompressed workers/web/dist/ footprint', distTotal);
addMetric(metrics, 'web.dist.total_brotli_bytes', distTotal.brotli, 'bytes', 'Web Dist Footprint', 'Total Brotli-11 compressed workers/web/dist/ footprint', distTotal);
if (indexHtml) {
  addMetric(metrics, 'web.html.page_raw_bytes', indexHtml.raw, 'bytes', 'Web Critical Path', 'Single landing HTML page raw bytes (includes inline QR SVGs)', {
    raw: indexHtml.raw,
    gzip: indexHtml.gzip,
    brotli: indexHtml.brotli,
    inline_svg_count: inlineSvgCount,
    inline_svg_bytes: inlineSvgBytes,
    inline_svg_share_pct: round((inlineSvgBytes / Math.max(1, indexHtml.raw)) * 100),
  });
}
addMetric(metrics, 'web.css.raw_bytes', categoryTotals.css.raw, 'bytes', 'Web Critical Path', 'Stylesheet raw bytes (budget: 35,000 B)', {
  ...categoryTotals.css,
  budget_raw: 35_000,
  budget_utilization_pct: round((categoryTotals.css.raw / 35_000) * 100),
});
addMetric(metrics, 'web.js.initial_raw_bytes', categoryTotals.js_initial.raw, 'bytes', 'Web Critical Path', 'Initial critical-path JS raw bytes (budget: 8,000 B)', {
  ...categoryTotals.js_initial,
  budget_raw: 8_000,
  budget_gzip: 4_000,
  budget_utilization_pct: round((categoryTotals.js_initial.raw / 8_000) * 100),
});
addMetric(metrics, 'web.js.initial_gzip_bytes', categoryTotals.js_initial.gzip, 'bytes', 'Web Critical Path', 'Initial critical-path JS gzip -9 bytes (budget: 4,000 B)', categoryTotals.js_initial);
addMetric(metrics, 'web.js.deferred_raw_bytes', categoryTotals.js_deferred.raw, 'bytes', 'Web Deferred JS', 'Deferred idle-loaded JS raw bytes (Three.js + interactions, budget: 600,000 B)', {
  ...categoryTotals.js_deferred,
  budget_raw: 600_000,
  budget_gzip: 150_000,
  budget_utilization_pct: round((categoryTotals.js_deferred.raw / 600_000) * 100),
});
addMetric(metrics, 'web.js.deferred_gzip_bytes', categoryTotals.js_deferred.gzip, 'bytes', 'Web Deferred JS', 'Deferred idle-loaded JS gzip -9 bytes (budget: 150,000 B)', categoryTotals.js_deferred);
addMetric(metrics, 'web.js.glass_raw_bytes', categoryTotals.js_glass.raw, 'bytes', 'Web Deferred JS', 'Liquid Glass renderer raw bytes', {
  ...categoryTotals.js_glass,
  budget_raw: 110_000,
  budget_gzip: 40_000,
  budget_utilization_pct: round((categoryTotals.js_glass.raw / 110_000) * 100),
});
addMetric(metrics, 'web.js.glass_gzip_bytes', categoryTotals.js_glass.gzip, 'bytes', 'Web Deferred JS', 'Liquid Glass renderer gzip -9 bytes', categoryTotals.js_glass);
addMetric(metrics, 'web.js.unreferenced_raw_bytes', categoryTotals.js_unreferenced.raw, 'bytes', 'Web Dead Assets', 'Unreferenced JS uploaded to Workers Assets (unused React client entry)', categoryTotals.js_unreferenced);
addMetric(metrics, 'web.media.cockpit_screenshots_raw_bytes', categoryTotals.cockpit_screenshots.raw, 'bytes', 'Native cockpit PNG screenshots (2880x1920) total bytes', categoryTotals.cockpit_screenshots);
addMetric(metrics, 'web.transfer.critical_dark_brotli_bytes', darkTransfer.critical.brotli, 'bytes', 'Web Transfer Payloads', 'Single-visit dark-theme first-paint/LCP critical transfer (Brotli-11)', darkTransfer.critical);
addMetric(metrics, 'web.transfer.critical_light_brotli_bytes', lightTransfer.critical.brotli, 'bytes', 'Web Transfer Payloads', 'Single-visit light-theme first-paint/LCP critical transfer (Brotli-11)', lightTransfer.critical);
addMetric(metrics, 'web.transfer.full_scroll_dark_brotli_bytes', darkTransfer.fullScroll.brotli, 'bytes', 'Web Transfer Payloads', 'Single-visit dark-theme full-page scroll transfer including screenshots & Three.js (Brotli-11)', darkTransfer.fullScroll);
addMetric(metrics, 'web.transfer.full_scroll_light_brotli_bytes', lightTransfer.fullScroll.brotli, 'bytes', 'Web Transfer Payloads', 'Single-visit light-theme full-page scroll transfer including screenshots & Three.js (Brotli-11)', lightTransfer.fullScroll);

// Measure cockpit initialization, input and resource cleanup via node --test.
const sceneTestStart = performance.now();
const sceneRes = spawnSync('node', ['--test', 'test/f35-cockpit.test.mjs'], {
  cwd: webRoot,
  encoding: 'utf8',
});
const sceneTestMs = performance.now() - sceneTestStart;
if (sceneRes.status === 0) {
  addMetric(
    metrics,
    'web.cockpit_scene.test_suite_ms',
    sceneTestMs,
    'ms',
    'Web 3D Scene Init',
    'f35-cockpit Three.js scene initialization & rollback test runtime',
  );
}

const report = {
  version: 1,
  suite: 'web',
  astroBuildMs: astroBuildMs === null ? null : round(astroBuildMs),
  distTotal,
  categoryTotals,
  transfers: { light: lightTransfer, dark: darkTransfer },
  largestFiles: [...fileRecords].sort((a, b) => b.raw - a.raw).slice(0, 15),
  metrics,
};

const json = `${JSON.stringify(report, null, 2)}\n`;
if (output) {
  await mkdir(dirname(output), { recursive: true });
  await writeFile(output, json, 'utf8');
} else {
  process.stdout.write(json);
}
