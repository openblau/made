import { readFile, stat } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import test from 'node:test';
import assert from 'node:assert/strict';
import sharp from 'sharp';

const dist = fileURLToPath(new URL('../dist/', import.meta.url));

test('the built landing page renders every product section and download', async () => {
  const html = await readFile(`${dist}made/index.html`, 'utf8');
  const homepage = await readFile(`${dist}index.html`, 'utf8');
  assert.equal(homepage, html, 'the homepage serves the same landing page');
  assert.match(html, /<link rel="canonical" href="https:\/\/blau\.app\/made">/);
  assert.match(html, /<meta property="og:url" content="https:\/\/blau\.app\/made">/);
  assert.match(html, /<title>made — Pilot and its companion apps<\/title>/);
  assert.match(html, /<meta property="og:image" content="https:\/\/blau\.app\/made\/og\.jpg">/);
  assert.match(html, /<meta name="twitter:card" content="summary_large_image">/);
  assert.ok((await stat(`${dist}og.jpg`)).size > 0, 'og.jpg ships in dist');
  assert.match(html, /<section class="hero" id="top" aria-labelledby="page-title" data-hero>/);
  assert.match(html, /<div class="cockpit-bg" aria-hidden="true">/);
  assert.match(html, /<canvas data-cockpit-scene>/);
  assert.match(html, /src="\/made\/pilot-cockpit.webp" data-cockpit-shell[^>]*loading="lazy"/);
  assert.ok((await stat(`${dist}pilot-cockpit.webp`)).size > 0);
  assert.match(html, /src="\/made\/pilot-gauges.webp" data-cockpit-gauges[^>]*loading="lazy"/);
  assert.ok((await stat(`${dist}pilot-gauges.webp`)).size > 0);
  assert.match(html, /src="\/made\/pilot-terrain.webp" data-cockpit-terrain[^>]*loading="lazy"/);
  assert.ok((await stat(`${dist}pilot-terrain.webp`)).size > 0);
  assert.match(html, /<h1 id="page-title">/);
  for (const product of ['Pilot', 'Copilot', 'Walkie', 'Trigger', 'Drone']) {
    assert.ok(html.includes(`src="/made/apps/${product}.webp"`));
    assert.ok((await stat(`${dist}apps/${product}.webp`)).size > 0);
  }
  for (const id of ['workflows', 'capabilities', 'sidebar', 'inspector', 'tabs', 'companions', 'security', 'download']) {
    assert.match(html, new RegExp(`id="${id}"`), `missing #${id}`);
  }
  assert.match(html, />Download for macOS<\/span>/);
  assert.match(html, />Download for iOS<\/span>/);
  assert.match(html, />Download for iPad<\/span>/);
  assert.match(html, /href="https:\/\/github\.com\/openblau\/made\/blob\/main\/docs\/drone-rollout\.md#quick-bootstrap-one-step"/);
  assert.match(html, /class="site-footer__wordmark" aria-hidden="true">made<span>\.<\/span>/);
  assert.match(html, /href="https:\/\/testflight\.apple\.com\/join\/Q2G2q5ts"/);
  assert.match(html, /href="https:\/\/testflight\.apple\.com\/join\/NsVkk4Rq"/);
  assert.match(html, /<dialog class="qr-dialog" data-qr-dialog/);
  assert.equal((html.match(/data-qr-code="/g) ?? []).length, 2);
  assert.equal((html.match(/<title>QR Code<\/title>/g) ?? []).length, 2);
  assert.match(html, /href="https:\/\/github\.com\/openblau\/made"/);
  assert.match(html, /href="https:\/\/x\.com\/joeblau"/);
  assert.match(html, /href="https:\/\/github\.com\/openblau\/made\/releases\/latest"/);
  assert.match(html, /macOS 26\+/);
  assert.match(html, /data-theme-toggle/);
  assert.match(html, /src="\/made\/theme-init\.js"/);
  assert.match(html, /src="\/made\/pilot-sky.webp"/);
  assert.equal((html.match(/data-workflow-jump=/g) ?? []).length, 4);
  assert.equal((html.match(/data-workflow-slide=/g) ?? []).length, 4);
  assert.doesNotMatch(html, /title="Coming soon"/);
});

test('the header leads to one app directory in the cockpit sky with shared TestFlight installs', async () => {
  const html = await readFile(`${dist}made/index.html`, 'utf8');
  assert.match(html, /class="site-header__download" href="#download"/);
  assert.equal(html.split('id="download"').length, 2);
  const [before, rest] = html.split('id="download"');
  const downloads = rest.split('</section>')[0];
  assert.ok(before.includes('site-footer__flight'));
  assert.doesNotMatch(downloads, /pilot-sky\.webp/);
  assert.match(rest, /data-cockpit-scene.*site-footer__wordmark/s);

  const links = [...downloads.matchAll(/<a [^>]*href="([^"]+)"([^>]*)>.*?<strong>([^<]+)<\/strong>.*?<\/a>/gs)];
  const apps = Object.fromEntries(links.map(([markup, href, attrs, name]) => [name, { markup, href, attrs }]));
  assert.deepEqual(Object.keys(apps), ['Pilot', 'Copilot', 'Walkie', 'Trigger', 'Drone']);
  assert.match(apps.Pilot.href, /\/releases\/latest$/);
  assert.match(apps.Drone.href, /drone-rollout\.md#quick-bootstrap-one-step$/);
  assert.match(apps.Copilot.attrs, /data-qr="copilot"/);
  assert.match(apps.Walkie.attrs, /data-qr="walkie"/);
  assert.match(apps.Trigger.attrs, /data-qr="walkie"/);
  assert.equal(apps.Trigger.href, apps.Walkie.href);
  assert.match(apps.Trigger.markup, /Get via Walkie/);

  const brew = downloads.match(/<details class="brew-install">(.*?)<\/details>/s)?.[1];
  assert.ok(brew);
  assert.ok(brew.includes('brew install --cask joeblau/hb/pilot'));
  assert.ok(brew.includes('brew install joeblau/hb/drone'));
  assert.equal((brew.match(/data-copy-command/g) ?? []).length, 2);
});

test('the landing page groups sidebar tools, inspector panels, and new tab choices as in Pilot', async () => {
  const html = await readFile(`${dist}made/index.html`, 'utf8');
  const section = (id) => {
    assert.ok(html.includes(`href="#${id}"`));
    return html.split(`id="${id}"`)[1].split('</section>')[0];
  };
  const sidebar = section('sidebar');
  const controls = [...sidebar.matchAll(/aria-controls="(sidebar-[\w-]+)"[^>]*>.*?<\/svg>\s*([^<]+)<\/button>/gs)];
  assert.deepEqual(controls.map(([, , label]) => label.trim()), ['Notes', 'Remote Desktop', 'Docker', 'Agentic Use', 'Runners', 'Mock-ups']);
  for (const [, id] of controls) assert.ok(sidebar.includes(`<figure id="${id}"`));
  for (const showcase of [section('workflows'), sidebar]) {
    assert.match(showcase, /role="tablist" data-glass-host/);
    const selected = [...showcase.matchAll(/aria-controls="([^"]+)"[^>]*aria-selected="true"/g)];
    const initial = [...showcase.matchAll(/<figure id="([^"]+)"[^>]*data-initial="true"/g)];
    assert.equal(selected.length, 1);
    assert.equal(initial.length, 1);
    assert.equal(initial[0][1], selected[0][1]);
  }
  const panels = [...section('inspector').matchAll(/<h3>([^<]+)<\/h3>/g)];
  assert.deepEqual(panels.map(([, title]) => title), ['Actions', 'Tasks', 'PRs', 'Usage']);
  const tabs = section('tabs');
  const choices = [...tabs.matchAll(/<dt>.*?<\/svg>\s*([^<]+)<\/dt>/gs)];
  assert.deepEqual(choices.map(([, label]) => label.trim()), ['Terminal', 'Agent Chat', 'Editor', 'Files', 'Browser', 'Simulator', 'Device', 'Android']);
  assert.match(tabs, /workspace folder in Finder/);
});

test('the head selects and requests one matching workspace before the landing page mounts', async () => {
  const html = await readFile(`${dist}index.html`, 'utf8');
  const head = html.split('</head>')[0];
  const script = await readFile(`${dist}theme-init.js`, 'utf8');
  assert.match(head, /<meta name="color-scheme" content="light dark">/);
  assert.match(head, /rel="preload" as="image"[^>]+href="\/made\/pilot-sky.webp"/);
  const workspace = head.match(/<script src="\/made\/theme-init.js" data-workspace="([^"]+)"/)?.[1];
  assert.ok(workspace);
  for (const [saved, darkOS, expected] of [
    ['dark', false, 'dark'], ['light', true, 'light'], [null, true, 'dark'], ['invalid', false, 'light'],
  ]) {
    const requests = [];
    const dataset = {};
    const scheme = {};
    const source = { dataset: { appearance: 'dark' } };
    let onParsed;
    runInNewContext(script, {
      document: {
        documentElement: { dataset },
        currentScript: { dataset: { workspace } },
        querySelector: () => scheme,
        querySelectorAll: selector => selector === 'source[data-appearance]' ? [source] : [],
        addEventListener: (name, listener) => { if (name === 'DOMContentLoaded') onParsed = listener; },
      },
      window: { localStorage: { getItem: () => saved }, matchMedia: () => ({ matches: darkOS }) },
      Image: class { set src(url) { requests.push([url, this.fetchPriority]); } },
    });
    assert.equal(scheme.content, expected);
    assert.equal(dataset.theme, expected);
    assert.equal(dataset.enhanced, 'pending');
    assert.deepEqual(requests, [[`/made/screenshots/cockpit/cockpit-workspace-${expected}.webp`, 'high']]);
    assert.ok(html.includes(`"${requests[0][0]}"`));
    onParsed();
    assert.equal(dataset.enhanced, undefined, 'a missing site module restores the static gallery');
    assert.equal(source.media, expected === 'dark' ? 'all' : 'not all');
  }
});

test('every selected native capture ships in both appearances', async () => {
  const scenes = ['workspace', 'browser', 'actions', 'agentic-use', 'notes', 'remote-desktop', 'docker', 'runners',
    'mockups', 'tasks', 'pull-requests', 'usage', 'editor', 'device'];
  const html = await readFile(`${dist}made/index.html`, 'utf8');
  // Actions and Agentic Use appear in the workflow tour and again in their own sections.
  const captures = [...scenes, 'actions', 'agentic-use'];
  assert.equal((html.match(/data-theme-picture/g) ?? []).length, captures.length);
  for (const appearance of ['light', 'dark']) {
    const images = [...html.matchAll(new RegExp(`/cockpit-([a-z-]+)-${appearance}\\.webp`, 'g'))];
    assert.deepEqual(images.map(([, name]) => name).sort(), [...captures].sort());
  }
  assert.equal((html.match(/data-appearance="dark"/g) ?? []).length, captures.length);
  for (const scene of scenes) {
    for (const appearance of ['light', 'dark']) {
      const path = `screenshots/cockpit/cockpit-${scene}-${appearance}`;
      const attr = appearance === 'light' ? 'src' : 'srcset';
      assert.ok(html.includes(`${attr}="/made/${path}.webp"`));
      const source = `${dist}${path}.png`;
      const optimized = `${dist}${path}.webp`;
      assert.ok((await stat(source)).size > 100_000, `${scene} ${appearance} ships as a real capture`);
      assert.ok((await stat(optimized)).size < (await stat(source)).size, `${path} saves bytes`);
      const pixels = file => sharp(file).ensureAlpha().raw().toBuffer();
      assert.ok((await pixels(source)).equals(await pixels(optimized)), `${path} preserves every pixel`);
    }
  }
});

test('the built landing page keeps CSP-compatible output', async () => {
  const html = await readFile(`${dist}made/index.html`, 'utf8');
  assert.doesNotMatch(html, /<style\b/i);
  assert.doesNotMatch(html, /\sstyle\s*=/i);
  assert.doesNotMatch(html, /\son[a-z]+\s*=/i);
  const scriptTags = html.match(/<script\b[^>]*>/gi) ?? [];
  assert.ok(scriptTags.length >= 3);
  for (const tag of scriptTags) {
    const source = tag.match(/\bsrc="([^"]+)"/);
    assert.ok(source?.[1].startsWith('/made/'), `script must be external and same-origin: ${tag}`);
  }
});

test('the stylesheet serves both color schemes without decorative strokes', async () => {
  const html = await readFile(`${dist}made/index.html`, 'utf8');
  const hrefs = [...html.matchAll(/<link rel="stylesheet" href="(\/made\/_astro\/[^"]+\.css)">/g)].map((m) => m[1]);
  assert.ok(hrefs.length > 0, 'the page links at least one external stylesheet');
  const css = (await Promise.all(hrefs.map((href) => readFile(`${dist}${href.slice('/made/'.length)}`, 'utf8')))).join('\n');
  assert.match(css, /color-scheme:\s*light dark/, 'the root opts into both schemes');
  assert.match(css, /light-dark\(/, 'semantic tokens resolve per scheme');
  assert.match(css, /font-display:\s*optional/, 'a delayed font cannot swap in after first paint');
  assert.doesNotMatch(css, /figure[^{}]*\{[^{}]*animation:/, 'mounting must not replay an entrance on visible slides');
  assert.doesNotMatch(css, /border(?:-(?:top|right|bottom|left|color|width))?:\s*(?!0\b|none)[^;}]*/, 'no element draws a border');
  assert.match(html, /<meta name="theme-color" data-theme-color="light" media="\(prefers-color-scheme: light\)"/);
  assert.match(html, /<meta name="theme-color" data-theme-color="dark" media="\(prefers-color-scheme: dark\)"/);
});

test('the landing page marks glass surfaces and ships the renderer license', async () => {
  const html = await readFile(`${dist}made/index.html`, 'utf8');
  for (const [name, count] of [['inspector-card', 4], ['tab-group', 2], ['companion-card', 4]]) {
    const cards = html.match(new RegExp(`class="${name}(?: [^"]*)?" data-glass="card"`, 'g'));
    assert.equal(cards?.length, count, name);
  }
  assert.match(html, /class="site-header__inner" data-glass="bar"/);
  assert.match(html, /data-glass="button"[^>]*href="https:\/\/github\.com\/openblau\/made"/);
  assert.match(html, /class="downloads__panel" data-glass="sky"/);
  assert.match(await readFile(`${dist}licenses/liquid-glass.txt`, 'utf8'), /MIT License/);
});

test('Three.js, glass and optional interactions stay out of the critical script graph', async () => {
  const { analyzeScripts } = await import('../scripts/script-graph.mjs');
  const graph = await analyzeScripts(dist, '/made', { compress: false });
  assert.ok(graph.initial.files.length >= 4, 'theme, site, and cockpit bootstraps are initial');
  assert.ok(graph.initial.files.some(({ url }) => url === '/made/theme-init.js'));
  for (const { url } of graph.initial.files) {
    assert.ok(url.startsWith('/made/_astro/') || url === '/made/theme-init.js');
    assert.doesNotMatch(graph.sourceOf(url), /THREE\.WebGLRenderer/, `${url} must not bundle Three.js`);
  }
  const scene = graph.deferred.files.filter(({ url }) => /THREE\.WebGLRenderer/.test(graph.sourceOf(url)));
  assert.equal(scene.length, 1, 'exactly one deferred chunk carries the cockpit scene');
  assert.match(scene[0].url, /^\/made\/_astro\/f35-cockpit\.[\w-]+\.js$/);
  const glass = graph.deferred.files.filter(({ url }) => /\/glass-controls\.[\w-]+\.js$/.test(url));
  assert.equal(glass.length, 1, 'the glass renderer is a separate deferred import');
  assert.match(graph.sourceOf(glass[0].url), /radialBend/);
  assert.ok(graph.deferred.files.some(({ url }) => /\/interactions\.[\w-]+\.js$/.test(url)));
  for (const page of ['index.html', 'made/index.html']) {
    const html = await readFile(`${dist}${page}`, 'utf8');
    assert.ok(!html.includes(scene[0].url), `${page} never preloads the scene`);
    assert.ok(!html.includes(glass[0].url), `${page} never preloads the glass renderer`);
  }
});

test('unreachable React client output stays out of both JavaScript transfer budgets', async () => {
  const { analyzeScripts } = await import('../scripts/script-graph.mjs');
  const graph = await analyzeScripts(dist, '/made', { compress: false });
  const clients = graph.unreferenced.files.filter(({ url }) => /\/client\.[\w-]+\.js$/.test(url));
  assert.equal(clients.length, 1, 'the build-time-only React integration emits one unreachable client');
  for (const group of [graph.initial, graph.deferred]) {
    assert.ok(!group.files.some(({ url }) => url === clients[0].url));
  }
});
