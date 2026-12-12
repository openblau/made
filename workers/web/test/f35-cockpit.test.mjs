import assert from 'node:assert/strict';
import test from 'node:test';
import { initPilot } from '../src/scripts/f35-cockpit.js';

class TrackedEventTarget extends EventTarget {
  constructor() {
    super();
    this.listeners = new Map();
  }

  addEventListener(type, listener, options) {
    super.addEventListener(type, listener, options);
    if (!this.listeners.has(type)) this.listeners.set(type, new Set());
    this.listeners.get(type).add(listener);
  }

  removeEventListener(type, listener, options) {
    super.removeEventListener(type, listener, options);
    this.listeners.get(type)?.delete(listener);
  }

  get listenerCount() {
    return [...this.listeners.values()].reduce((count, listeners) => count + listeners.size, 0);
  }
}

class FakeCanvas extends TrackedEventTarget {
  constructor() {
    super();
    this.width = 0;
    this.height = 0;
    this.attributes = {};
  }

  cloneNode(deep) {
    assert.equal(deep, false);
    const clone = new FakeCanvas();
    clone.width = this.width;
    clone.height = this.height;
    clone.attributes = { ...this.attributes };
    return clone;
  }

  replaceWith(replacement) {
    this.replacement = replacement;
    this.parent.replaceCanvas(this, replacement);
  }
}

class FakeRoot extends TrackedEventTarget {
  constructor() {
    super();
    this.sceneCanvas = new FakeCanvas();
    this.sceneCanvas.attributes = {
      'aria-hidden': 'true',
      class: 'cockpit-scene',
      'data-cockpit-scene': '',
    };
    this.sceneCanvas.parent = this;
    this.sky = { naturalWidth: 1536, naturalHeight: 1024 };
    this.shell = { naturalWidth: 1672, naturalHeight: 941 };
    this.gauges = { naturalWidth: 1536, naturalHeight: 1024 };
    this.terrain = { naturalWidth: 800, naturalHeight: 800 };
    this.footer = new TrackedEventTarget();
  }

  querySelector(selector) {
    if (selector === '[data-cockpit-scene]') return this.sceneCanvas;
    if (selector === '[data-cockpit-sky]') return this.sky;
    if (selector === '[data-cockpit-shell]') return this.shell;
    if (selector === '[data-cockpit-gauges]') return this.gauges;
    if (selector === '[data-cockpit-terrain]') return this.terrain;
    return null;
  }

  closest(selector) {
    return selector === '.site-footer' ? this.footer : null;
  }

  replaceCanvas(current, replacement) {
    assert.equal(current, this.sceneCanvas);
    this.sceneCanvas = replacement;
    replacement.parent = this;
  }

  getBoundingClientRect() {
    return { left: 0, top: 0, width: 1280, height: 720 };
  }
}

function trackSceneResources(scene) {
  const geometries = new Set();
  const materials = new Set();
  const textures = new Set();
  const disposedGeometries = new Set();
  const disposedMaterials = new Set();
  const disposedTextures = new Set();
  scene.traverse((object) => {
    if (object.geometry) geometries.add(object.geometry);
    const objectMaterials = Array.isArray(object.material) ? object.material : [object.material];
    for (const material of objectMaterials) {
      if (!material) continue;
      materials.add(material);
      for (const value of Object.values(material)) {
        if (value?.isTexture) textures.add(value);
      }
      for (const uniform of Object.values(material.uniforms ?? {})) {
        if (uniform.value?.isTexture) textures.add(uniform.value);
      }
    }
  });
  for (const geometry of geometries) geometry.addEventListener('dispose', () => disposedGeometries.add(geometry));
  for (const material of materials) material.addEventListener('dispose', () => disposedMaterials.add(material));
  for (const texture of textures) texture.addEventListener('dispose', () => disposedTextures.add(texture));
  return {
    geometries, materials, textures,
    disposedGeometries, disposedMaterials, disposedTextures,
  };
}

