# Pilot feature screenshots

The native capture harness renders a catalog of fictional, populated workspaces
in light and dark mode. It is intended for landing-page feature images and design
mockups. No running Docker engine, GitHub account, agent session, remote computer,
or attached phone is needed.

## Capture

Use the repository's Xcode prerequisites from [README](../README.md). Run the following commands from the
repository root.

```sh
# List the scene IDs without building anything.
apple/bin/capture-pilot-scenes.py --list

# Build once, then export all 14 scenes in both appearances at 2×.
bun run screenshots:pilot

# Iterate on selected scenes using the previous build.
apple/bin/capture-pilot-scenes.py --skip-build --scenes notes,actions,usage

# Change dimensions or capture just one appearance.
apple/bin/capture-pilot-scenes.py --scenes browser,device --appearance dark \
  --width 1600 --height 1000 --scale 2

# Export assets into the existing website's public directory.
bun run screenshots:pilot
src=apple/.build/snapshots/output
dest=workers/web/public/screenshots/cockpit
jq -r '.assets[].file' "$src/manifest.json" | while read -r name; do
  cp "$src/$name" "$dest/"
done
cp "$src/manifest.json" "$dest/"
```

The default destination is `apple/.build/snapshots/output/`. Open its `index.html`
to compare appearances and inspect images at full size. That directory is ignored
by Git. Only intentionally exported website assets need to be checked in.

Default images are 2880 × 1920 pixels (1440 × 960 logical points). `--width`
accepts 1280–2560, `--height` 800–1600, and `--scale` 1 or 2. The desktop's own
appearance is not changed. Keep the same Xcode/macOS version for pixel comparisons.
Native typography and controls can change between OS releases.

A successful run produces these files.

- `cockpit-<scene>-light.png` and `cockpit-<scene>-dark.png`.
- `manifest.json`, with the exact captured set, pixel dimensions, scale, alt
  text, and fixture date.
- `index.html`, a local review gallery with light/dark filters.

The script validates PNG dimensions and the complete requested scene matrix
before copying assets into the destination. A failed run leaves the previous
export intact. A partial run replaces the manifest with that run's subset.
Previous PNGs and unrelated files are retained. Run the full catalog for a
complete website manifest. Build and capture logs live in
`apple/.build/snapshots/`. Use `--derived-data` to choose another build cache.
`--skip-build` requires a successful earlier build and does not compile edits.

## Scenes

| Scene ID | Content |
| --- | --- |
| `workspace` | Two populated agent terminals, inspector closed |
| `editor` | Atlas API source and test results |
| `browser` | Orbit web preview beside an agent |
| `notes` | Release checklist, multiple tabs, and masked dummy configuration |
| `remote-desktop` | Four populated remote development screens |
| `docker` | Two Compose stacks, standalone services, and a stopped test container |
| `agentic-use` | Thirty days of cost, token, and cache data across five providers |
| `runners` | Eight macOS/Linux runners with idle, busy, and offline states |
| `mockups` | Orbit in the Mock-ups studio, using the native still renderer for the 3D stage |
| `actions` | Workflow successes and a failure in the inspector |
| `tasks` | Assigned project tasks in the inspector |
| `pull-requests` | Open and draft pull requests |
| `usage` | Five provider plan and credit cards |
| `device` | Web preview and a populated iPhone screen |

## What is real and what is a fixture

[SnapshotWorkbench](../apple/Tests/PilotTests/Snapshots/SnapshotWorkbench.swift)
uses Pilot’s production window controller, split view, sidebar, toolbar, pane
tabs and inspector. Notes, Docker, Runners, Mock-ups and the usage dashboard
use their production views. The terminal output, source code, web content,
remote screens and phone screens use fictional AppKit previews. They never
open a live shell, browser or remote session.

[SnapshotFixtures](../apple/Tests/PilotTests/Snapshots/SnapshotFixtures.swift)
contains the fictional Orbit and Atlas projects. It uses an in-memory SwiftData
container, an isolated preferences suite, fake Docker/runner/provider services,
fixed history dates, and no real credentials. Task ages and plan reset times are
omitted rather than tied to today's clock. The temporary preferences suite is
removed after each run.

[SnapshotCapture](../apple/Tests/PilotTests/Snapshots/SnapshotCapture.swift)
orders each test window on the macOS window server so Liquid Glass, materials
and sidebar selection appear in the image. ScreenCaptureKit captures only the
fixture window in the test process, even when another window covers it.
The harness requires a logged-in graphical session. It leaves the desktop
appearance and accessibility settings alone, so Reduce Transparency and
Increase Contrast also apply to the captures.

The normal Pilot test suite attaches both appearances of every catalog scene
to the test result. It rejects blank or transparent frames. Set
`MADE_SNAPSHOT_OUTPUT` to also write PNGs and a manifest to a directory.
Use the export command above for the local gallery.

For the live chat controls, open `NativeAgentChatPresentationTests` in the
Xcode test report. The composer test attaches the empty input, a draft and
the conversation after sending in both appearances at 160, 280, 560, 710
and 1000 points. The 710-point examples use Codex. Set
`MADE_TOOL_REVIEW_OUTPUT` in the test process to save these PNGs separately.

## Add or change a scene

1. Add a stable case, caption, and selection to
   [SnapshotCatalog](../apple/Tests/PilotTests/Snapshots/SnapshotCatalog.swift).
2. Add its deterministic data to `SnapshotFixtures` and composition to
   `SnapshotWorkbench` or
   [SnapshotSurfaces](../apple/Tests/PilotTests/Snapshots/SnapshotSurfaces.swift).
3. Regenerate and capture without `--skip-build`. Review both appearances in the
   gallery, especially text wrapping, chart labels, and scroll boundaries.
4. Update the catalog-count assertion in
   [LandingSnapshotTests](../apple/Tests/PilotTests/Snapshots/LandingSnapshotTests.swift)
   and the scene table above.

The CLI reads scene IDs from the Swift catalog so its list and validation use
one authoritative source. Keep new service dependencies injectable. Fixtures
must never fall through to a live client.

## Embed on the landing page

After exporting to `workers/web/public/screenshots/cockpit`, use the reachable
[`PilotScreenshot`](../workers/web/src/components/PilotScreenshot.astro)
component from a feature section. The site requires every source component to be
reachable from a page; [the example](examples/PilotScreenshot.astro) mirrors
the production component for reference:

```astro
---
import PilotScreenshot from './PilotScreenshot.astro';
---
<PilotScreenshot
  scene="runners"
  alt="Pilot showing an eight-machine development runner fleet"
/>
```

Astro generates full-resolution lossless WebP files from the PNGs at build
time. The web tests compare the decoded pixels in both appearances. The
component respects the `/made` base path and the site's theme preference.
The head preloads the workspace in the selected appearance. Other captures
load on approach. For custom dimensions pass the actual pixel `width` and
`height`.

The generated `index.html` gallery is a local review artifact, not a website
page. Its inline filter script violates the website's Content Security Policy,
so it must not be copied into the deployable site. The website uses only the
PNG captures and `manifest.json`. The default local gallery remains available
under `apple/.build/snapshots/output/`.
