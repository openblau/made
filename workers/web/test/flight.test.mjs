import assert from 'node:assert/strict';
import test from 'node:test';
import { advanceFlight, createFlight } from '../src/scripts/flight.js';

function simulate(seconds, bank, pitch, fps = 30, flight = createFlight()) {
  for (let i = 0; i < seconds * fps; i++) advanceFlight(flight, 1 / fps, bank, pitch);
  return flight;
}

test('trimmed cruise holds speed, height and heading', () => {
  const flight = simulate(10, 0, 0);
  const cruise = createFlight();
  assert.ok(Math.abs(flight.north - cruise.speed * 10) < 1e-6);
  assert.deepEqual(flight, { ...cruise, north: flight.north });
});

test('opposing banks yield opposite, speed-dependent coordinated turns', () => {
  const right = simulate(4, 0.2, 0);
  const left = simulate(4, -0.2, 0);
  assert.ok(right.heading > 0);
  assert.equal(left.heading, -right.heading);
  assert.ok(right.east > 0);
  assert.equal(left.east, -right.east);
  assert.equal(left.north, right.north);
  assert.ok(Math.abs(right.turnRate - 9.80665 * Math.tan(0.2) / right.speed) < 1e-6);
  const faster = simulate(4, 0.2, 0, 30, { ...createFlight(), speed: 120 });
  assert.ok(faster.turnRate < right.turnRate);
  const heading = right.heading;
  simulate(4, 0, 0, 30, right);
  assert.ok(Math.abs(right.bank) < 0.0001);
  assert.ok(right.heading > heading, 'the turn continues during roll-out');
});

test('climb exchanges speed for height with a delayed vertical-speed indication', () => {
  const cruise = createFlight();
  const up = simulate(2, 0, 0.05);
  const down = simulate(2, 0, -0.05);
  assert.ok(up.altitude > cruise.altitude && down.altitude < cruise.altitude);
  assert.ok(up.speed < cruise.speed && down.speed > cruise.speed);
  assert.ok(up.indicatedClimb > 0 && up.indicatedClimb < up.climb);
  assert.ok(down.indicatedClimb < 0 && down.indicatedClimb > down.climb);
  assert.equal(up.climb, up.speed * Math.sin(up.pitch));
  assert.equal(up.turnRate, 0);
});

test('sustained input stays bounded and the result is independent of frame rate', () => {
  const flight = simulate(180, 0.325, -0.08, 20);
  const faster = simulate(180, 0.325, -0.08, 60);
  for (const key of Object.keys(flight)) {
    assert.ok(Math.abs(flight[key] - faster[key]) < 1e-6, key);
  }
  assert.ok(flight.altitude > 1000 && Math.abs(flight.climb) < 0.1);
  simulate(180, 0, 0, 30, flight);
  assert.ok(Math.abs(flight.altitude - createFlight().altitude) < 1);
});
