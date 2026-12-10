# Drone installation and controlled rollout

Drone is a per-user worker for running Pilot terminals, builds, tests, and
provider-neutral tool calls on another Mac over a trusted LAN. It is not a
GitHub Actions runner and does not use VNC, the rendezvous relay, or a cloud
control plane. Drones remain disabled unless the worker owner explicitly
configures an authorized workspace and operation permissions.

## Quick bootstrap (one step)

On a worker Mac running macOS 26 or later:

- **With Homebrew:**
  ```bash
  brew install joeblau/hb/drone && drone setup
  ```
- **With the bootstrap script (uses Homebrew if present, or downloads and verifies the notarized `Drone.zip` release):**
  ```bash
  curl -fsSL https://blau.app/made/install-drone.sh | sh
  ```
- **Non-interactive / scripted setup:**
  ```bash
  brew install joeblau/hb/drone && drone setup --workspace ~/Developer --permissions all --no-pair --yes
  # or:
  curl -fsSL https://blau.app/made/install-drone.sh | sh -s -- --workspace ~/Developer --permissions all --no-pair --yes
  ```

`drone setup` checks for `tmux`, configures the authorized workspace and
permission ceiling (defaulting to the existing workspace on upgrade, `~/Developer`
if present, or `$HOME`), installs and starts the per-user `app.blau.drone`
LaunchAgent, verifies health with `drone doctor`, and enters live pairing
(`drone pair`) so you can approve and grant Pilot with a single confirmation.

## Prerequisites and installation

- macOS 26 or later and `tmux` on both Macs.
- For a source build, use a checkout of this repository and the pinned Xcode
  toolchain. Build `DroneTools` or use `apple/bin/build-drone.sh` for a signed
  universal package.
- Direct TCP reachability between the Macs. Internet access is not required for
  LAN execution; provider and build traffic is separate and is never proxied by
  Pilot.

```bash
apple/bin/install-xcodegen.sh generate --spec apple/project.yml --project apple
xcodebuild build -project apple/made.xcodeproj -scheme DroneTools \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath /tmp/drone-release \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY='Apple Development'

```

With the Homebrew release, install the tools on the worker using
`brew install joeblau/hb/drone`. For either install method, configure the
checkout and start the per-user worker with `drone setup` or `drone install`:

```bash
drone install --workspace '/absolute/path/to/authorized/checkout' --permissions 'terminal,jobs,files,git'
drone status
drone doctor
```

Environment variables (`BLAU_DRONE_WORKSPACE` and `BLAU_DRONE_PERMISSIONS`)
remain supported for `drone install` and `drone setup`. Running `drone install`
with no workspace flag and no `BLAU_DRONE_WORKSPACE` installs the service with
execution disabled.

`BLAU_DRONE_WORKSPACE` registers the root used by typed workspace operations.
`BLAU_DRONE_PERMISSIONS` is the owner-configured ceiling for local grants; it
does not authorize every paired controller. Terminals and process jobs
intentionally run with the worker user's authority; they are not an OS sandbox.
Use trusted controllers and grant only the capabilities required for the
controlled rollout. Non-tool operations need an explicit per-controller grant,
and typed tool calls additionally need a worker-issued lease from the local
approval/control path. The hardening and recovery checklist remains a
prerequisite for broader rollout. Installation creates a per-user `app.blau.drone` LaunchAgent with
`RunAtLoad`, crash supervision, restart throttling, private state directories,
and two bounded log generations. It does not install a root daemon, cron job,
or unmanaged shell loop.

## Pairing Pilot

1. Start `droned` on the worker (for example via `drone setup`) and keep Pilot
   on the same LAN.
2. In Pilot, open **Settings > Drones**. Select a Bonjour candidate or add a
   hostname/IP and port manually. Discovery is only a reachability hint and is
   never authorization.
3. For interactive pairing, run `drone pair` (run automatically at the end of
   `drone setup`). Compare the verification code shown by Pilot with the code
   printed by `drone pair`, click **Approve** in Pilot, and confirm on the
   worker to approve and grant permissions in one step.
4. For manual/scripted pairing, compare the verification code printed by
   `drone pairings` on the worker and approve on both sides: **Approve** in
   Pilot and `drone approve <request-id>` (or `drone approve <request-id> --grant all`)
   on the worker. Use `drone reject` or **Reject** for an unexpected identity.
   A changed key requires a fresh approval and never replaces the old pin
   implicitly.
5. Confirm the worker shows Connected before selecting it in **New Terminal**.
   Offline, unauthorized, incompatible, and busy workers remain visible but
   cannot be selected. Pilot never substitutes Local or another Drone.

