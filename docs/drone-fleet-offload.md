# Drone fleet offload — Pilot → Drone architecture and operational runbook

This document describes the complete Pilot-to-Drone fleet offload architecture
(`fleet.v1`), its security boundaries, wire and local state contracts, and the
9-step smoke test sequence. For the base Noise IK transport and terminal/tool
protocol, see [Drone execution architecture and wire protocol](drone-execution-protocol.md).
For installation, LaunchAgent lifecycle, and rollout checklists, see
[Drone installation and controlled rollout](drone-rollout.md).

## 1. Architecture overview

- **Pilot** (primary Mac) is the single brain: it authenticates to GitHub,
  clones and manages repositories, maintains the fleet `worktrees.json`
  recovery map, benchmarks links, schedules work across nodes, and ships git
  bundles to Drones.
- **Drones** (headless Mac Minis running `droned` under per-user `launchd`) are
  pure execution endpoints: they receive synced git worktrees, execute AI agent
  harnesses locally using Keychain-held tokens, and stage requested harvest
  artifacts. Drones hold **no** GitHub credentials and never authenticate to
  any git remote.
- **Transport:** Every Pilot-to-Drone link — whether on a local LAN or across a
  Tailscale tailnet via IP or MagicDNS — uses the same pinned-peer Noise IK
  authenticated TCP transport (`DroneLANTransport` + `DroneSecureChannel`).
  There is no plaintext fallback, no fleet-wide shared key, and no cloud
  control plane.

## 2. Worktree sync — `toolSync` (git bundle edition)

### Why git bundles

- Integrity is enforced by git's object database and packfile checksum; any
  corrupt byte fails bundle verification or `git fetch` atomically without
  mutating the working tree.
- No custom hashing or per-file diff manifests are needed on Pilot: git's
  packfile is the delta.
- Bundles carry no remote URLs and no credentials, so Drones can never push.

### Wire contract and chunking

`DroneToolSyncRequest` (`kind: "toolSync"`, requiring the `git` tool lease
permission) carries:

- `workspace_id`: validated ASCII identifier (1–128 bytes, starts with
  alphanumeric, `[A-Za-z0-9._-]`, no `..`, never ending in `.` or `.lock`).
- `bundle`: raw or zstd-compressed bytes produced by `git bundle create`.
- `tip`: 40-char (SHA-1) or 64-char (SHA-256) hex `HEAD` commit SHA.
- `base_ref`: optional ref the Drone last fast-forwarded to.
- `compression`: `"none"` or `"zstd"`.
- Multi-chunk transfer fields (when the bundle exceeds
  `DroneLimits.maxSyncChunkBytes` = 512 KiB, up to
  `DroneLimits.maxToolSyncTotalBytes` = 256 MiB and 2,048 chunks):
  `transfer_id`, `chunk_index`, `total_chunks`, `total_bytes`, and
  `bundle_sha256`.

When `binary.v1` is negotiated, `toolSync` uses compact binary framing
(`BinaryKind.toolSync`). Non-final chunks return `toolSyncChunkAck`
(`transfer_id`, `chunk_index`, `received_bytes`); the final chunk returns
`toolSyncResult` (`{ "status": "ok", "tip": "<sha>", "object_count": N }`).

### Pilot side (`DroneGitBundleSync`)

1. `DroneGitBundleSyncPlanner` tracks each workspace's last acknowledged SHA at
   `refs/sync/<workspace_id>`.
2. On first sync (or when the tracking ref is absent), `DroneGitBundleBuilder`
   creates a full bundle (`git bundle create <file> HEAD`); on subsequent syncs,
   it creates a delta bundle (`git bundle create <file> <base_ref>..HEAD`).
3. `DroneBundleCompressionPolicy` selects wire compression from the drone's
   active benchmark (`none` for `local`, `zstd` for `tailnet`, `remote`, or
   missing/expired measurements).
