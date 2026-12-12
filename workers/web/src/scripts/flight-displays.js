import * as THREE from 'three';

// Screen corners measured inside the two glass openings in the 1672×941
// photograph. Leave the original side tapes, lower compass and bezels exposed.
const ATTITUDE = [[380, 669], [533, 669], [373, 761], [530, 761]];
const NAVIGATION = [[1139, 666], [1327, 666], [1146, 828], [1342, 828]];

function screenGeometry(project, points) {
  const geometry = new THREE.PlaneGeometry();
  const corners = geometry.attributes.position;
  points.forEach(([x, y], i) => project(x, y).toArray(corners.array, i * 3));
  return geometry;
}

const vertexShader = `
  varying vec2 screen;
  void main() {
    screen = uv;
    gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0);
  }`;

export function buildAttitudeDisplay(project) {
  const up = new THREE.Vector3(0, 1, 0);
  const material = new THREE.ShaderMaterial({
    transparent: true,
    depthWrite: false,
    uniforms: { up: { value: up } },
    vertexShader,
    fragmentShader: `
      varying vec2 screen;
      uniform vec3 up;
      void main() {
        // Measure elevation against the world vertical in the pilot's frame.
        vec2 p = screen * vec2(155., 92.) - vec2(80., 31.);
        vec3 ray = normalize(vec3(p, -145.));
        float height = 145. * asin(clamp(dot(ray, up), -1., 1.));
        float across = dot(p, vec2(up.y, -up.x));
        vec3 sky = mix(vec3(.015,.54,1.), vec3(.015,.12,.68), smoothstep(0.,70.,height));
        vec3 ground = mix(vec3(.65,.36,.20), vec3(.10,.08,.14), smoothstep(0.,34.,-height));
        vec3 color = mix(ground, sky, smoothstep(-.5,.5,height));

        // Faint illuminated pitch ladder, horizon and fixed reference wings.
        float tick = round(height / 12.65);
        float halfWidth = mod(tick, 2.) < 1. ? 21. : 10.;
        float softness = max(1., .88 * fwidth(height));
        float ladder = (1. - smoothstep(.12,softness,abs(height-tick*12.65)))
                     * (1. - smoothstep(halfWidth-1.,halfWidth,abs(across)));
        float horizon = 1. - smoothstep(.16,softness+.25,abs(height));
        color = mix(color, vec3(.82,.95,1.), max(.43*ladder,.86*horizon));
        float wing = 1. - smoothstep(0.,1.15,abs(p.y+.45*abs(p.x)));
        color = mix(color, vec3(1.,.80,.30), wing*(1.-smoothstep(13.,21.,abs(p.x))));
        color += vec3(.3,.2,.10)*exp(-.075*dot(p,p));

        // Blend into the glass above and below without touching the controls.
        float opacity = smoothstep(0.,.2,screen.y) * (1.-smoothstep(.64,.89,screen.y));
        gl_FragColor = vec4(color, opacity);
      }`,
  });
  const display = new THREE.Mesh(screenGeometry(project, ATTITUDE), material);
  display.name = 'attitude-display';
  return display;
}

// Heading-up moving map. World positions are in metres east and north,
// including a short history of actual ground positions behind the symbol.
export function buildNavigationDisplay(project, image) {
  const terrain = new THREE.Texture(image);
  terrain.wrapS = terrain.wrapT = THREE.RepeatWrapping;
  terrain.needsUpdate = true;
  const track = Array.from({ length: 14 }, () => new THREE.Vector2());
  const bearing = new THREE.Vector2(1, 0);
  const material = new THREE.ShaderMaterial({
    uniforms: { terrain: { value: terrain }, track: { value: track }, bearing: { value: bearing } },
    vertexShader,
    fragmentShader: `
      varying vec2 screen;
      uniform sampler2D terrain;
      uniform vec2 track[${track.length}], bearing;

      float line(float d) {
        return 1. - smoothstep(.08, max(.9, .85 * fwidth(d)), abs(d));
      }

      void main() {
        vec2 p = screen * vec2(192., 162.) - vec2(78., 62.);
        mat2 heading = mat2(bearing.x, -bearing.y, bearing.y, bearing.x);
        vec2 world = heading * p;
        vec2 uv = vec2(.39, .5) + (track[0] + world * 20.) / 9000.;
        vec2 edge = abs(fract(uv) - .5);
        float coast = 1. - smoothstep(.44, .5, max(edge.x, edge.y));
        vec3 ocean = vec3(.005, .065, .185);
        vec3 color = mix(ocean, texture2D(terrain, uv).rgb, coast);
        color = color * vec3(.93, .93, .84) + vec3(.005, .016, .08);

        // The range rings stay fixed to the screen. Bearing ticks turn with north.
        float radius = length(p);
        float theta = atan(world.x, world.y);
        float arc = smoothstep(-8., 24., p.y);
        float rings = (line(radius - 62.) * .46 + line(radius - 92.) * .83) * arc;
        float ticks = line(sin(theta * 12.) * 7.6) * (1. - smoothstep(1.7, 3., abs(radius-92.)));
        float guides = .36 * line(p.x) + .17 * line(abs(p.x) - abs(p.y));
        color = mix(color, vec3(.77, .88, .94), max(guides, max(rings, ticks * arc)));
        float trail = 0.;
        for (int i = 1; i < ${track.length}; i++) {
          vec2 a = (track[i-1] - track[0]) / 20.;
          vec2 delta = (track[i] - track[i-1]) / 20.;
          float t = clamp(dot(world-a, delta) / max(.0001, dot(delta, delta)), 0., 1.);
          trail = max(trail, line(distance(world, a + t * delta)) * (1. - float(i) / ${track.length}.));
        }
        color = mix(color, vec3(.16,.85,1.), trail);
        float marker = min(p.y + 3. + abs(p.x)*.43, 9. - p.y - abs(p.x)*2.24);
        color = mix(color, vec3(1.,.98,.88), smoothstep(-.65,.65,marker));
        gl_FragColor = vec4(color, 1.);
      }`,
  });
  const display = new THREE.Mesh(screenGeometry(project, NAVIGATION), material);
  display.name = 'navigation-display';
  let sampleTime = 0;
  function update(flight, time) {
    if (time - sampleTime >= 1) {
      for (let i = track.length - 1; i > 0; i--) track[i].copy(track[i - 1]);
      sampleTime = time;
    }
    track[0].set(flight.east, flight.north);
    bearing.set(Math.cos(flight.heading), Math.sin(flight.heading));
  }
  return { display, update };
}