function browserEnvironment(t) {
  const names = [
    'HTMLCanvasElement', 'IntersectionObserver', 'devicePixelRatio', 'document', 'getComputedStyle',
    'innerHeight', 'innerWidth', 'matchMedia', 'cancelAnimationFrame',
    'requestAnimationFrame', 'window',
  ];
  const originals = new Map(names.map((name) => [name, globalThis[name]]));
  t.after(() => {
    for (const [name, value] of originals) {
      if (value === undefined) delete globalThis[name];
      else globalThis[name] = value;
    }
  });

  const root = new FakeRoot();
  const document = new TrackedEventTarget();
  document.visibilityState = 'visible';
  const window = new TrackedEventTarget();
  window.devicePixelRatio = 1;
  const motionPreference = new TrackedEventTarget();
  motionPreference.matches = true;
  const mediaQueries = [motionPreference];
  const observers = [];
  const frames = new Map();
  let nextFrame = 1;

  globalThis.HTMLCanvasElement = FakeCanvas;
  globalThis.document = document;
  globalThis.window = window;
  globalThis.innerWidth = 1280;
  globalThis.innerHeight = 720;
  globalThis.devicePixelRatio = 1;
  globalThis.matchMedia = (query) => {
    if (query === '(prefers-reduced-motion: reduce)') return motionPreference;
    const mediaQuery = new TrackedEventTarget();
    mediaQuery.matches = false;
    mediaQueries.push(mediaQuery);
    return mediaQuery;
  };
  globalThis.IntersectionObserver = class {
    constructor(callback) {
      this.callback = callback;
      this.disconnected = false;
      observers.push(this);
    }

    observe(target) {
      this.target = target;
    }

    disconnect() {
      this.disconnected = true;
      this.target = null;
    }
  };
  globalThis.requestAnimationFrame = (callback) => {
    const id = nextFrame++;
    frames.set(id, callback);
    return id;
  };
  globalThis.cancelAnimationFrame = (id) => frames.delete(id);

  return {
    root, motionPreference, observers, frames,
    step(timestamp) {
      const pending = [...frames.values()];
      frames.clear();
      for (const callback of pending) callback(timestamp);
    },
    assertListenersRemoved() {
      for (const target of [root, root.footer, document, window, ...mediaQueries]) {
        assert.equal(target.listenerCount, 0);
      }
    },
  };
}

function sceneDependencies(state) {
  class Renderer {
    constructor(options) {
      this.options = options;
      this.canvas = options.canvas;
      this.capabilities = { getMaxAnisotropy: () => 4 };
      this.shadowMap = {};
      this.disposals = 0;
      this.contextLosses = 0;
      this.renderCalls = 0;
      this.events = [];
      state.renderers.push(this);
    }

    textures = new Set();
    initTexture(texture) {
      assert.ok(!this.textures.has(texture), 'upload each texture only once');
      this.textures.add(texture);
    }
    async compileAsync() { this.compiled = true; }
    setPixelRatio() {}
    setSize() {}
    setRenderTarget(target) { this.renderTarget = target; }

    render(scene, camera) {
      assert.equal(this.compiled, true);
      assert.equal(this.textures.size, 4);
      this.camera = camera;
      this.renderCalls++;
      this.scene = scene;
      if (state.renderFailures > 0) {
        state.renderFailures--;
        this.resources = trackSceneResources(scene);
        throw new Error('induced initial render failure');
      }
    }

    dispose() {
      this.disposals++;
      this.events.push('dispose');
    }

    forceContextLoss() {
      this.contextLosses++;
      this.contextLostTarget = this.renderTarget;
      if (this.renderTarget) this.renderTarget.contextLosses++;
      this.events.push('context-loss');
    }
  }

  class EnvironmentGenerator {
    constructor(renderer) {
      this.renderer = renderer;
      this.disposals = 0;
      state.environmentGenerators.push(this);
    }

    fromScene(environmentScene) {
      const target = {
        texture: { isTexture: true },
        disposals: 0,
        contextLosses: 0,
        dispose() { this.disposals++; },
      };
      if (state.environmentFailures > 0) {
        state.environmentFailures--;
        state.partialEnvironmentTargets.push(target);
        this.renderer.setRenderTarget(target);
        const dome = environmentScene.children[0];
        this.geometryDisposed = false;
        this.materialDisposed = false;
        dome.geometry.addEventListener('dispose', () => { this.geometryDisposed = true; });
        dome.material.addEventListener('dispose', () => { this.materialDisposed = true; });
        throw new Error('induced environment generation failure');
      }
      state.environmentTargets.push(target);
      return target;
    }

    dispose() {
      this.disposals++;
    }
  }

  return { Renderer, EnvironmentGenerator, nextFrame: async () => {} };
}

