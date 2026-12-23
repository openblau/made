# made

**made** (Multimodal Agentic Development Environment) is a native Apple
development environment: five Apple apps, a public website, and an optional
rendezvous relay.

- **Pilot** (macOS, internal target `Pilot`) combines terminals, editing, browser previews, GitHub work,
  device capture, simulators, remote screens, local container control (see
  [the Docker section](docs/docker-section.md)), and device mock-ups (see
  [the Mock-ups section](docs/mockups.md)).
- **Walkie** (iOS, internal target `Walkie`) supplies a trackpad, voice transcription, settings, and
  secure peer messaging.
- **Copilot** (iPadOS, internal target `Copilot`) mirrors a Pilot window with low-latency HEVC and sends
  normalized PencilKit annotations. It supports rotation, Split View, and
  Stage Manager; see [the display policy](docs/plotter-display-policy.md).
- **Trigger** (watchOS, internal target `Wingman`) sends live, short-lived terminal control gestures
  through its paired Walkie.
- **Drone** (macOS, internal target `DroneApp`) runs Pilot work on another Mac.
  Click the menu bar radar to [set up the worker](docs/drone-rollout.md#menu-bar-app),
  approve pairing, and check live activity.
- **blau.app** is the parent Next.js/OpenNext site, maintained and deployed
  separately in [joeblau/blau](https://github.com/joeblau/blau).
- **Web** is the static Astro site at [blau.app/made](https://blau.app/made).
- **Rendezvous** is a Cloudflare Durable Object WebSocket relay for encrypted
  peers that cannot discover one another locally. It cannot read peer payloads.

The peer trust, verification-code, encryption, replay, and framing design is
documented in [device pairing and FrameLink](docs/device-pairing-and-framelink.md)
and [secure messaging](docs/p2p-secure-messaging.md). The reviewed Drone execution
architecture and versioned protocol baseline are in
[Drone execution protocol](docs/drone-execution-protocol.md).
Driving a wired iPhone from the Device pane over Bluetooth HID is described in
[iPhone control](docs/iphone-control.md). For a wireless, view-only preview
using Apple's app, see [iPhone Mirroring](docs/iphone-mirroring.md).

## Project identity

The project is published as **made** — **Multimodal Agentic
Development Environment** — from [openblau/made](https://github.com/openblau/made).
The main macOS app is **Pilot**, packaged as `Pilot.app`.
`bun pilot` builds and installs it; `bun made` remains a compatibility alias.

The internal Apple target names, `app.blau.*` bundle identifiers, stored-data
keys, and peer protocol identifiers remain stable for existing installations.
The website is published at `blau.app/made`, and the relay continues to use
`rendezvous.blau.app`. Existing dependency release tags retain their original
names and checksums.

## Prerequisites

To **use Pilot**, install via Homebrew Cask:

```bash
brew install --cask joeblau/hb/pilot
```

Or download `Pilot.dmg` from the
[latest release](https://github.com/openblau/made/releases/latest), move
`Pilot.app` into Applications, and open it. macOS 26 or later is required;
Apple silicon and Intel Macs are supported. First-run setup walks through
permissions and optional developer tools. Reopen it from **Pilot > Set Up
Pilot…**. Updates are delivered automatically through Sparkle 2 (**Pilot >
Check for Updates…**). The terminal, editor, notes, and browser are included.

The prerequisites below are for **building from source**.

- macOS with **Xcode 27.x** selected by `xcode-select` (the version enforced in
  CI). The GhosttyKit and ChromiumKit bootstraps also use Xcode 27; the
  currently published GhosttyKit `blau.2` artifact was built with Xcode 26.
- [Homebrew](https://brew.sh/) for the Apple command-line tool set, including
  Fastlane for reproducible screenshot capture.
- Git LFS. Current checkouts download GhosttyKit through SwiftPM, while
  historical revisions still contain LFS pointers; keeping LFS installed makes
  bisects and old release checkouts work.
- [Bun 1.4.4](https://bun.sh/) (pinned by `packageManager`) for all Worker and
  web dependencies.
- Node.js 22.23.4 or newer for the current Astro and Vitest build tooling.
- A Cloudflare account only when running or deploying the Worker services.

The root and web TypeScript 6 pins are intentional until `astro check` and the
embedded-language tooling support TypeScript 7. The rendezvous Worker uses
TypeScript 7 directly.

XcodeGen is downloaded at a pinned version and checksum by the repository; do
not rely on an arbitrary global installation.

## Clean-checkout setup

```bash
git clone https://github.com/openblau/made.git
cd made
git lfs install
git lfs pull

bun install --frozen-lockfile
brew bundle --file apple/Brewfile
apple/bin/install-xcodegen.sh generate --spec apple/project.yml --project apple
xcodebuild -resolvePackageDependencies -project apple/made.xcodeproj
open apple/made.xcodeproj
```

SwiftPM verifies the checksummed GhosttyKit release artifact declared by the
local package in `apple/Packages/GhosttyKit`. Maintainers can reproduce and
audit that binary with [the GhosttyKit release procedure](docs/ghosttykit.md).

## Build and verify

Run these from the repository root:

```bash
# All Apple, web, and rendezvous unit tests on a Mac
bun run test:unit

# Apple project, application builds, tests, lint, and generated assets
apple/bin/install-xcodegen.sh generate --spec apple/project.yml --project apple
apple/bin/build-ci.sh
apple/bin/test.sh unit     # Compile and run the four Apple unit-test schemes concurrently
apple/bin/test.sh all      # Also run the standalone Drone integration proofs
apple/bin/lint-swift.sh --all
apple/bin/app-icon-tool.swift validate

# Web + rendezvous dependencies, lint, type/metadata checks, tests, build, audit
bun install --frozen-lockfile
bun run lint
bun run check
bun run test
bun run build
bun run audit
bun run ci

# Documentation links and repository paths
bin/check-docs.sh
```

Use `apple/bin/test.sh unit` for Pilot, Walkie, Copilot, and Drone unit tests.
Each scheme compiles and runs on its own destination. To run one lane, pass
`unit-pilot`, `unit-shared`, `unit-plotter`, or `unit-drone`. Set
`IOS_SIMULATOR_UDID` or `IPAD_SIMULATOR_UDID` to choose a simulator.

CI distributes the four suites across seven Mac mini jobs. Four Pilot jobs cover
media and the snapshot catalog, window presentation, workspace features, and all
remaining cases. To reproduce an individual Pilot job, use `unit-pilot-media`,
`unit-pilot-windows`, `unit-pilot-workspaces`, or `unit-pilot-rest` with
`apple/bin/test.sh`. Each job builds Debug against `Package.resolved`.
These jobs start alongside the application build and Drone integration proofs.
The job summary reports elapsed time from invocation through test completion,
including compilation. The `complete` job reports the span from the first
selected Apple or worker unit-test start to the last finish. The target
is under 120 seconds. A cold dependency cache or a busy runner can take longer.

Locally, Pilot builds once in `BLAU_DERIVED_DATA/unit-pilot`. The media and
window groups share one host process so their UI fixtures can use the same
display in turn. A second host runs the remaining tests. Result bundles are under
`unit-pilot/Logs/Unit`. Each scheme keeps separate build products and
SwiftPM checkouts in `BLAU_DERIVED_DATA/unit-*`. The default root is
`$TMPDIR/blau-apple-ci`. Subsequent runs reuse those directories. `apple/bin/test.sh all` also runs the
Drone protocol, lifecycle, durable-job, PTY, tool, encrypted worker, and fleet
proofs. `apple/bin/test.sh drone` runs just the Drone tests and proofs.

For the per-platform build-reuse benchmark, run `apple/bin/build-ci.sh`
followed by `apple/bin/test.sh all --serial`. The standalone `pilot`,
`shared`, and `plotter` selectors also reuse those platform builds. See the
[build-reuse measurements](docs/benchmarks/apple-ci-build-reuse.md) and the
[Drone installation and controlled rollout guide](docs/drone-rollout.md).

To lint only a branch diff, run
`apple/bin/lint-swift.sh --changed origin/main`. Suppress a SwiftLint rule only
at the narrowest declaration and explain why; do not grow the baseline.

## Local development and screenshots

```bash
# Build, install, and launch the desktop, phone, and tablet apps
bun pilot
bun drone
bun walkie
bun copilot

# Astro and rendezvous development servers through Turborepo
bun run dev

# A single service
bun run --cwd workers/web dev
bun run --cwd workers/rendezvous dev

# Demo-mode product screenshots
cd apple
fastlane snapshotAll
./bin/capture-pilot.sh
./bin/capture-wingman.sh
```

`bun pilot` uses a persistent `apple/.build/cockpit` cache, builds only the
host architecture, and compiles Swift with whole-module optimization (`-O`,
the same Swift codegen as release). Changing a file recompiles its whole
module, so rebuilds are slower than incremental builds. It verifies and reuses the pinned Chromium runtime,
caches Xcode project generation, and clones the installed app on APFS. The first
build populates the cache; later builds reuse it. Set `BLAU_PILOT_DERIVED_DATA`
to relocate it. `install-pilot-chromium.sh --skip-build` installs that local
product. The standalone `apple/bin/build-pilot-chromium.sh` command retains
optimized universal build settings; add `--local` for the development settings.
Release archives retain their timestamped signing policy.

`bun walkie` selects an available physical iPhone, and `bun copilot` selects
an available physical iPad. Connect and unlock the device, enable Developer
Mode, and let Xcode manage development signing. `bun walkie` (alias
`bun copilot`) builds the optimized Release configuration with the APNs
sandbox environment that development signing requires; `bun copilot` builds
Debug. If multiple matching devices
are connected, select one with `--device`, for example
`bun copilot --device "My iPad"`. Set `BLAU_IOS_DEVICE` for the equivalent
non-interactive selection.

For populated desktop feature scenes in both appearances, run
`bun run screenshots:pilot`. It exports 28 native-panel mockups, a manifest,
and a review gallery to `apple/.build/snapshots/output/`. See the
[Pilot screenshot guide](docs/cockpit-snapshots.md) for scene selection,
fixture editing, and website embedding. The older mobile screenshot harness
writes to `workers/web/public/screenshots/` and never requires a live peer. Both
mobile UI-test targets compile the canonical Fastlane helper at
`apple/Tests/UITestSupport/SnapshotHelper.swift`. To update it, replace only that
file with Fastlane's upstream helper, reapply the local Swift 6 `@MainActor`
compatibility annotations, and retain the upstream `SnapshotHelperVersion`
marker; do not add target-local copies. Regenerate the Xcode project and run
`fastlane snapshotAll` to verify the update.

## Deployment and secrets

Production deployment and rollback are owned by the protected GitHub
`production` environment and the pinned workflows. See
[production operations](docs/operations.md) for the exact commands, Cloudflare
token scope, endpoint verification, and rollback procedure. Tagged macOS and
TestFlight builds use the separate protected `apple-release` environment; see
[Apple releases](docs/apple-releases.md) for the signing material, App Store
Connect setup, tag convention, and release behavior.

For an authorized manual deployment using the lockfile-installed Wrangler:

```bash
bun run --cwd workers/web deploy
bun run --cwd workers/rendezvous deploy
```

Never commit credentials, local `.env` files, signing material, pairing keys,
or Cloudflare tokens. Local Worker values belong in untracked `.dev.vars`
files. Production values belong in the GitHub `production` environment or
Cloudflare's encrypted secret store. Xcode signing is configured by the local
developer account, not checked-in certificates.

## Security

Pilot Notes is a local plaintext scratchpad. Its value masking is only a visual
shoulder-surfing aid; it is not encryption or a password manager.

Please report vulnerabilities privately using the process in
[SECURITY.md](SECURITY.md). Do not open a public issue for an unpatched
security problem.

## Contributing

Generated Xcode project changes must match `apple/project.yml`; CI regenerates
the project and rejects drift. Use [CLAUDE.md](CLAUDE.md) as portable repository
guidance for contributors and coding agents. Work is tracked in
[GitHub Issues](https://github.com/openblau/made/issues), not by adding stale
source line references to [TODOS.md](TODOS.md).

## Optional Chromium browser

Pilot's Chromium-backed browser panel is opt-in; clean Debug and Release builds continue to use WebKit without downloading CEF. Validate the immutable artifact lock with `bash apple/bin/package-chromiumkit.sh manifest`, then follow the [Chromium browser guide](docs/chromium-browser.md) and [ChromiumKit setup](apple/Packages/ChromiumKit/README.md) to install, build, run `apple/bin/test-chromium-runtime.sh`, sign, and validate the Chromium configuration.