4. `DroneGitBundleHeader` verifies the bundle v2/v3 signature, `PACK` header,
   and packfile checksum; `DroneToolClient.toolSync` chunks and ships the
   payload over the Noise link. On ack, Pilot advances
   `refs/sync/<workspace_id>` and updates `worktrees.json`.

### Drone side (`DroneWorkspaceSyncEngine`)

1. Acquires the unified workspace/machine lock gate (`DroneMachineLockGate` /
   `DroneMachineStateGate`), transitioning `idle → syncing`.
2. Reassembles chunks (if chunked), verifies `bundle_sha256`, decompresses zstd
   within the 256 MiB bound (protecting against decompression bombs), validates
   the git bundle header, and confirms the bundle's `HEAD` matches `tip`
   **before** touching git state.
3. First sync initializes `mirror.git` via `git clone --mirror` and checks out
   `worktree`; subsequent syncs run `git fetch <bundle> '+refs/*:refs/*'`,
   fast-forward the working branch to `tip`, and reset the working tree
   (`git checkout -f`).
4. Discards any unharvested staging artifacts from prior jobs before wiping the
   tree, records the synced tip, releases the lock (`syncing → idle`, or
   directly `syncing → draining` if a drain was requested mid-sync), and
   returns `toolSyncResult`.

### Failure modes and job ordering

| Error code (`DroneWireErrorCode`) | Retryable | Trigger and tree state |
| --- | --- | --- |
| `tip_mismatch` | No | Advertised `tip` differs from bundle `HEAD`; rejected before fetch, tree unchanged |
| `bundle_apply_failed` | No | Corrupt bundle bytes, checksum mismatch, decompression error, or git fetch failure; tree remains at previous tip |
| `workspace_locked` | Yes (`retry_after_ms`) | Active job or overlapping sync holds the unified gate; `DroneWorkspaceSyncEngine.withAutoRetry` backs off and retries |
| `sync_required` | No | Job `create` arrived before a completed `toolSync` for that workspace |
| `drone_draining` | Yes (reroute) | Drone is draining for maintenance; scheduler redirects to another idle node |

**Job ordering gate:** `toolSync` must complete cleanly for a workspace before
a `create` envelope targeting that workspace is accepted (`requireSynced`).

## 3. Secrets — Keychain-backed (`DroneKeychainSecretStore` & `DroneSecretScrubber`)

- Agent CLI credentials are stored in the drone user's macOS login Keychain
  under service `app.blau.drone.secrets`.
- `DroneKeychainSecretStore.addSecret` invokes `/usr/bin/security` directly
  (never through a shell):
  `security add-generic-password -U -s app.blau.drone.secrets -a <name> -w <value> -T <droned-binary-path>`.
  The `-T` ACL restricts silent Keychain reads to the installed `droned` binary
  after one-time setup authorization.
- Headless Mac Minis must keep the login Keychain unlocked (auto-login
  satisfies this). Locked Keychain operations fail closed with
  `DroneKeychainSecretError.keychainLocked` (`errSecInteractionNotAllowed`).
- Bootstrap commands: `drone setup --secrets` and
  `drone secrets add <name> <value>` write items, perform an immediate
  round-trip read-back verification (`find-generic-password`), and persist
  only reference metadata (`name`, `keychain_service`, `created_at`,
  `verified_at`) in `secret-refs.json` (mode `0600`). Plaintext values are
  never written to disk, frames, logs, or persisted request JSON.
- `drone revoke` (and `secrets-revoke`) calls `security delete-generic-password`
  per tracked reference and clears `secret-refs.json`.
- At spawn time, `toolRun` and agent `create` carry `envReferences` (at most 16
  bindings). `DroneSpawnEnvironmentBuilder` validates every target env var name
  against `DroneAuthorization.isValidSecretEnvironmentName` (rejecting `PATH`,
  `HOME`, `SHELL`, `DYLD_*`, `LD_*`, `BASH_FUNC_*`, `GIT_SSH*`, `NODE_OPTIONS`,
  `PYTHONPATH`, and other injection vectors), resolves secrets in memory into
  the child process environment, and builds a `DroneSecretScrubber` +
  `DroneStreamingSecretScrubber` that strips lines matching decrypted values
  (including ANSI-split, URL-encoded, Base64, and hex variants) across chunk
  boundaries before any output hits the wire or logs.