function assertFailedSceneRolledBack(browser, state, attempt) {
  const renderer = state.renderers[attempt - 1];
  assert.equal(renderer.disposals, 1);
  assert.equal(renderer.contextLosses, 1);
  assert.deepEqual(renderer.events, ['dispose', 'context-loss']);
  assert.equal(renderer.scene.children.length, 0);
  assert.equal(renderer.scene.environment, null);
  // Six calibrated apertures plus the adjustment knob below the horizon.
  const types = [...renderer.resources.geometries].map((item) => item.type);
  assert.equal(types.filter((type) => type === 'CircleGeometry').length, 7);
  assert.ok(types.includes('BufferGeometry'), 'the needles share a beveled mesh');
  assert.ok(renderer.resources.materials.size >= 10);
  assert.deepEqual(new Set([...renderer.resources.textures].map((item) => item.image)),
    new Set([browser.root.sky, browser.root.shell, browser.root.gauges, browser.root.terrain]));
  assert.equal(renderer.resources.disposedGeometries.size, renderer.resources.geometries.size);
  assert.equal(renderer.resources.disposedMaterials.size, renderer.resources.materials.size);
  assert.equal(renderer.resources.disposedTextures.size, renderer.resources.textures.size);
  assert.equal(state.environmentGenerators[attempt - 1].disposals, 1);
  assert.equal(state.environmentTargets[attempt - 1].disposals, 1);
  assert.equal(browser.observers[attempt - 1].disconnected, true);
  browser.assertListenersRemoved();
  assert.equal(browser.frames.size, 0);
}

test('overlapping startup calls share the pending renderer until its first draw', async (t) => {
  const browser = browserEnvironment(t);
  const state = { renderers: [], environmentGenerators: [], environmentTargets: [] };
  const dependencies = sceneDependencies(state);
  const first = initPilot(browser.root, dependencies);
  const second = initPilot(browser.root, dependencies);
  assert.equal(state.renderers.length, 1);
  assert.equal(state.renderers[0].renderCalls, 0);
  const cockpit = await first;
  assert.equal(await second, cockpit);
  assert.equal(state.renderers[0].renderCalls, 1);
  cockpit.dispose();
});

test('mid-initialization render failures roll back the real scene and permit repeated retries', async (t) => {
  const browser = browserEnvironment(t);
  const state = {
    renderFailures: 2,
    renderers: [],
    environmentGenerators: [],
    environmentTargets: [],
  };
  const dependencies = sceneDependencies(state);

  for (let attempt = 1; attempt <= 2; attempt++) {
    await assert.rejects(
      () => initPilot(browser.root, dependencies),
      /induced initial render failure/,
    );
    assertFailedSceneRolledBack(browser, state, attempt);
  }

  const cockpit = await initPilot(browser.root, dependencies);
  assert.ok(cockpit);
  assert.equal(await initPilot(browser.root, dependencies), cockpit);
  assert.equal(state.renderers.length, 3);
  assert.equal(state.renderers[2].contextLosses, 0);
  assert.equal(cockpit.running, false);
  assert.equal(browser.frames.size, 0);

  browser.motionPreference.matches = false;
  const motionChange = new Event('change');
  Object.defineProperty(motionChange, 'matches', { value: false });
  browser.motionPreference.dispatchEvent(motionChange);
  assert.equal(cockpit.running, true);
  assert.equal(browser.frames.size, 1);
  browser.step(0);
  browser.step(34);
  assert.equal(state.renderers[2].renderCalls, 2);
  assert.equal(browser.frames.size, 1);

  cockpit.dispose();
  cockpit.dispose();
  assert.equal(cockpit.disposed, true);
  assert.equal(cockpit.running, false);
  assert.equal(browser.frames.size, 0);
  assert.equal(state.renderers[2].disposals, 1);
  assert.equal(state.renderers[2].contextLosses, 0);
  assert.deepEqual(state.renderers[2].events, ['dispose']);
  assert.equal(state.environmentTargets[2].disposals, 1);
  assert.equal(browser.observers[2].disconnected, true);
  browser.assertListenersRemoved();
});

