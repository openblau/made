import * as THREE from 'three';
import { buildAttitudeDisplay, buildNavigationDisplay } from './flight-displays.js';

const DEG = Math.PI / 180;
const FEET = 1 / 0.3048;
const KNOTS = 3600 / 1852;

// Each instrument samples its own circular aperture from a single texture.
// Coordinates refer to the source photographs. No rectangular layer spans the
// console, so the surrounding hardware remains visible from every viewpoint.
function aperture(image, cx, cy, radius) {
  const geometry = new THREE.CircleGeometry(1, 80);
  const { position, uv } = geometry.attributes;
  for (let i = 0; i < position.count; i++) {
    uv.setXY(i, (cx + radius * position.getX(i)) / image.naturalWidth,
      1 - (cy - radius * position.getY(i)) / image.naturalHeight);
  }
  return geometry;
}

function handGeometry() {
  // A raised ridge along the needle catches light as the plane banks.
  const geometry = new THREE.BufferGeometry();
  geometry.setAttribute('position', new THREE.Float32BufferAttribute([
    -0.028, -0.14, 0, 0.028, -0.14, 0, 0.045, 0.20, 0, 0, 0.88, 0, -0.045, 0.20, 0,
    0, -0.14, 0.018, 0, 0.20, 0.022,
  ], 3));
  geometry.setIndex([0, 5, 6, 0, 6, 4, 5, 1, 2, 5, 2, 6, 4, 6, 3, 6, 2, 3]);
  geometry.computeVertexNormals();
  return geometry;
}

// Read the scale at the printed graduations, including nonuniform spacing.
function airspeedAngle(knots) {
  const marks = [-180, -143, -114, -90, -36, 0, 36, 69, 103, 135];
  const index = THREE.MathUtils.clamp((knots - 80) / 20, 0, marks.length - 1);
  const lower = Math.min(Math.floor(index), marks.length - 2);
  return THREE.MathUtils.lerp(marks[lower], marks[lower + 1], index - lower) * DEG;
}

export function buildInstruments(cabin, atlas, terrain, shell, project) {
  const map = new THREE.Texture(atlas);
  map.colorSpace = THREE.SRGBColorSpace;
  map.needsUpdate = true;
  const print = new THREE.MeshBasicMaterial({ map });
  const dome = new THREE.SphereGeometry(1, 40, 20);
  const glass = new THREE.MeshStandardMaterial({
    color: 0xb9d4ed, metalness: 0.85, roughness: 0.16, transparent: true, opacity: 0.074, depthWrite: false,
  });
  const steel = new THREE.MeshStandardMaterial({ color: 0x242120, metalness: 0.6, roughness: 0.44 });
  const ivory = new THREE.MeshStandardMaterial({ color: 0xfff4da, metalness: 0.15, roughness: 0.52 });
  const amber = new THREE.MeshStandardMaterial({ color: 0xffb43c, metalness: 0.21, roughness: 0.48 });
  const black = new THREE.MeshBasicMaterial({ color: 0x0a0807 });
  const hand = handGeometry();

  function instrument(name, x, y, radius, cx, cy, crop = 227) {
    const panel = new THREE.Group();
    panel.name = name;
    panel.position.copy(project(x, y));
    panel.scale.setScalar(-panel.position.z * radius / (shell.image.naturalWidth / 2));
    const card = new THREE.Mesh(aperture(atlas, cx, cy, crop), print);
    const cover = new THREE.Mesh(dome, glass);
    cover.scale.z = 0.14;
    panel.add(card, cover);
    cabin.add(panel);
    return { panel, card };
  }

  function needle({ panel }, material = ivory, length = 1) {
    const pivot = new THREE.Group();
    pivot.name = 'needle';
    const pointer = new THREE.Mesh(hand, material);
    pointer.scale.set(length < 1 ? 1.6 : 1, length, 1);
    pointer.position.z = length * 0.046;
    const shadow = new THREE.Mesh(hand, black);
    shadow.scale.copy(pointer.scale);
    shadow.position.set(-0.018, -0.012, 0.007);
    pivot.add(shadow, pointer);
    panel.add(pivot);
    if (length === 1) {
      const cap = new THREE.Mesh(dome, steel);
      cap.position.z = 0.063;
      cap.scale.set(0.116, 0.116, 0.045);
      panel.add(cap);
    }
    return pivot;
  }

  const speed = needle(instrument('airspeed', 697, 660, 56, 256, 246));
  const attitude = instrument('attitude', 839, 646, 55, 768, 252, 181);
  const altimeter = instrument('altitude', 982, 660, 55, 1281, 247);
  const hundreds = needle(altimeter);
  const thousands = needle(altimeter, amber, 0.59);
  const turn = needle(instrument('turn', 715, 790, 41, 257, 758));
  const compass = instrument('heading', 839, 790, 43, 769, 758, 217);
  needle(compass, amber);
  const vertical = needle(instrument('vertical-speed', 961, 790, 42, 1280, 758));

  // The reference wings stay fixed to the casing while the horizon rolls
  // inside it. Keep the original adjustment knob in front of the glass.
  const wing = new THREE.BoxGeometry(0.39, 0.038, 0.018);
  for (const side of [-1, 1]) {
    const bar = new THREE.Mesh(wing, amber);
    bar.position.set(side * 0.33, 0, 0.04);
    attitude.panel.add(bar);
  }
  const knob = new THREE.Mesh(aperture(shell.image, 839, 701, 11),
    new THREE.MeshBasicMaterial({ map: shell }));
  knob.position.set(0, -1, 0.16);
  knob.scale.set(0.20, 0.22, 1);
  attitude.panel.add(knob);

  const display = buildAttitudeDisplay(project);
  const navigation = buildNavigationDisplay(project, terrain);
  cabin.add(display, navigation.display);
  const { position, uv } = attitude.card.geometry.attributes;
  return (flight, time) => {
    navigation.update(flight, time);
    speed.rotation.z = -airspeedAngle(flight.speed * KNOTS);
    hundreds.rotation.z = -flight.altitude * FEET * Math.PI / 500;
    thousands.rotation.z = hundreds.rotation.z / 10;
    turn.rotation.z = -flight.turnRate * 23;
    compass.card.rotation.z = flight.heading;
    const fpm = THREE.MathUtils.clamp(flight.indicatedClimb * FEET * 60, -2000, 2000);
    vertical.rotation.z = (90 - fpm * 0.08) * DEG;

    // The painted ladder is 59 texture pixels per ten degrees of pitch.
    attitude.card.rotation.z = flight.bank;
    const horizontal = Math.cos(flight.pitch);
    display.material.uniforms.up.value.set(-Math.sin(flight.bank) * horizontal,
      Math.cos(flight.bank) * horizontal, -Math.sin(flight.pitch));
    const center = 252 - 59 * flight.pitch / (10 * DEG);
    for (let i = 0; i < uv.count; i++) {
      uv.setY(i, 1 - (center - 181 * position.getY(i)) / atlas.naturalHeight);
    }
    uv.needsUpdate = true;
  };
}