## 4. Agent harness grants and detached execution (`DroneAgentHarnessRegistry`)

- **Grant tier:** `DroneControllerPermissions.agent` is an explicit grant tier
  beyond `terminal`, `files`, `jobs`, and `git` (excluded from the `all`
  shorthand). Holding `jobs` or `all` alone is insufficient for agent harness
  dispatches or `envReferences`. Tool leases carrying `agent` allow lifetimes
  up to 3,600 seconds (`DroneToolLeaseRegistry.maximumAgentLifetime`).
- **Separate resource caps (`DroneAgentResourceCaps` & `DroneAgentQuotaGate`):**
  Agent jobs draw from an independent quota bucket rather than the generic jobs
  bucket:
  - Concurrent agent jobs: 4 default (16 ceiling).
  - Duration: 3,600 s default (14,400 s ceiling).
  - Memory cap: 4 GiB default (64 GiB ceiling).
  - Output cap: 16 MiB default (64 MiB ceiling).
- **Local resolution:** `create` carries `harness` and optional
  `commandTemplate`. `DroneAgentHarnessRegistry` resolves known harnesses
  (`claude-code`, `codex`, `cursor-cli`, `antigravity-cli`, `grok-build`,
  `opencode`) and optional operator overrides from local `harnesses.json`
  (validated for ownership, non-world/group-writable permissions, non-symlink,
  and 256 KiB size cap). Missing or disabled harnesses return
  `harness_unavailable`.
- **Detached tmux execution and scrollback resume:** `DroneAgentSessionManager`
  runs agent jobs in detached `tmux` sessions so Pilot disconnects never kill
  running agents. On reconnect, Pilot resumes scrollback from its last
  acknowledged offset via `DroneAgentScrollbackBuffer`, receiving an explicit
  `outputGap` error if requested bytes fell out of the bounded buffer.

## 5. Bootstrap and Brewfile (`DroneBootstrapManifest`)

A fresh `drone setup` and **Install & Start** in Drone use
`~/Developer/Drone`, allow terminals, jobs, files, and Git, and start a per-user
`app.blau.drone` LaunchAgent. Use `drone setup --install-agent-tools`
or select the Homebrew checkbox to run `brew bundle --no-upgrade`
once with the [Drone Brewfile](../packaging/drone/Brewfile).

```brewfile
# Drone node agent harnesses
cask "claude-code"       # Anthropic
cask "codex"             # OpenAI
cask "cursor-cli"        # Cursor
cask "antigravity-cli"  # Google
cask "grok-build"        # xAI
brew "opencode"          # homebrew-core, tracks v2, pulls ripgrep
```

- `DroneBootstrapper.bootstrapOnceIfNeeded` writes the Brewfile into the
  private worker state directory (`0600`), executes `brew bundle` with
  `HOMEBREW_NO_AUTO_UPDATE=1`, records installed formula/cask versions and the
  Brewfile SHA-256 into `bootstrap-manifest.json` (`0600`), and skips
  subsequent bundle installs.
- `DroneBootstrapper.runDoctorChecks` (`drone doctor` after opt-in or
  with `--brewfile`, unless disabled by `--skip-brew-check`) checks that every
  harness binary (`claude`, `codex`, `cursor-agent`, `agy`, `grok`, `opencode`)
  exists as an executable regular file on `PATH` and treats `brew bundle check`
  as the pass-fail gate.

## 6. Throughput benchmark (`DroneThroughputBenchmark`)