Each Pilot/controller and worker has independent key material in
Keychain-protected storage. No fleet-wide key exists. Private keys and provider credentials must not be copied between workers or to
Pilot. Registry and Bonjour metadata are separate from command output. Treat
job output and file/diff results as sensitive: arbitrary executed programs can
print secrets, and bounded output is not automatic redaction.

## Owner-approved controller permissions and central tools

On the worker, use the private local control socket through the CLI:

```bash
drone controllers
drone grant <controller-uuid> terminal
drone revoke-grants <controller-uuid> terminal
drone grant-tools <controller-uuid> 00000000-0000-0000-0000-000000000001 files,jobs,git 300
drone revoke <controller-uuid>
```

`controllers` lists authenticated connected controllers. `grant` requires one
of those controllers and a nonempty subset of `terminal,files,jobs,git`; it
replaces that controller's non-tool grant set. The requested permissions must
also be enabled by `BLAU_DRONE_PERMISSIONS`. Pairing, connection, and UI
visibility do not create a grant. `revoke-grants` removes only the named
permissions from that controller and works while it is disconnected. Removing
`terminal` denies new terminal requests, detaches its attachments, and stops
output delivery without terminating detached shells.

`grant-tools` requires a connected controller, the configured workspace ID, a
nonempty subset of `files,jobs,git`, and a lifetime of 1–900 seconds. It issues
an independent typed-tool lease and does not grant terminal access. The JSON
result decodes directly as `DroneToolLease`; supply it to `DroneToolClient` on
the approved controller. The lease records worker identity, controller,
workspace, a worker-assigned orchestration job ID and Unix-epoch expiry. The
worker caps outstanding tool leases at 16 per controller and 128 total.

Only the worker owner can issue or revoke grants through the mode-0600 Unix
socket; the daemon also checks the connecting UID. The LAN protocol cannot
issue grants. Clients that previously invented their own leases fail closed and
must obtain an owner-issued lease. Owner-approved controller grants (such as
`terminal`) are persisted atomically under the private worker state directory
(`grants/controller-grants.json`, mode `0600`), clamped to the active
`BLAU_DRONE_PERMISSIONS` ceiling and live pairing pins on restart, and cleared
on `drone revoke-grants` or `drone revoke`. Short-lived typed tool leases
(`grant-tools`, 1–900 seconds) intentionally expire on worker restart and must
be issued again. Provider credentials are not part of a grant.

`revoke` invalidates controller grants, tool leases, and channels immediately,
requests cancellation of running tool processes, and reports success only after
pin removal succeeds. Already accepted edits retain their recorded outcome.
Detached user terminals are not terminated by revocation. A persistence failure
returns failure while local denial remains active; repair storage and retry
revocation before restart.

Storage health is deliberately latched unhealthy after an observed storage
failure or incomplete shutdown. A later successful probe does not erase that
failure. Repair the underlying problem, preserve identity/job records, then
restart and confirm `drone doctor` succeeds before enabling further rollout.

Job records and the terminal catalog carry a `schemaVersion`. At startup, a
record or catalog that the running build cannot read, that has an unknown
version, that conflicts with another record, or whose recovery fails is moved
into a `quarantine/` directory beside it (`jobs/quarantine/` or
`terminals/quarantine/` under the worker state directory). The worker keeps serving the remaining records and
reports unhealthy storage while either quarantine directory has entries. This
happens after rolling back past a build that wrote newer records. Reinstall a
build that understands those records and move them back, or remove them
deliberately. A job record's recovery fails when its event sequence or
dropped-event counter is out of range or its history is out of order, when the
recovery notice cannot be written back within the record size limit or the
disk write fails, or when an expired record cannot be deleted. An expired
record that can be neither deleted nor moved aside (for example, because its
`jobs/` directory is read-only or immutable) is left in place, never served,
and reported as unhealthy storage rather than aborting startup; it was already
due for deletion. Startup fails only if the worker cannot move aside any other
entry, because then it would later overwrite the only copy.

Storage is also reported unhealthy while `jobs/unverified-groups/` has
entries: a job was recorded finished, or recovered after a crash, without proof
that its process group exited. Each entry names the job ID and its recorded
process group; it is kept apart from the controller's job record, which still
expires and is deleted on revocation as usual. Each restart retries the kill
and removes the entry once the group is confirmed gone. If it stays, inspect
the user's processes for leftovers from that group (a setuid descendant or a
process stuck in uninterruptible I/O), stop them, and restart. An entry with
`launching` set and no `processGroup` has no recorded group to check: after
confirming nothing from that job is running, remove the entry file and
restart.

