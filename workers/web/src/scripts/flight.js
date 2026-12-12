// Small-angle, coordinated flight about cruise. SI units and radians throughout.
// The jet is trimmed so that pitch relative to cruise is the flight path angle.
const GRAVITY = 9.80665;
const CRUISE_SPEED = 105;
const CRUISE_ALTITUDE = 1320;

export function createFlight() {
  return {
    bank: 0, rollRate: 0, pitch: 0, pitchRate: 0,
    heading: 0, turnRate: 0, speed: CRUISE_SPEED, east: 0, north: 0,
    altitude: CRUISE_ALTITUDE, climb: 0, indicatedClimb: 0,
  };
}

export function advanceFlight(flight, dt, commandedBank, commandedPitch) {
  // Substeps keep the damped angular response stable across display rates.
  const steps = Math.ceil(dt * 120);
  if (!steps) return;
  const h = dt / steps;
  for (let i = 0; i < steps; i++) {
    // A gentle return to cruise altitude keeps sustained input bounded.
    const trim = (CRUISE_ALTITUDE - flight.altitude) / 3000;
    flight.rollRate += (16 * (commandedBank - flight.bank) - 6.8 * flight.rollRate) * h;
    flight.pitchRate += (9 * (commandedPitch + trim - flight.pitch) - 5.4 * flight.pitchRate) * h;
    flight.bank += flight.rollRate * h;
    flight.pitch += flight.pitchRate * h;

    // Specific thrust balances drag at cruise. Climbing costs kinetic energy,
    // and a bank increases the lift required to support the aircraft's weight.
    const speedRatio = flight.speed / CRUISE_SPEED;
    const load = 1 / Math.cos(flight.bank);
    const drag = 0.8 * speedRatio ** 2 + 0.2 * (load / speedRatio) ** 2;
    const thrust = 1 + 0.035 * (CRUISE_SPEED - flight.speed);
    flight.speed += (thrust - drag - GRAVITY * Math.sin(flight.pitch)) * h;

    flight.turnRate = GRAVITY * Math.tan(flight.bank) / flight.speed;
    flight.heading += flight.turnRate * h;
    const groundDistance = flight.speed * Math.cos(flight.pitch) * h;
    flight.east += groundDistance * Math.sin(flight.heading);
    flight.north += groundDistance * Math.cos(flight.heading);
    flight.climb = flight.speed * Math.sin(flight.pitch);
    flight.altitude += flight.climb * h;
    // The pressure instrument lags the actual rate of climb.
    flight.indicatedClimb += (flight.climb - flight.indicatedClimb) * (1 - Math.exp(-h / 1.6));
  }
}