`drone doctor --bench` (or Pilot's `DroneThroughputBenchmarker`) measures link
characteristics over the authenticated Noise channel:

1. Runs 3 lightweight RTT ping probes to measure `latency_ms`.
2. Streams 64 MiB (`DroneBenchmarkConstants.defaultTotalBytes`) in 256 KiB
   chunks (`benchmarkProbe` / `benchmarkAck`, binary-framed under `binary.v1`),
   verifying echoed byte counts and streaming SHA-256 digests to compute
   `throughput_mbps`.
3. `DroneLinkClassifier` assigns `link_class`:
   - `local`: `latency_ms < 5` and `throughput_mbps > 500` → uncompressed git
     bundles (`compression: "none"`).
   - `tailnet`: `latency_ms <= 50` (including `< 5 ms` with `<= 500 Mbps`) →
     zstd-compressed bundles (`compression: "zstd"`).
   - `remote`: `latency_ms > 50` → zstd-compressed bundles
     (`compression: "zstd"`).
4. `DroneBenchmarkCache` expires measurements after 24 hours and invalidates
   them immediately on reconnect. Missing or expired benchmarks default to
   `zstd` compression regardless of drone advertisement.

## 7. Machine status, single-gate locking, and scheduling

### Worker state machine (`DroneMachineStateGate`)

- States: `idle`, `busy`, `syncing`, `draining`.
- Workspace lock and busy state are enforced as a single atomic gate: only an
  `idle`, non-draining worker can enter `syncing` or `busy`.
- Persists `machine-state.json` (`0600`) under the worker state directory;
  restart recovery restores `drain_requested` while never carrying stale locks
  from a prior process.
- `drone drain` sets `drain_requested`: if `idle`, transitions immediately to
  `draining`; if `busy` or `syncing`, lets the active operation finish and
  transitions directly to `draining` without ever passing through `idle`, while
  immediately rejecting new work with `drone_draining`. `drone resume` clears
  the drain flag and returns to `idle`.
- Every 10 seconds (`DroneProtocol.heartbeatIntervalSeconds`, 30-second
  freshness timeout), the worker emits a `heartbeat` carrying `status` and
  `active_job_id`.

### Pilot scheduler (`DroneFleetScheduler`)

- Filters paired nodes to fresh (heartbeat within 30 s), `.idle` drones that
  match `requiredHarness` and `requiresAgentGrant`.
- Ranks eligible candidates deterministically by highest `linkClass`
  (`local` > `tailnet` > `remote`), highest `throughputMbps`, lowest
  `latencyMs`, then `hostname` and `droneId`.
- Returns `.assign(droneId, hostname, compression)` when a node is free, or
  `.queued(position, estimatedWaitSeconds)` using a bounded queue (default 256
  requests) and multi-server ETA derived from active job progress and recent
  duration samples (excluding `.draining` nodes).
- Calling `rebalanceAfterDrain` when a drone enters `.draining` immediately
  redirects queued or interrupted work to remaining eligible idle nodes.

## 8. Harvest hook (`DroneHarvestManager`)

- `create` accepts an optional `DroneHarvestSpec` (`patterns`: 1–64 relative
  paths or globs, `discard_unharvested`: default `true`).
- After job completion, `DroneHarvestManager` scans the workspace root with
  strict symlink-escape prevention, scan-count and depth limits, and packages
  matched files into a deterministic tar archive capped at 64 MiB and 1,024
  files under `<worker-state>/harvest/<workspace_id>/<job_id>/harvest.tar`
  (exposed via wire path `.drone-harvest/<workspace_id>/<job_id>/harvest.tar`).
- The worker notifies Pilot via `harvestReady` (and
  `DroneToolCompletionBody.harvestArtifact`) with `byte_count`,
  `included_paths`, and `sha256`.
- Pilot reads the staged archive in bounded chunks via `toolRead` with `offset`
  before the next `toolSync` runs `discardUnharvested` and resets the tree. By
  default, unharvested output is discarded on the next sync.

## 9. Worktree registry (`DroneWorktreeRegistry` — `worktrees.json`)

- Pilot maintains `worktrees.json` in Pilot's Application Support directory
  (or `$BLAU_PILOT_ROOT/worktrees.json` in isolated tests), bounded to 4,096
  records and 4 MiB.
- Each `DroneWorktreeRecord` maps `workspace_id` to:
  - `drone_hostname`
  - `last_synced_tip` (validated git SHA)
  - `active_job_id` (optional)
  - `updated_at` (ISO-8601 timestamp)
- Updated atomically (temp file + mode `0600` + atomic rename) on every
  `toolSync` completion (`recordSync`), job creation (`recordJobCreate`), and
  job completion (`clearActiveJob`).
- After a Pilot crash or restart, `loadRecoveryMap()` reloads `worktrees.json`
  so Pilot can reattach active jobs and verify last synced tips without losing
  track of fleet state. `DroneFleetWorktreeStatusSummary` renders fleet-wide
  table and JSON status views.

## 10. Tailscale integration (`DroneTailscaleResolver`)

- Drones may be addressed by:
  - Tailscale IPv4 (`100.64.0.0/10`, RFC 6598 CGNAT) → `tailscale_ipv4`
  - Tailscale IPv6 (`fd7a:115c:a1e0::/48`) → `tailscale_ipv6`
  - MagicDNS hostnames (`*.ts.net` or short hostnames expanded with a configured
    tailnet domain) → `magic_dns`
  - Direct LAN hostnames or private IPs → `lan_host`
- Unspecified (`0.0.0.0`, `::`), broadcast, multicast, and malformed addresses
  are rejected fail-closed.
- Every resolved entry normalizes to `DroneEndpoint.hostPort`, exercising the
  exact same pinned Noise IK TCP transport on LAN and WAN. No IPs are
  hardcoded; adding a Mac Mini simply appends another validated entry to
  Pilot's dynamic pairing host list (bounded to `DroneLimits.maxPairedWorkers`
  = 32).