test('environment failure after output allocation uses a fresh canvas on retry', async (t) => {
  const browser = browserEnvironment(t);
  const root = browser.root;
  const failedCanvas = root.sceneCanvas;
  const shellImage = root.shell;
  const canvasAttributes = { ...failedCanvas.attributes };
  const state = {
    environmentFailures: 1,
    renderers: [],
    environmentGenerators: [],
    environmentTargets: [],
    partialEnvironmentTargets: [],
  };
  const dependencies = sceneDependencies(state);

  await assert.rejects(
    () => initPilot(root, dependencies),
    /induced environment generation failure/,
  );
  const renderer = state.renderers[0];
  const partialTarget = state.partialEnvironmentTargets[0];
  const retryCanvas = root.sceneCanvas;
  assert.equal(renderer.canvas, failedCanvas);
  assert.equal(renderer.disposals, 1);
  assert.equal(renderer.contextLosses, 1);
  assert.equal(renderer.contextLostTarget, partialTarget);
  assert.deepEqual(renderer.events, ['dispose', 'context-loss']);
  assert.equal(partialTarget.contextLosses, 1);
  assert.equal(partialTarget.disposals, 0);
  assert.notEqual(retryCanvas, failedCanvas);
  assert.equal(failedCanvas.replacement, retryCanvas);
  assert.deepEqual(retryCanvas.attributes, canvasAttributes);
  assert.equal(browser.root, root);
  assert.equal(root.shell, shellImage);
  assert.equal(state.environmentGenerators[0].disposals, 1);
  assert.equal(state.environmentGenerators[0].geometryDisposed, true);
  assert.equal(state.environmentGenerators[0].materialDisposed, true);
  assert.equal(state.environmentTargets.length, 0);
  assert.equal(browser.observers.length, 0);
  assert.equal(browser.frames.size, 0);
  browser.assertListenersRemoved();

  const cockpit = await initPilot(root, dependencies);
  assert.ok(cockpit);
  assert.equal(state.renderers.length, 2);
  assert.equal(state.renderers[1].canvas, retryCanvas);
  assert.equal(state.environmentTargets.length, 1);
  cockpit.dispose();
  assert.equal(state.renderers[1].disposals, 1);
  assert.equal(state.renderers[1].contextLosses, 0);
  assert.deepEqual(state.renderers[1].events, ['dispose']);
  assert.equal(root.sceneCanvas, retryCanvas);
  assert.equal(state.environmentGenerators[1].disposals, 1);
  assert.equal(state.environmentTargets[0].disposals, 1);
  browser.assertListenersRemoved();
});

test('footer pointer steers the camera and moving away recenters it without capturing touch', async (t) => {
  const browser = browserEnvironment(t);
  browser.motionPreference.matches = false;
  const state = { renderers: [], environmentGenerators: [], environmentTargets: [] };
  const cockpit = await initPilot(browser.root, sceneDependencies(state));
  t.after(() => cockpit.dispose());
  const { camera } = state.renderers[0];
  const move = (pointerType) => browser.root.footer.dispatchEvent(
    Object.assign(new Event('pointermove'), { clientX: 1280, clientY: 360, pointerType }),
  );
  move('touch');
  browser.step(0);
  browser.step(34);
  assert.equal(camera.position.x, 0);
  move('mouse');
  browser.step(68);
  const offset = camera.position.x;
  assert.ok(offset > 0);
  assert.ok(camera.parent.rotation.z < 0);
  browser.root.footer.dispatchEvent(new Event('pointerleave'));
  browser.step(102);
  assert.ok(camera.position.x < offset);
  browser.motionPreference.matches = true;
  browser.motionPreference.dispatchEvent(new Event('change'));
  assert.equal(cockpit.running, false);
  assert.equal(browser.frames.size, 0);
  cockpit.dispose();
  browser.assertListenersRemoved();
});