## Execution and recovery semantics

- Remote tmux sessions survive Pilot disconnects and application restarts.
  Reattach uses stable terminal IDs and bounded output cursors. Detach is not
  terminate; **Close** is the explicit destructive action.
- One-shot jobs are idempotent per controller/key. Accepted state is committed
  before execution. Retry returns the original job instead of duplicating side
  effects. Interrupted nonterminal jobs fail explicitly as `workerRestarted`;
  they are not rerun automatically.
- Tool jobs use durable controller/request-ID correlation independent of lease
  ID, orchestration job, and expiry. A fresh owner grant in the same
  controller/Drone/workspace scope must pass the original operation permission
  check before retry, cancellation, or bounded output/cursor replay.
  Conditional edits compare and replace in one serialized workspace mutation.
- Cancellation signals the owned process group, not unrelated user processes.
  Output, history, frame size, connection queues, sessions, jobs, path lengths,
  environments, and retained replay histories are bounded.
- A network partition or unavailable worker produces an actionable offline
  state. It never silently moves a live pane to another destination.
- Transport revocation closes active channels and blocks reconnect until fresh
  approval. Detached terminals may still run processes; detachment is not
  suspension. Verify the running-work policy as part of the #327 checklist;
  do not treat detachment as proof that execution has stopped.
- Worker updates preserve identity, pins, and durable records. Protocol
  incompatibility blocks execution and requires a compatible upgrade rather
  than an unsafe downgrade. `status` and `doctor` distinguish stopped, paired,
  listening, unhealthy, and incompatible states without printing secrets.
- Sleep/wake and Wi-Fi/Ethernet changes cause supervised reconnects with fresh
  session keys. Job and terminal identities do not change. Disk-full or corrupt
  state produces a failed health check; do not delete identity or job records
  to bypass it.

## Security and operations checklist

The automated lanes cover wrong keys, replay, malformed and oversized input,
resource limits, cancellation, restart recovery, idempotency, 15 independent
worker identities, a real PTY, and a real read/edit/build/test/diff cycle.
Before a physical rollout, verify on at least two worker Macs:

- Clean install and upgrade, launch after login/reboot, and crash recovery.
- Destination selection and `hostname`/`pwd` proving execution and cwd are on
  the selected worker, with no Local fallback.
- Interactive shells, full-screen TUIs, Unicode, resize, mouse traffic, slow
  output, and several independent terminals.
- Pilot quit/relaunch, Drone restart, host reboot, sleep/wake, network
  changes, partitions, slow clients, cancellation, and reattach without
  duplicates or orphaned processes.
- Wrong-key pairing, key change, revocation, stale endpoints, protocol
  mismatch, resource exhaustion, disk pressure, and no-internet LAN operation.
- A 15-Drone registry/connection simulation and isolation of an unhealthy
  worker from the rest of the fleet.

**Current rollout record:** the coordinator verified successful CI for the
#335 implementation at `5d060f3f52dbf2ad9c236aca2e44176ec887f593`
([run 41701765935](https://github.com/joeblau/made/actions/runs/41701765935)).
This is historical automated evidence, not physical fleet acceptance or a test
of subsequent changes. The two-worker-Mac matrix, full-screen-TUI checks,
concurrent fleet load, sleep/wake, disk-pressure recovery, and signing/upgrade
results still need a dated record identifying hardware, OS, revision, commands,
and observed outcomes. Keep broader rollout disabled until these checks and
#326/#327's authorization and recovery gaps are resolved. Explicit workspace and
permission configuration is the current opt-in gate, not a completed security
certification.

## Revocation, backup, rollback, and uninstall

- **Forget and Revoke** in Pilot removes the local pin and metadata. Revoke a
  controller on the worker when replacing or retiring it. Backup and restore
  identity directories only with equivalent Keychain material and file
  permissions; a files-only backup is not a portable identity backup.
- To roll back an upgrade, stop the service, reinstall a compatible signed
  worker, and restart it. Preserve identity and pairing state when protocol
  versions match. An incompatible version is rejected rather than allowed to
  execute with weaker security.
- `drone uninstall` stops the listener and removes the LaunchAgent and release
  binaries. Identity, pairing state, configuration, and logs intentionally
  remain. Remove those directories manually only after deciding that no
  reinstallation or audit trail is needed.

Provider-neutral tool calls use the same lease-bound filesystem, process, and
Git operations as the durable job engine. A future provider adapter should map
its tools to `DroneToolClient`; it must not copy provider credentials to
Pilot or another worker. Remote terminal agents use credentials already
present on their selected Drone.
