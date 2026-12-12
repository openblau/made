import * as THREE from 'three';
import { createFlight, advanceFlight } from './flight.js';
import { buildInstruments } from './flight-instruments.js';
import { createPilotController, disposePilotResources } from './cockpit-lifecycle.js';

const activePilots = new WeakMap();
const clamp = (v) => THREE.MathUtils.clamp(v, -1, 1);

// The forward view of the panorama spans 90°. Mirror the far side of the
// sphere so the same sky also lights the glass and metal facing the pilot.
function skyDome(image) {
  const map = new THREE.Texture(image);
  map.colorSpace = THREE.SRGBColorSpace;
  map.wrapS = THREE.MirroredRepeatWrapping;
  map.repeat.set(360 / 90, 180 / 72);
  map.offset.set(0.5 - 0.75 * map.repeat.x, 0.36 - 0.5 * map.repeat.y);
  map.needsUpdate = true;
  const sky = new THREE.Mesh(
    new THREE.SphereGeometry(40, 64, 40),
    new THREE.MeshBasicMaterial({ map, side: THREE.BackSide, depthWrite: false }),
  );
  sky.scale.x = -1;
  return sky;
}

// GlassCard radialBend adapted from bilalgursen/liquid-glass (MIT, see
// public/licenses/liquid-glass.txt). Sample both moving cloud layers directly
// in the panorama. CSS frosts the result before compositing the link text.
function refractSky(panel, layers, pixelRatio) {
  const bounds = new THREE.Vector4();
  const radius = { value: 0 };
  const radial = new THREE.Vector2();
  function applyLens(shader) {
    shader.uniforms.panel = { value: bounds };
    shader.uniforms.radial = { value: radial };
    shader.uniforms.radius = radius;
    shader.uniforms.pixelRatio = { value: pixelRatio };
    shader.fragmentShader = `
      uniform vec4 panel;
      uniform vec2 radial;
      uniform float radius;
      uniform float pixelRatio;
    ` + shader.fragmentShader.replace('#include <map_fragment>', `
      // Signed distance to the rounded rectangle, in CSS pixels.
      vec2 p = gl_FragCoord.xy / pixelRatio - panel.xy;
      vec2 q = abs(p) - panel.zw + radius;
      float d = length(max(q, 0.)) + min(max(q.x, q.y), 0.) - radius;
      float depth = 0.7 * min(panel.z, panel.w);
      float ratio = clamp(1. - abs(d) / depth, 0., 1.);
      float bend = pow(ratio, 12.) * (1. - smoothstep(-0.5, 1.5, d));
      vec2 shift = p / max(length(p), 0.0001) * radial * bend * pixelRatio;
      vec2 uv = vMapUv - shift.x * dFdx(vMapUv) - shift.y * dFdy(vMapUv);
      diffuseColor *= texture2D(map, uv);
    `);
  }
  for (const layer of layers) layer.material.onBeforeCompile = applyLens;
  return (viewport) => {
    const rect = panel.getBoundingClientRect();
    radial.set(innerWidth * 0.065, innerHeight * 0.065);
    // The WebGL origin is at the bottom left of the canvas.
    bounds.set(rect.left - viewport.left + rect.width / 2, viewport.bottom - rect.bottom + rect.height / 2,
      rect.width / 2, rect.height / 2);
    radius.value = parseFloat(getComputedStyle(panel).borderTopLeftRadius);
  };
}

// Coordinates are measured on the 1672×941 cockpit texture. Project it from
// the neutral eye point onto a rigid shell. The curved rails are nearer than
// the instrument panel, so lateral head movement gives real parallax.
function buildCabin(image, gauges, terrain) {
  const cabin = new THREE.Group();
  const halfWidth = image.naturalWidth / 2;
  const halfHeight = image.naturalHeight / 2;
  const depth = (x, y) => 0.92 - 0.36 * x ** 4 - 0.16 * Math.max(0, -y - 0.4);
  const shell = new THREE.PlaneGeometry(2, 2 * halfHeight / halfWidth, 96, 48);
  // Omit the canopy arch where the source photo ends against the open sky.
  const firstRow = Math.ceil(shell.parameters.heightSegments * 0.4);
  shell.setDrawRange(firstRow * shell.parameters.widthSegments * 6, Infinity);
  const vertices = shell.attributes.position;
  for (let i = 0; i < vertices.count; i++) {
    const x = vertices.getX(i);
    const y = vertices.getY(i);
    const distance = depth(x, y);
    vertices.setXYZ(i, x * distance, y * distance, -distance);
  }
  shell.computeVertexNormals();
  const map = new THREE.Texture(image);
  map.colorSpace = THREE.SRGBColorSpace;
  map.needsUpdate = true;
  cabin.add(new THREE.Mesh(shell, new THREE.MeshBasicMaterial({ map, alphaTest: 0.5, alphaToCoverage: true })));

  // Fit the live gauges just ahead of the photographed panel at the same
  // perspective. The original artwork stays intact for the WebGL fallback.
  const updateInstruments = buildInstruments(cabin, gauges, terrain, map, (px, py) => {
    const x = (px - halfWidth) / halfWidth;
    const y = (halfHeight - py) / halfWidth;
    const distance = depth(x, y) - 0.014;
    return new THREE.Vector3(x * distance, y * distance, -distance);
  });
  return { cabin, updateInstruments };
}