test('expanding Homebrew extends the sky and preserves the canvas buffer for liquid glass without shifting the gauges', async (t) => {
  const { root } = browserEnvironment(t);
  let height = 900;
  root.shell.clientHeight = 690;
  root.getBoundingClientRect = () => ({ left: 0, bottom: height, width: 1280, height });
  const state = { renderers: [], environmentGenerators: [], environmentTargets: [] };
  const cockpit = await initPilot(root, sceneDependencies(state));
  t.after(() => cockpit.dispose());
  const { camera, scene, options } = state.renderers[0];
  assert.equal(options.preserveDrawingBuffer, true);
  const gaugePositions = () => {
    scene.updateMatrixWorld();
    return ['airspeed', 'attitude', 'heading'].map((name) => {
      const gauge = scene.getObjectByName(name);
      const point = gauge.getWorldPosition(gauge.position.clone()).project(camera);
      return Math.round((1 + point.y) * height / 2);
    });
  };
  const initial = gaugePositions();
  const skies = scene.children.filter((child) => child.geometry?.type === 'SphereGeometry');
  assert.equal(skies.length, 2);
  height += 160;
  window.dispatchEvent(new Event('resize'));
  assert.deepEqual(gaugePositions(), initial);
});

test('the cockpit screens stay within the glass and follow the round instruments', async (t) => {
  const browser = browserEnvironment(t);
  browser.motionPreference.matches = false;
  const state = { renderers: [], environmentGenerators: [], environmentTargets: [] };
  const cockpit = await initPilot(browser.root, sceneDependencies(state));
  t.after(() => cockpit.dispose());
  const { scene, camera } = state.renderers[0];
  const display = scene.getObjectByName('attitude-display');
  const navigation = scene.getObjectByName('navigation-display');

  // Reverse the neutral-eye projection into the original 1672 × 941 cockpit.
  // The side tapes and the knob at (570, 830) must remain unobstructed.
  for (const [mesh, left, right, top, bottom] of [
    [display, 372, 534, 668, 762],
    [navigation, 1138, 1343, 665, 829],
  ]) {
    const vertices = mesh.geometry.attributes.position;
    for (let i = 0; i < vertices.count; i++) {
      const x = 836 - 836 * vertices.getX(i) / vertices.getZ(i);
      const y = 470.5 + 836 * vertices.getY(i) / vertices.getZ(i);
      assert.ok(x > left && x < right && y > top && y < bottom);
    }
  }

  const read = () => ['airspeed', 'altitude', 'turn', 'vertical-speed'].map(
    (name) => scene.getObjectByName(name).getObjectByName('needle').rotation.z,
  );
  const initial = read();
  browser.root.footer.dispatchEvent(Object.assign(new Event('pointermove'),
    { clientX: 1100, clientY: 100, pointerType: 'mouse' }));
  for (let i = 0; i <= 60; i++) browser.step(i * 34);
  read().forEach((value, index) => assert.notEqual(value, initial[index]));
  const attitude = scene.getObjectByName('attitude').children[0];
  const heading = scene.getObjectByName('heading').children[0];
  assert.equal(attitude.rotation.z, -camera.parent.rotation.z);
  assert.equal(heading.rotation.z, -camera.parent.rotation.y);
  const up = display.material.uniforms.up.value;
  assert.ok(Math.abs(up.length() - 1) < 1e-6);
  assert.ok(Math.abs(Math.atan2(-up.x, up.y) - attitude.rotation.z) < 1e-6);
  assert.ok(Math.abs(-Math.asin(up.z) - camera.parent.rotation.x) < 1e-6);
  const { track, bearing } = navigation.material.uniforms;
  assert.ok(track.value[0].x > 0 && track.value[0].y > track.value[1].y && track.value[1].y > 0);
  assert.ok(Math.abs(Math.atan2(bearing.value.y, bearing.value.x) - heading.rotation.z) < 1e-6);
});