## 11. Smoke test sequence and automated verification

The end-to-end fleet offload acceptance sequence covers 9 scenarios:

1. **Bootstrap & doctor clean:** Single Mac Mini bootstrapped once from
   [packaging/drone/Brewfile](../packaging/drone/Brewfile); `drone doctor`
   passes both `PATH` binary checks and `brew bundle check`.
2. **Full bundle sync:** Initial `toolSync` of a 3-file repository initializes
   `mirror.git` and `worktree` matching the advertised `tip`.
3. **Delta bundle sync:** Modifying one file produces a delta bundle from
   `refs/sync/<workspace_id>..HEAD`; only the incremental pack transfers and
   the worktree advances cleanly to the new `tip`.
4. **Corrupt bundle rejection:** Flipping a byte in the bundle returns
   `bundle_apply_failed`; the working tree stays untouched at the previous tip.
5. **Workspace lock and auto-retry:** Attempting `toolSync` while an active job
   holds the unified gate returns `workspace_locked` with `retry_after_ms`;
   auto-retry succeeds once the job releases the gate.
6. **Detached agent job with Keychain token & reconnect resume:** Dispatch an
   agent job with `envReferences` under an `agent` grant; job runs detached in
   `tmux` while output scrubbing strips secret lines; Pilot disconnects,
   reconnects, and resumes scrollback from the last acknowledged offset.
7. **Harvest and clean next sync:** A `DroneHarvestSpec` packages generated
   files into `.drone-harvest/.../harvest.tar`; Pilot reads the archive via
   `toolRead`; the next `toolSync` discards unharvested output and starts clean.
8. **Multi-node Tailscale benchmark and scheduling:** Pair a second Mac Mini over
   Tailscale IP or MagicDNS; the 64 MiB benchmark classifies each link (`local`
   vs `tailnet`/`remote`), sets bundle compression accordingly, and
   `DroneFleetScheduler` routes work by link class and throughput capacity.
9. **Mid-fleet drain redirection:** Running `drone drain` on one worker lets
   its active work finish, transitions it to `draining`, and redirects queued
   and new jobs to remaining idle nodes.

Run the automated verification lanes:

```bash
apple/bin/test-drone-fleet-smoke.sh
apple/bin/test.sh drone
bin/check-docs.sh
```