// Both layers move in one direction. Wrap each one behind its opaque partner.
function advanceClouds(base, veil, time) {
  const phase = (time / 36) % 1;
  base.rotation.y = ((phase + 0.5) % 1 - 0.5) * 0.18;
  veil.rotation.y = (phase - 0.5) * 0.18;
  veil.material.opacity = THREE.MathUtils.smoothstep(Math.min(phase, 1 - phase), 0.16, 0.34);
  veil.visible = veil.material.opacity > 0;
}

export function initPilot(root = document, {
  Renderer = THREE.WebGLRenderer,
  EnvironmentGenerator = THREE.PMREMGenerator,
} = {}) {
  const existing = activePilots.get(root);
  if (existing) return existing;
  const sceneCanvas = root.querySelector('[data-cockpit-scene]');
  const skyImage = root.querySelector('[data-cockpit-sky]');
  const shellImage = root.querySelector('[data-cockpit-shell]');
  const gauges = root.querySelector('[data-cockpit-gauges]');
  const terrain = root.querySelector('[data-cockpit-terrain]');
  if (!(sceneCanvas instanceof HTMLCanvasElement) ||
      [skyImage, shellImage, gauges, terrain].some((image) => !image?.naturalWidth)) return null;

  let renderer;
  try {
    renderer = new Renderer({ canvas: sceneCanvas, antialias: true });
  } catch {
    return null;
  }

  const scene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(53, 1, 0.05, 100);
  const motionPreference = matchMedia('(prefers-reduced-motion: reduce)');
  const interactionRoot = root.closest('.site-footer') ?? root;
  const listeners = new AbortController();
  const passive = { signal: listeners.signal, passive: true };
  let environmentTarget;
  let renderController;
  let observer;
  let sizeObserver;
  let cockpit;

  function disposeScene() {
    renderController?.dispose();
    listeners.abort();
    observer?.disconnect();
    sizeObserver?.disconnect();
    disposePilotResources(scene, environmentTarget, renderer);
    if (activePilots.get(root) === cockpit) activePilots.delete(root);
  }

  try {
    renderer.outputColorSpace = THREE.SRGBColorSpace;
    const pixelRatio = Math.min(window.devicePixelRatio || 1, 1.75);
    renderer.setPixelRatio(pixelRatio);
    const sky = skyDome(skyImage);
    scene.add(sky);
    const environment = new EnvironmentGenerator(renderer);
    try {
      environmentTarget = environment.fromScene(scene, 0.035, 0.1, 100);
      scene.environment = environmentTarget.texture;
    } finally {
      environment.dispose();
    }
    const veil = sky.clone();
    veil.material = sky.material.clone();
    veil.material.transparent = true;
    veil.renderOrder = -1;
    const panel = root.parentElement?.querySelector('.downloads__panel');
    const fitLens = panel && refractSky(panel, [sky, veil], pixelRatio);
    const { cabin, updateInstruments } = buildCabin(shellImage, gauges, terrain);
    const flight = createFlight();
    const aircraft = new THREE.Group();
    aircraft.add(camera, cabin);
    scene.add(veil, aircraft);
    const sun = new THREE.DirectionalLight(0xffedd6, 2.4);
    sun.position.set(2, 3, 1);
    scene.add(sun);

    let time = 0;
    let targetX = 0, targetY = 0;
    let lookX = 0, lookY = 0;
    let layoutChanged = true;
    function frame(dt) {
      if (layoutChanged) {
        fitView();
        layoutChanged = false;
      }
      time += dt;
      const ease = 1 - Math.exp(-5 * dt);
      lookX += (targetX - lookX) * ease;
      lookY += (targetY - lookY) * ease;
      // Gentle trim changes keep the scene alive even without pointer input.
      const bank = 0.095 * Math.sin(time * 0.39) + targetX * 0.23;
      const pitch = 0.025 * Math.sin(time * 0.6) - targetY * 0.055;
      advanceFlight(flight, dt, bank, pitch);
      aircraft.rotation.set(flight.pitch, -flight.heading, -flight.bank, 'YXZ');
      updateInstruments(flight, time);
      camera.position.set(0.018 * lookX, -0.012 * lookY + 0.004 * Math.sin(time * 0.8), 0);
      camera.rotation.set(-0.022 * lookY, -0.027 * lookX, 0);
      advanceClouds(sky, veil, time);
      renderer.render(scene, camera);
    }

    function fitView() {
      const viewport = root.getBoundingClientRect();
      const { width, height } = viewport;
      if (!width || !height) return;
      fitLens?.(viewport);
      renderer.setSize(width, height, false);
      // Align the projection with the bottom-anchored fallback photo. Growing
      // the downloads panel extends the sky without resizing the instruments.
      const shellHeight = shellImage.clientHeight || height;
      const aspect = width / shellHeight;
      const focalLength = Math.max(shellHeight, width / 1.82);
      camera.fov = 2 * THREE.MathUtils.radToDeg(Math.atan(0.5 * shellHeight / focalLength));
      camera.setViewOffset(width, shellHeight, 0, shellHeight - height, width, height);
      // A narrow window looks towards the sunlit bank instead of empty sky.
      const panorama = sky.material.map;
      panorama.offset.x = 0.5 - 0.75 * panorama.repeat.x + 0.29 * Math.max(0, 1.5 - aspect);
      // Keep the tallest view inside the texture, including room to bank.
      const elevation = Math.atan((height - shellHeight / 2) / focalLength);
      panorama.repeat.y = Math.min(180 / 72, 0.48 * Math.PI / elevation);
      panorama.offset.y = 0.36 - 0.5 * panorama.repeat.y;
    }

    // Resizing clears the WebGL buffer. Coalesce disclosure geometry changes
    // and apply them immediately before drawing, never between frames.
    function resize() {
      layoutChanged = true;
      if (motionPreference.matches) frame(0);
    }
    if (typeof ResizeObserver === 'function') {
      sizeObserver = new ResizeObserver(resize);
      sizeObserver.observe(root);
    } else {
      window.addEventListener('resize', resize, passive);
    }

    // The decorative canvas is click-through. Listen on the footer so
    // steering also works over the buttons, without capturing touch scrolls.
    function center() {
      targetX = targetY = 0;
    }
    interactionRoot.addEventListener('pointermove', (event) => {
      if (event.pointerType === 'touch' || motionPreference.matches) return;
      const bounds = root.getBoundingClientRect();
      targetX = clamp(2 * (event.clientX - bounds.left) / bounds.width - 1);
      targetY = clamp(2 * (event.clientY - bounds.top) / bounds.height - 1);
    }, passive);
    interactionRoot.addEventListener('pointerleave', center, passive);
    interactionRoot.addEventListener('pointercancel', center, passive);

    renderController = createPilotController({ render: frame });
    let pageActive = true;
    let canvasInView = true;
    let requested = false;
    let disposed = false;
    function syncLoop() {
      const visible = document.visibilityState !== 'hidden' && pageActive && canvasInView;
      if (requested && visible && !motionPreference.matches && !disposed) renderController.resume();
      else renderController.pause();
    }
    document.addEventListener('visibilitychange', syncLoop, passive);
    motionPreference.addEventListener('change', () => {
      center();
      syncLoop();
    }, passive);
    window.addEventListener('pagehide', () => {
      pageActive = false;
      syncLoop();
    }, passive);
    window.addEventListener('pageshow', () => {
      pageActive = true;
      syncLoop();
    }, passive);
    if (typeof IntersectionObserver === 'function') {
      observer = new IntersectionObserver((entries) => {
        canvasInView = entries.some((entry) => entry.isIntersecting);
        syncLoop();
      });
      observer.observe(sceneCanvas);
    }

    function start() {
      if (disposed) return;
      requested = true;
      syncLoop();
    }
    cockpit = {
      start,
      resume: start,
      pause() {
        requested = false;
        syncLoop();
      },
      dispose() {
        if (disposed) return;
        disposed = true;
        disposeScene();
      },
      get running() { return renderController.running; },
      get disposed() { return disposed; },
    };
    frame(0);
    activePilots.set(root, cockpit);
    start();
    return cockpit;
  } catch (error) {
    disposeScene();
    try {
      renderer.forceContextLoss();
    } catch {
      // Preserve the original initialization error.
    }
    sceneCanvas.replaceWith(sceneCanvas.cloneNode(false));
    throw error;
  }
}
