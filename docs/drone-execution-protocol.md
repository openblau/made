# Drone execution architecture and wire protocol

Status: protocol baseline plus #335 execution foundation; #326–#328 acceptance remains incomplete

Tracking: [#317](https://github.com/openblau/made/issues/317),
[#318](https://github.com/openblau/made/issues/318), and
[#320](https://github.com/openblau/made/issues/320)

The baseline below specifies the trust and transport contract. #335 added
Drone destinations, launchd service, remote PTYs, durable jobs, and typed tools.
The Pilot-to-Drone fleet offload extension (`fleet.v1`) builds on this contract
with git-bundle worktree sync (`toolSync`), Keychain-backed secret references
(`envReferences`), the `agent` grant tier, 64 MiB throughput benchmarking,
10-second machine status heartbeats, and post-job harvest packaging. These
implementations do not yet establish production rollout readiness. See the tool
contract, fleet offload extensions, and implementation limits below, the
[Drone fleet offload architecture and runbook](drone-fleet-offload.md), and the
[controlled rollout guide](drone-rollout.md).

## Decision and roles

Pilot is the **controller**. A Drone worker (`drone`, with persistent process
`droned`) owns execution. The controller initiates one direct TCP connection to
a selected worker; that connection owns requests and streams until it fails or
is replaced. A worker accepts multiple authenticated controller connections,
but only one active connection per controller identity may attach a particular
session. Revoking that identity closes all of its connections.

A controller registry must support at least 15 independently paired workers;
the v1 resource budget reserves 32 worker slots. Each worker is paired and
revoked independently. Bonjour `_blau-drone._tcp` advertisements contain only a
readable, rotatable service instance identifier (`<slug>-<random-hex>`) and
bounded TXT discovery hints (`version`, `name`, `host`, `model`, `chip`). Names,
hostnames, TXT records, IP addresses, and reachability are discovery hints,
never identity or authorization.

The worker runs as the checkout-owning user, never root. It alone maps opaque
workspace IDs to registered local roots and owns terminal/job/session state.
Remote sessions survive controller disconnect. Pilot never treats transport
loss as permission to terminate execution.

## Trust boundary and reusable security pieces

The trust boundary is the authenticated, per-pairing session established after
TCP connect and before the first execution envelope. Discovery, socket
metadata, unauthenticated handshake bytes, decoded JSON, environment values,
stream offsets, and reconnect requests are untrusted. No execution state may
change before pinned-peer authentication and envelope validation succeed.

- Reuse `DeviceIdentity.parsePeerPublicKey`, X25519 key generation, and the
  existing Keychain accessibility policy. Do **not** reuse its singleton local
  identity or singleton peer account. Drone identities and pins need separate
  namespaced stores: `app.blau.drone.identity.controller`,
  `app.blau.drone.identity.worker`, and
  `app.blau.drone.pairing.<role>.<stable-peer-id>`. Stable peer IDs are local
  registry keys, not claimed Bonjour identity. Key changes require a new
  verification ceremony and never replace a pin in place.
- Reuse `PeerSyncAuthenticator.pairingCode` for the two-sided verification
  display. Its single-peer authentication envelope and pin are not Drone
  stores. Pairing UI and revocation must be keyed by the registry peer ID.
- Reuse FrameLink's bounded length-prefix decoder pattern, replay window,
  direction-specific ChaChaPoly protection, and fail-closed record handling.
  `FrameLinkSecureSession` itself remains media-specific and is not a Drone
  session store.
- Reuse the pinned-peer `NoiseIK` handshake, `PacketCodec`, `CryptoCore`, and
  `ReplayWindow` for the protocol proof. The controller is the Noise initiator
  and already pins the worker; the worker requires the recovered controller key
  to equal that pairing's pin. Noise payloads carry bounded version/capability
  hellos inside the authenticated handshake. Fresh ephemeral keys make records
  from prior connections invalid.

Production code must not silently fall back to an unpinned key, a fleet-wide
key, plaintext TCP, or relay-provided identity. Discovery/UI registry policy is
#321 work.

## Pairing and LAN transport

`DroneIdentityStore` and `DronePairingStore` keep private identities, approved
pins, and the bounded peer-ID index in the existing Keychain storage with
`AfterFirstUnlockThisDeviceOnly` accessibility. Controller and worker accounts
are separate even when they share a process. A controller store supports 32
independent workers; no identity or session key is shared between pairings.
Approval compares the expected old pin, so an unknown key cannot replace an
existing key and a changed key requires an explicit replacement decision.
Rejecting a request leaves the old pin untouched. Duplicate keys under distinct
local peer IDs are rejected.

Pairing starts only after a direct TCP connection. Each side sends a bounded
announcement containing a public key and fresh random nonce, then displays the
same `PeerSyncAuthenticator.pairingCode`. The local peer ID and any discovery
label are not inputs to identity or authorization. Only after approval on the
appropriate side does the controller start pinned Noise IK on that connection.
The worker holds at most one bounded Noise message while its approval is
pending. Rejection, timeout, malformed announcements, or a second pre-approval
record closes the connection. Pairing announcements cannot carry execution
envelopes.

`DroneLANTransport` owns the production `NWConnection`/`NWListener` path and
exposes connection IDs, local peer IDs, validated envelopes, approval requests,
and disconnect events to later lifecycle supervisors. Ordinary reconnects load
the per-peer pin and derive fresh Noise session keys. Revocation deletes the
pin and immediately cancels every active connection for that local peer ID;
normal reconnect remains blocked until another approval ceremony. Transport
disconnects do not mutate `DroneSessionID`, `DroneJobID`, or terminal state.

The listener limits unauthenticated connections to eight. The normal handshake
deadline is eight seconds. A valid pairing announcement starts a single
two-minute window for both owners to approve and finish the handshake. A
second announcement cannot extend it. If a worker disconnects before the
first authenticated connection, Pilot can request approval again for the
same pinned identity. A previously verified connection never falls back to
fresh approval on disconnect.

Established connections use five-second heartbeats and a 15-second valid-record
timeout. Optional Bonjour publication accepts only a rotatable ASCII service
instance identifier and publishes bounded TXT discovery hints (`version`,
`name`, `host`, `model`, `chip`). It never publishes pins, identity keys,
registry IDs, workspace paths, or session material. No transport diagnostics
contain keys or payloads.

## Version and capability negotiation

The Noise initiator payload is a `DroneHello` containing at most eight
`UInt16` versions and 32 capability strings (each at most 64 UTF-8 bytes). The
worker selects the highest mutually supported version and returns it with the
intersection of capabilities. No common version fails the handshake. Unknown
capabilities are ignored; unknown message kinds or an unsupported envelope
version fail validation and close the connection after an authenticated
protocol error when one can be sent.

Version 1 is the only version defined here. `DroneProtocol.supportedCapabilities`
advertises `terminal.v1`, `terminal.v2`, `tools.v1`, `tools.v2`, `binary.v1`,
`binary.v2`, `fleet.v1`, `leases.v1`, `events.v1`, `ports.v1`, `portForward.v1`,
`mux.v1`, `flow.v1`, `pipe.v1`, `pipe.v2`, `pipe.v3`, `toolSync.clean.v1`,
`transfer.v1`, and `exec.v1`. When both
peers negotiate `binary.v1`, binary-heavy envelopes (`output`, `input`,
`toolOutput`, `toolReadResult`, `toolEdit`, `toolSync`, `benchmarkProbe`, `transferChunk`, `execOutput`, and `execInput`)
use compact binary framing prefixed with magic byte `0x01`, while smaller
control envelopes stay canonical JSON. New optional capabilities and new
message kinds require a negotiated capability; changing the meaning or retry
semantics of an existing kind requires a protocol major-version bump.
Receivers may ignore unknown JSON object fields but must enforce all known
field bounds. JSON uses UTF-8, and canonical encoding uses sorted keys. Numeric
wire prefixes and secure-packet headers are big-endian.

The outer TCP format is:

```
UInt32 payloadLength || payload
```

A handshake payload is one bounded Noise message. An application payload is the
existing version/type/counter ChaChaPoly packet. Its `reliableControl` plaintext
is one `DroneEnvelope`. Zero, over-budget, truncated-after-disconnect, unknown
packet type, bad authentication tag, and replayed records are rejected without
allocating attacker-selected buffers.

## v1 identifiers and schemas

`DroneSessionID` identifies a persistent remote terminal session and is also
the terminal ID exposed to Pilot. `DroneJobID` independently identifies a
typed job; a later job API must not overload terminal IDs. Request IDs are
UUIDs used for correlation. Create requests also carry a 16–128 byte ASCII
idempotency key, unique within one controller/worker pairing. Session/job IDs
are worker-generated, never controller-selected paths or process IDs.

Every envelope contains `version`, `kind`, optional `requestID`, optional
`sessionID`, optional `idempotencyKey`, and a typed `body`. The implemented
Swift schema is `DroneEnvelope`; the required shape is:

| Kind | Body | Required correlation/state |
| --- | --- | --- |
| `create` | workspace ID, allowed environment, columns, rows; optional `workspaceKey`, `envReferences`, `harness`, `commandTemplate`, `harvest`, `pipe` | request + idempotency key; no session yet; workspace must be synced when fleet sync is active |
| `created` | empty | original request + assigned session |
| `attach` | last received output sequence/byte offset | request + existing session |
| `attached` | empty | attach request + session |
| `input` | bounded bytes; `offset` for a pipe | request + attached session |
| `resize` | columns, rows | request + attached session |
| `output` | sequence, byte offset, bytes, final flag | session stream; no request |
| `detach` / `detached` | empty | request + session; execution continues |
| `close` / `closed` | empty | request + session; explicitly destructive |
| `cancel` / `cancelled` | empty | request + session; process-group cancellation, session retained |
| `reconnect` / `reconnected` | resume sequence/offset | request + detached session |
| `resync` / `ack` | empty | request + session; reset replay to a fresh visible snapshot |
| `ack` | empty | accepted input/resize/resync request + session |
| `heartbeat` | empty (legacy liveness) or `DroneHeartbeatBody` (`status`: `idle` / `busy` / `syncing` / `draining`, optional `active_job_id`) | authenticated connection liveness and machine status every 10 s |
| `error` | stable error code, retryable flag, optional `retry_after_ms` | related request/session when available |
| `toolSync` | `workspace_id`, git bundle bytes, `tip`, optional `base_ref`, `compression` (`none` / `zstd`), optional chunk framing (`transfer_id`, `chunk_index`, `total_chunks`, `total_bytes`, `bundle_sha256`) | request + lease + idempotency key; requires `git` lease permission |
| `toolSyncChunkAck` | `transfer_id`, `chunk_index`, `received_bytes` | non-final chunk ack for multi-chunk `toolSync` |
| `toolSyncResult` | `status` (`"ok"`), `tip`, `object_count` | final `toolSync` completion ack |
| `benchmarkProbe` | `probe_id`, `chunk_index`, `total_chunks`, `total_bytes`, `payload` | request ID; authenticated link throughput probe |
| `benchmarkAck` | `probe_id`, `chunk_index`, `received_bytes`, `total_received_bytes`, `complete`, optional `server_processing_ms` | request ID; chunk/completion acknowledgement |
| `harvestReady` | `DroneHarvestArtifact` (`job_id`, `workspace_id`, `archive_path`, `included_paths`, `byte_count`, optional `sha256`, `created_at`) | session notification that a staged tar archive is ready for `toolRead` |
| `requestToolLease` | `workspaceID`, `permissions` (`files`, `jobs`, `git`, `agent`, or `["all"]` excluding `agent`), optional `lifetimeSeconds`, optional `replaceLeaseID` | request ID; requires negotiated `leases.v1`; must not carry an input `lease` |
| `toolLeaseGranted` | worker-minted `DroneToolLease` (`expiresAt`), canonical granted `permissions`, and relative `ttlSeconds` | request ID; worker-owned issuance response |
| `revokeLease` / `leaseRevoked` | optional `leaseID` or `workspaceID` (or empty for all caller leases) / empty body | request ID; revokes caller-owned tool leases and cancels dependent active operations |
| `execStart` / `execStarted` | working directory, optional `copyFolder`, allowlisted shell (`/bin/zsh`, `/bin/bash`, `/bin/sh`), bounded command, `tty`, `(columns, rows, xpixel, ypixel)`, allowlisted environment, `captureCWD` / resolved working directory and optional `copyRoot` | request ID; requires negotiated `exec.v1`, `.terminal` grant, and non-draining state |
| `execAttach` / `ack` | `afterSequence`, optional `inputOffset` | request ID + session ID; replays retained `execOutput` chunks after reconnect |
| `execInput` / `ack` | bounded stdin bytes (`<= 64 KiB`), optional `offset`, optional `isFinal` | request ID + session ID; binary-framed under `binary.v1` |
| `execResize` / `ack` | `columns`, `rows`, `xpixel`, `ypixel` | request ID + session ID; updates remote PTY `TIOCSWINSZ` |
| `execOutput` | `sequence`, `stream` (`stdout`/`stderr`), bounded bytes (`<= 64 KiB`) | session stream; no request ID; binary-framed under `binary.v1` |
| `execExited` | `exitCode`, optional `signal`, optional `cwd`, optional `dirtyGeneration` | session stream; emitted after draining stdout, stderr, and CWD pipe |
| `execCancel` / `execClose` | empty body / `ack` | request ID + session ID; signals and reaps process group or releases session |
| `execProbe` / `execProbeResult` | relative `folder` / optional `canonicalFolder`, optional `syncedCommit`, `dirtyGeneration` | request ID; O(1) remote dirty-generation check with zero git spawns |
| `ports` / `portsResult` | empty / `DronePortList` (`[(sessionID, port, bindFamily, pid, processName)]`, max 64) | request + session; requires negotiated `ports.v1` and `terminal` grant (plus `jobs` for job targets) |
| `portForwardOpen` / `portForwardReady` | `DroneSessionPort` / empty (assigned stream session ID) | request + session; requires negotiated `portForward.v1` and `terminal` grant; worker re-verifies PID birth stamp and ownership |
| `clientUrlOpen` | validated `http://` or `https://` URL string (`<= 8,192` bytes, no userinfo/control chars) | session only (worker → controller); requires negotiated `portForward.v1` and caller ancestry inside the owned session |

`DroneProtocolCodec` is the authority for field requirements. `DroneWire` and
`DroneSecureChannel` enforce bounds before JSON decoding or state mutation.
The later filesystem, Git, process, and job APIs must extend this envelope and
negotiation model rather than create an unversioned side channel.

### Pipes (`pipe.v1`)

A `create` with `pipe` runs that command with `/bin/sh -c` in the workspace
folder, with plain pipes for stdin and stdout. Terminals cannot carry a byte
protocol, because a PTY and tmux rewrite the stream. `DronePipeEngine` owns these
sessions and uses the existing messages:

- A pipe needs the `terminal` permission, which already allows any command.
  `pipe` cannot be combined with an environment, secret references, a workspace
  key, or a harness, and is at most 64 KiB. Output is not scrubbed, since that
  would change its bytes; a pipe is given no secrets.
- `input` carries the byte offset of its data. The worker answers with `ack`
  once the program has taken it and ignores a repeat. With `pipe.v2`, input for a
  pipe can be 512 KiB, and the controller sends more before the first answer
  arrives. The worker puts pieces that arrive early in order, and holds at most
  8 MiB or 1,024 pieces for each pipe; anything beyond that is refused. Without
  `pipe.v2`, a gap is refused and one piece of 64 KiB is sent at a time.
- `DronePipeFlow` limits what one connection has on its way, for all its pipes
  together. It measures the network and keeps the smallest amount, from 2 to
  32 MiB, that still uses all of its speed, so terminals stay responsive during a
  copy. Each pipe's first unanswered piece is exempt: the worker answers in order,
  and later pieces could otherwise use up the limit while it waits for that one.
- `output` uses the terminal's sequence and offset. The program is paused at
  8 MiB of output without an `acknowledge`, so nothing is ever dropped. The final
  flag marks the end of stdout.
- After a disconnect the program keeps running for 30 minutes. `attach` with the
  last received cursor continues it on a new connection.
- A controller can have 32 pipes. `close`, revoking the permission or the
  controller, and stopping the worker end the program's whole process group.

### Session Port Discovery (`ports.v1`), Multiplexed TCP Forwarding (`portForward.v1`), & `$BROWSER=drone-open`

1. **Native child-process port discovery (`ports.v1`):** `droned` inspects child
   process trees of active controller-owned terminals, routed pipes, and jobs
   using native macOS `proc_listchildpids`, `proc_pidinfo(PROC_PIDLISTFDS)`, and
   `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)` (`SOCKINFO_TCP` in `TSI_S_LISTEN` on
   loopback or wildcard addresses, zero `lsof` spawns). Ownership, parent
   ancestry, and process birth stamps (`pbi_start_tvsec` / `pbi_start_tvusec`)
   are re-verified after reading file descriptors. Calling the `ports` RPC
   returns the bounded listener list `(sessionID, port, bindFamily, pid,
   processName)` and starts a 250 ms-debounced watcher (capped at 16 per
   controller and 64 total) that pushes `ports_changed` events over `events.v1`
   whenever the session's listeners change or the session ends.

2. **Multiplexed remote-to-local TCP forwarding (`portForward.v1`):** Pilot
   binds local forwarding listeners strictly to `127.0.0.1` or `::1` loopback
   (never `0.0.0.0`, and zero reverse `-R` Pilot-to-Drone forwarding). Each
   accepted loopback TCP connection sends `portForwardOpen` over the existing
   pinned Noise IK channel; `droned` re-verifies controller ownership, non-draining
   state, PID birth stamp, and loopback reachability before connecting a
   `DroneForwardSocket` to the session's local listener and returning
   `portForwardReady` with a multiplexed pipe stream ID. Both sides enforce
   per-controller caps of 16 active forwarded listeners and 64 concurrent tunneled
   streams. Far-side EOF and RST propagate immediately via half-close
   (`pipe.v3`) and stream cancellation so local browsers never hang. Pilot
   tracks a 3-state tunnel lifecycle (`active`, `away`, `orphaned`), marks
   tunnels `away` on disconnect while preserving their local listener, adopts
   same-machine orphaned or restarted-PID tunnels on reconnect without
   `EADDRINUSE`, and tears down all tunnels synchronously on controller
   revocation or forget.

3. **`$BROWSER=drone-open` and `clientUrlOpen`:** `DroneApp/Contents/Helpers`
   and installed Drone releases ship `drone-open` (symlinked to `drone`) on
   `DRONE_BIN_DIR` `PATH`. Drone PTYs and warm routed commands inject
   `BROWSER=drone-open` unless `BROWSER` is already set or `DRONE_BROWSER=off`.
   Invoking `drone-open <url>` sends local `browser.open` to `droned`, which
   verifies the caller's process ancestry beneath `DRONE_SESSION` and emits
   `clientUrlOpen` to the owning paired Pilot. Both sides enforce strict
   `http://`/`https://`-only URL validation (rejecting `file://`, `javascript:`,
   `data:`, custom schemes, credentials, backslashes, and control characters).
   Pilot detects direct loopback targets and OAuth callback query parameters
   (`redirect_uri`, `callback`, `return_to`), opens an ephemeral
   `portForward.v1` tunnel to that session's discovered callback port, displays
   a Drone origin banner, opens the URL in the browser, and automatically tears
   down the tunnel after callback completion or a 5-minute idle TTL. All
   diagnostics and logs record only the redacted `scheme://host[:port]` origin
   with query strings and OAuth tokens stripped.

4. **Pilot browser integration and `drone forward` CLI:** Discovered session dev
   servers appear in `LocalServerCatalog`, New Tab, and the browser start page
   with Drone provenance badges. Cmd-clicking `http(s)://localhost:<port>` in
   either a remote Drone or Drone-routed `GhosttyMetalView` allocates or reuses
   a local forward and opens it in Pilot's embedded browser. The CLI provides
   `drone forward new|open <session> [--drone ID|LABEL] [--port PORT] [--local-port PORT]`,
   `drone forward ls [--drone ID|LABEL] [--orphaned]`, and
   `drone forward close <id>|--orphaned [--drone ID|LABEL]`.

## Lifecycle and state transitions

Creation starts detached. Attach and reconnect make a live session attached;
input and resize require attachment. Output continues to be buffered while
detached. Network loss performs the same non-destructive transition as detach.

```
create ──▶ detached ──attach/reconnect──▶ attached
             ▲  │                           │  │
             │  └────── detach ─────────────┘  │
             │                                 │ disconnect/detach
             └─────────────────────────────────┘
                │                              │
                └──────── close ───────────────┴──▶ closed

cancel: attached/detached ──▶ same state (cancel current process group)
close: closed ──▶ closed (idempotent response; never recreates the session)
```

`DroneSessionStateMachine` rejects input/resize on detached or closed sessions,
attach/reconnect after close, and cancel after close. Detach and close retries
are safe responses, not new execution requests. Detach leaves tmux/job state
and reconnect queues intact. Close explicitly destroys the selected session
after the worker has authenticated and authorized it.

Attach/reconnect resumes after the supplied acknowledged stream position. The
worker replays bounded retained output in order, then live output. A position
older than retained scrollback returns a non-retryable `outputGap`; the client
must explicitly resynchronize rather than silently lose bytes. Stream sequence
numbers and byte offsets are per session, not per TCP connection.

## Ambiguous disconnect and idempotency

The worker commits create state and its response under the idempotency key
**before** sending `created`. A retry on a new authenticated connection with
the same key and an equivalent validated request returns the stored response; it does
not invoke tmux, spawn a process, or allocate another session/job. Reusing a
key with a different request is `idempotencyConflict` and is not retryable.
Entries live for 24 hours and the table is bounded at 1,024 entries per
pairing. An unexpired full table rejects new creates; it must not evict entries
and risk duplicate execution. Later durable job storage (#322) must persist
this decision atomically with job creation.

The catalog byte budget and finished-terminal retention are per pairing too, so
while at most 32 pairings hold terminal state, one pairing exhausting its
idempotency allowance, byte budget or retention cannot make another pairing's
create, close, or same-key retry fail. A pairing's terminal and create records
may take at most 2 MiB of the persisted catalog, measured as an upper bound on
their encoded size; the catalog holds 32 pairings at that budget. The requested
environment is stored once, on the terminal record, and a create that would
pass the pairing's budget returns `resourceLimit` before tmux runs. Each
pairing keeps up to 1,024 finished (closed or exited) terminals, and never
drops one that an unexpired create record references.

Two limits are deliberately shared across pairings and are not covered by that
guarantee. The 64 live sessions are a worker-wide cap: a pairing holding all
of them makes every other pairing's create return `resourceLimit` until one
closes or exits. And when more than 32 pairings hold state (state left by
revoked controllers), keeping the catalog under its cap takes precedence: the
oldest finished terminals of any pairing that no unexpired create record
references are dropped, and a create that still cannot fit returns
`resourceLimit`.

TCP retransmission and replay-window rejection are not execution idempotency:
both layers are required. Requests other than create either are naturally
idempotent state reads/transitions or carry request IDs so implementations can
suppress duplicate side effects. Input is not blindly retried after an
ambiguous send; Pilot must reattach and reconcile terminal state first.

Cancellation targets the current job/process group owned by the session. It is
not SIGHUP to only the shell's immediate child, not detach, and not close.
Implementations must create an isolated process group, signal the group,
escalate after a bounded grace period, and authorize that the session belongs
to the authenticated pairing.

## Protocol resource and authorization requirements

These are worker/controller protocol requirements, not UI hints:

| Resource | v1 limit and behavior |
| --- | --- |
| Independently paired workers | 32 registry slots per controller (minimum product requirement: 15) |
| Secure TCP record | 1 MiB including packet header/tag; larger prefix closes connection |
| Handshake payload | 16 KiB; bounded before Noise/JSON processing |
| Output chunk | 64 KiB; larger chunks rejected, not split by the receiver |
| Terminal scrollback | 8 MiB per session; bounded replay with explicit gaps |
| Detached reconnect queue | 1 MiB and 256 records per session; stop reads on overflow and emit `backpressure` |
| Worker sessions / concurrent jobs | 64 live sessions and 32 running jobs; excess create returns `resourceLimit` |
| Connections | 8 per worker and one active attachment per session; excess/surplus connections rejected |
| Idempotency records | 1,024 per pairing, 24-hour TTL; fail new creates when full; 2 MiB catalog budget per pairing |
| Heartbeats | transport liveness every 5 s (15 s timeout); fleet machine status heartbeat every 10 s (30 s timeout) carrying `status` and optional `active_job_id`; timeout closes transport only |
| Handshake / request deadlines | 8 seconds / 30 seconds; deadlines never terminate detached execution |
| Environment | at most 32 entries; 64-byte names and 4 KiB values |
| Secret environment references (`envReferences`) | at most 16 entries; 1–128 byte ASCII reference names; resolved strictly in memory from local Keychain |
| `toolSync` bundle transfer | 512 KiB max per chunk, 256 MiB max total bundle, up to 2,048 chunks; `retry_after_ms` bounded to 3,600,000 ms |
| Throughput benchmark probe | 64 MiB default/max total probe, 256 KiB default / 512 KiB max chunk, up to 2,048 chunks; 24-hour TTL or invalidated on reconnect |
| Agent harness jobs (`agent` grant) | separate quota bucket: 4 concurrent default (16 ceiling), 3,600 s duration default (14,400 s ceiling), 4 GiB memory default (64 GiB ceiling), 16 MiB output default (64 MiB ceiling); tool lease max lifetime 3,600 s |
| Harvest packaging | at most 64 relative/glob patterns, 1,024 included paths, and 64 MiB tar archive (`toolRead` offset capped at 1 GiB) |
| Port discovery & forwarding (`ports.v1` / `portForward.v1`) | max 64 discovered listeners per session, 16 active port watches / forwarded listeners and 64 concurrent tunneled streams per controller, loopback-only (`127.0.0.1` / `::1`), 5-minute max ephemeral OAuth tunnel idle TTL |

Only `HOME`, `LANG`, `LC_ALL`, `PATH`, `TERM`, `COLORTERM`, and `TMPDIR` may be
requested directly in `environment`. The worker may further restrict or replace
values. Provider tokens, Keychain items, SSH agents, and arbitrary secret
values are never forwarded on the wire. Instead, `create` and `toolRun` accept
an optional `envReferences` map (`[envVarName: secretReferenceName]`) that
requires the `agent` permission tier: the worker validates every target
environment variable name against `DroneAuthorization.isValidSecretEnvironmentName`
(blocking `PATH`, `HOME`, `SHELL`, `DYLD_*`, `LD_*`, `BASH_FUNC_*`, `GIT_SSH*`,
`NODE_OPTIONS`, `PYTHONPATH`, and other process-hijack variables), resolves
each named reference from the drone user's login Keychain solely in memory at
child-process spawn, and passes the decrypted values to `DroneSecretScrubber`
so matching lines (including ANSI-split, URL, Base64, and hex-encoded variants)
are stripped before bytes reach wire frames, logs, diagnostics, idempotency
records, or persisted request JSON.

Backpressure applies at the worker PTY/job reader. A slow attached client must
not grow memory without bound: coalesce only where semantics permit, otherwise
pause process reads and apply OS pipe backpressure. Detached output uses the
bounded queue and scrollback; overflow is reported as a gap/backpressure
condition. Control, cancel, and close frames are never starved behind output.

## Rejected alternatives

- **Multipeer Connectivity:** its practical eight-peer session constraint and
  peer-to-peer lifecycle do not fit at least 15 independently owned workers or
  persistent worker/service reconnect semantics. Its encryption is also not a
  substitute for per-pairing identity checks.
- **VNC:** it is a display/input protocol, not typed execution, idempotent job
  ownership, structured cancellation, or resumable output. Existing VNC
  connections remain a separate product concept and store.
- **Rendezvous relay:** it adds a cloud availability/control-path dependency to
  an owner LAN and cannot authorize a worker. Direct TCP gives explicit
  connection ownership and backpressure without relaying terminal contents.
  A future relay would need the same end-to-end pinned session and is not v1.
- **Trusting Bonjour or transport encryption alone:** either permits identity
  substitution. Explicit pairing and mutual possession proofs are mandatory.

## Gate proof and downstream boundaries

Run `apple/bin/test-drone-protocol.sh`. It compiles the production value-layer
schemas/security code with a test-only executable, starts a loopback worker
process, and launches a separate controller process. The proof covers mutual
pinned authentication, wrong-key rejection, malformed lengths, replayed secure
records, bounded create/attach/input/output/resize/cancel/detach/close,
same-key create retry after replay and ambiguous disconnect, and 15 independent
worker approvals with explicit rotation/revocation. No command, terminal,
remote workspace, or job is executed.

`apple/Tests/SharedTests/DroneProtocolTests.swift` covers schema/state/limits
and the in-memory security state machines. `DronePairingTests.swift` adds
namespaced stores, changed-key rules, multi-peer authentication, cross-peer and
prior-session record rejection, and real loopback pairing/reconnect/revocation.
Physical fleet behavior, durable recovery, pairing UI, launchd supervision, PTY
execution, and production Drone destinations remain in their respective
#319–#328 issues and are not claimed by this gate.

## Provider-neutral tool contract and current implementation limits

`DroneToolClient` accepts a `DroneToolTransport` and a `DroneToolLease` binding
controller, Drone, job, workspace, lease ID, and expiry (Unix-epoch seconds).
The intended trust boundary requires a worker-approved lease, validated against
the authenticated channel and the approved job/workspace. A caller-provided
lease is not evidence of authorization.

A future Claude or other provider adapter should map tools as follows:

| Provider operation | Typed operation | Adapter responsibility |
| --- | --- | --- |
| Read a file | `read` / `toolRead` | Relative path, bounded bytes, optional `offset` for chunked reads (including staged harvest archives), handle truncation |
| Replace text | `edit` / `toolEdit` | Unique old bytes, optional SHA-256 precondition, stable retry key |
| Build or test | `run` / `toolRun` | Executable and argument vector, optional `envReferences` (requires `jobs` + `agent` lease), timeout and output budget |
| Inspect changes | `diff` / `toolDiff` | Relative paths, bounded diff output |
| Sync git worktree | `toolSync` | Git bundle bytes (`refs/sync/<workspace_id>` delta or full), advertised `tip`, compression policy, chunked transfer ack handling |
| Resume output | `toolAttach` | Original request ID, next sequence and per-stream offsets |
| Cancel | `cancel` / `toolCancel` | Original operation request ID, retain job outcome |

### Fleet offload protocol extensions (`fleet.v1`)

1. **Worktree sync (`toolSync`):** Pilot maintains a per-workspace tracking ref
   `refs/sync/<workspace_id>` at the last acknowledged commit SHA and cuts a git
   bundle (`git bundle create <file> <base_ref>..HEAD`, or a full bundle on
   first sync). Bundles larger than `DroneLimits.maxSyncChunkBytes` (512 KiB)
   are split into ordered chunks carrying `transfer_id`, `chunk_index`,
   `total_chunks`, `total_bytes`, and `bundle_sha256`; the worker returns
   `toolSyncChunkAck` per non-final chunk and `toolSyncResult` (`{status: "ok",
   tip, object_count}`) on completion. On the Drone side, `DroneWorkspaceSyncEngine`
   verifies the bundle header and advertised `tip` before touching git state,
   runs `git clone --mirror` on first sync or `git fetch <bundle> '+refs/*:refs/*'`
   on subsequent syncs, fast-forwards the working branch to `tip`, and resets
   the working tree (`git checkout -f`). Failure codes (`DroneWireErrorCode`):
   - `tip_mismatch` (non-retryable): advertised `tip` does not match the bundle
     `HEAD`; rejected before fetching.
   - `bundle_apply_failed` (non-retryable): corrupt bundle, checksum mismatch,
     decompression failure, or rejected git fetch; working tree remains at old tip.
   - `workspace_locked` (retryable, includes `retry_after_ms`): an active job
     or competing sync holds the unified machine gate; callers back off and retry.
   - `sync_required` (non-retryable): a `create` envelope arrived for a workspace
     before a clean `toolSync` completed (job ordering gate).
   - `drone_draining` (retryable on another node): the worker is draining for
     maintenance and refuses new syncs and jobs.

2. **`agent` grant tier and `envReferences`:** `DroneControllerPermissions`
   defines `.agent` as a dedicated grant tier beyond `.terminal`, `.files`,
   `.jobs`, and `.git` (not included in `.all`; explicit opt-in required). Any
   `create` with a `harness` or `envReferences` requires `.agent`; any `toolRun`
   with `envReferences` requires both `.jobs` and `.agent` on its worker-issued
   `DroneToolLease` (which allows lifetimes up to `DroneLimits.maxAgentDurationSeconds`
   = 3,600 s when `.agent` is granted, versus 900 s for standard tool leases).
   `create` carries `harness` (e.g., `claude-code`, `codex`, `cursor-cli`,
   `antigravity-cli`, `grok-build`, `opencode`) and optional `commandTemplate`,
   resolved locally by `DroneAgentHarnessRegistry` against `harnesses.json` and
   gated by an independent `DroneAgentQuotaGate` (`DroneAgentResourceCaps`).
   Unavailable binaries/harnesses fail with `harness_unavailable`; Keychain
   lookup errors fail with `secret_resolution_failed`.

3. **64 MiB throughput benchmark (`benchmarkProbe` / `benchmarkAck`):** Pilot
   runs a lightweight RTT ping followed by streaming up to 64 MiB of probe
   chunks (`DroneBenchmarkConstants.defaultTotalBytes = 64 MiB`, default 256 KiB
   chunks, max 512 KiB chunks) across the Noise channel. The Drone responds
   with `benchmarkAck` carrying echoed byte counts and server processing timing.
   `DroneLinkClassifier` classifies the result into `local` (`latency_ms < 5`
   and `throughput_mbps > 500`), `tailnet` (`latency_ms <= 50`), or `remote`
   (`latency_ms > 50`). Results expire after 24 hours (`expires_at`) or
   immediately on reconnect (`DroneBenchmarkCache`). Bundle wire compression
   follows `DroneBundleCompressionPolicy`: `local` links ship uncompressed
   bundles (`compression: "none"`), while `tailnet`, `remote`, and unbenchmarked
   or expired links always ship zstd-compressed bundles (`compression: "zstd"`)
   regardless of drone advertisement.

4. **Machine status heartbeats and unified workspace gate:** On a 10-second
   cadence (`DroneProtocol.heartbeatIntervalSeconds`, 30-second timeout),
   workers emit `heartbeat` envelopes carrying `DroneHeartbeatBody` (`status`:
   `idle` | `busy` | `syncing` | `draining`, plus optional `active_job_id`,
   which must be `nil` when `idle`). Legacy empty heartbeat bodies remain
   accepted for backward compatibility. On the worker, `DroneMachineStateMachine`
   / `DroneMachineStateGate` unify workspace locking and machine busy state into
   a single gate so a `busy`, `syncing`, or `draining` drone never accepts new
   work.

5. **Post-job harvest spec (`harvest` / `harvestReady`):** `create` accepts an
   optional `DroneHarvestSpec` (`patterns`: 1–64 relative paths or globs,
   `discard_unharvested`: default `true`). On job completion,
   `DroneHarvestManager` validates symlink containment, packages matching files
   into a deterministic tar archive capped at 64 MiB / 1,024 files under
   `.drone-harvest/<workspace_id>/<job_id>/harvest.tar`, and reports
   `DroneHarvestArtifact` in `harvestReady` and `DroneToolCompletionBody.harvestArtifact`.
   Pilot fetches the archive in bounded slices via `toolRead` (using `offset`)
   before the next `toolSync` invokes `discardUnharvested` and wipes the tree.

See [Drone fleet offload architecture and runbook](drone-fleet-offload.md) for
the full end-to-end architecture, Pilot-side `worktrees.json` recovery map,
Tailscale addressing, and the 9-step fleet smoke test sequence.

`DroneAgentDriver` demonstrates read/edit/build/test/diff orchestration without
an interactive terminal. Adapters must preserve idempotency keys across retries,
report ambiguous outcomes instead of starting replacement work, and keep source,
stdout, stderr, and diffs out of diagnostics. `diagnosticSummary` reports counts
and statuses only. Provider authentication remains with the agent's host;
remote terminal agents use credentials already on their Drone. This interface
does not authorize copying credentials to Pilot or another worker.

Worker-local approval issues persistent per-controller permission grants and
bounded tool leases to an authenticated controller. `BLAU_DRONE_PERMISSIONS`
establishes the worker's permission ceiling; it does not implicitly authorize
unpaired peers. `drone grant` sets a controller's permissions and works offline
for any already-pinned controller in `DronePairingStore`, while `drone
grant-tools` issues an independent lease tied to the worker identity and
configured workspace. Controllers granted the full non-agent ceiling follow
subsequent non-agent ceiling updates, but `.agent` is strictly explicit opt-in
and can never auto-escalate via ceiling followers when a Drone later adds
`agent` to its ceiling. Calling `drone revoke-grants` or narrowing a controller's
grants synchronously strips or revokes all intersecting leases in
`DroneToolLeaseRegistry` before the first actor suspension point and immediately
cancels running tool operations, agent sessions, and pipes relying on the
removed permissions.

### Authenticated in-band tool-lease broker (`leases.v1`)

When both peers negotiate `leases.v1` in `DroneHello`, an authenticated, pinned,
unrevoked controller may request or refresh short-lived workspace-scoped
`DroneToolLease`s over the encrypted Noise IK channel via `requestToolLease` ->
`toolLeaseGranted`, and explicitly revoke its own leases via `revokeLease` ->
`leaseRevoked`:

- **Worker sole authority:** The worker remains the sole authority for minting
  `DroneToolLease`s. `requestToolLease` must not carry a caller-supplied
  `lease` and never accepts client-selected lease or job IDs.
- **Strict clamping:** Requested permissions are strictly bounded by
  `controllerGrants[pairingID] ∩ permissionCeiling ∩ {files, jobs, git, agent}`.
  Requesting `["all"]` clamps to non-agent grants and still excludes `.agent`.
  Any explicit request outside the controller's effective grant set, for an
  unregistered workspace, for a foreign `replaceLeaseID`, or exceeding the TTL
  cap fails with `unauthorized` and is audited.
- **Caps and clock-skew resilience:** The worker enforces the global 128-lease
  and per-controller 16-lease ceilings (supporting atomic replacement via
  `replaceLeaseID`), standard TTL caps (`<= 900 s`), and `.agent` TTL caps
  (`<= 3,600 s`). `toolLeaseGranted` pairs the worker-epoch `lease.expiresAt`
  with a relative `ttlSeconds` so controllers validate lifetime without
  wall-clock skew failures while echoing the worker's exact `DroneToolLease`
  back on tool requests. Every issuance, denial, and revocation is recorded in
  `DroneLog`.

### Scoped single-use enrollment v2 and pin-overwrite protection

In addition to legacy `blau-drone-enroll-v1:` tokens, `DroneFleetEnrollment` and
`DroneTrustedControllerParser` support scoped single-use `blau-drone-enroll-v2:`
tokens encoding `(version = 2, flags, controllerID, controllerPublicKey,
tokenID, expiresAt, derivedEnrollmentKey, optionalHostBindingHash)` where
`derivedEnrollmentKey = HKDF-SHA256(fleetMasterKey, salt: tokenID, info:
"BLAUDRONEENROLL2" || optionalHostBindingHash)`.

- **Fail-closed expiry, host binding, and replay protection:** Expired v2 tokens
  or tokens whose `hostBindingHash` does not match the target Mac fail closed.
  Consumed `tokenID`s are persisted in a bounded `0o600` ledger
  (`config/consumed-enrollment-tokens.json`, garbage-collecting expired entries
  under advisory `flock`) so replayed v2 tokens are rejected across restarts and
  active wire handshakes.
- **No silent verified-pin replacement:** `BLAUDRONEPAIR2` fleet auto-enroll
  never silently overwrites an already-verified static pin (`existingPin != nil
  && existingPin != candidate.publicKey`) in `DroneLANTransport`,
  `DroneLANTransportFactory`, `DroneWorkerSupervisor`, or `DroneStore`.
  `authenticatedViaFleetEnrollment` alone cannot bypass `identityMismatch`;
  replacing a verified pin requires either explicit user key-change approval or
  a `BLAUDRONEPAIR3` rotation proof derived via X25519 DH + HKDF-SHA256 from the
  prior pinned static key.
- **POSIX store hygiene:** Both `droned` and `drone` set `umask(0o077)` at
  startup. Private configuration, grant, pairing, identity, and consumed-token
  stores avoid `lstat`-then-open TOCTOU by reading via
  `open(..., O_RDONLY | O_NOFOLLOW | O_CLOEXEC)` + `fstat`, writing via
  `open(..., O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)` +
  `fchmod` + `fsync` + atomic `rename` + parent-directory `fsync`, and
  coordinating concurrent CLI/daemon read-modify-write access with advisory
  `flock`.

Older clients that construct their own leases are rejected, and there is no
remote first-use registration. The lease job ID identifies the approved
orchestration session; individual operations retain their own durable job
records. A conditional edit is one durable typed job: its SHA/precondition
check, unique-byte replacement, and atomic file replacement run under the same
per-workspace typed-mutation lock. It is not a read job followed by an
independently racing write job.

Tool correlation is persisted with the job before execution and keyed by the
authenticated controller and original request ID, not by lease ID, lease job ID,
or expiry. After a restart, the owner must issue a fresh grant for the same
controller, Drone, and workspace; the operation's original files/jobs/Git
permission is checked again before retry, cancellation, or replay. Retained
terminal results and output/cursors replay from the durable job record, and
same-key retries return that record without executing again. Jobs interrupted
before a terminal record fail explicitly as `workerRestarted`; retained-history
gaps remain `outputGap` rather than silently dropping output. In-memory output
history is only a replay fast path, not the durable authority.
Finished job records older than the 24-hour idempotency lifetime are deleted
for every controller: at startup they are removed rather than reloaded, and a
periodic purge removes them while the worker runs, whether or not that
controller creates more jobs. Revoking a controller deletes its finished
records at once; its in-flight records are deleted by the next purge after
they finish. Only records that exist at revocation are affected: a controller
approved again under the same peer ID keeps its new records for the full
idempotency lifetime.
A process job runs as its own process group (#441). The record is marked
`launching` before the leader is spawned, and the leader starts suspended until
its group ID and start time are persisted. Every exit path kills the group and
waits, bounded, for it to disappear before the job is recorded finished. On
restart, recovery kills a matching leftover group before finalizing the job.
The wait re-sends SIGKILL on every poll, so a child forked while the first
signal was delivered is killed too; zombies (exited, not yet reaped) never
count as running members.
When a group cannot be confirmed gone (a member owned by another user, a
member still running after SIGKILL, a group the kernel cannot list, a record
that does not match the live process table, or a `launching` record whose
group was never persisted), the job is still finalized but carries a
`processGroupUnverified` notice, and the worker writes its own ledger entry
under `jobs/unverified-groups/`. That entry holds only the job ID, the
recorded group and the `launching` marker, never the controller's request,
output or result, and no controller can read it. Worker storage health reports
unhealthy while any entry exists, and each restart retries the kill and
removes the entry once the group is confirmed gone. The job record itself is
unaffected: it expires, is deleted on revocation, and releases its
idempotency key exactly like any other finished record. Descendants that call
`setsid`/`setpgid` to leave the job's group are outside this guarantee.

Authorization, resource-governance and recovery acceptance remains tracked in
#326/#327. Keep detailed security findings and remediation evidence in private
review as described in [SECURITY.md](../SECURITY.md). The fake tool proof does
not replace production integration or physical rollout checks.

Run `apple/bin/test-drone-tools.sh` for the typed client/fake-engine proof and
`apple/bin/test-drone-worker.sh --tool-replay-authorization` for the encrypted
production controller-grant and attach-route ownership proofs without creating
a terminal. The full worker proof exercises a real terminal and agent cycle.
None substitutes for the physical matrix or adverse recovery checks in the
rollout guide.

Use `drone resume-records --drone ID|LABEL --json` to query a paired worker through Pilot. Pilot uses its authenticated session and the negotiated `programResume.v1` capability. The worker pages records for that pairing and returns only trust, process, and retry diagnostics. The local owner can use `drone resume-records --json` on the worker.

## Workspace cleanup during sync

Workers supporting `toolSync.clean.v1` preserve gitignored files by default when refreshing a worktree. Git removes other untracked files and directories (`git clean -ffd`), and the applier also removes any `.drone-uploads/` staging directory inside the worktree even if ignored. A controller can request `clean_policy: "cleanAll"` (`git clean -ffdx`) on a negotiated connection to remove ignored files as well. Every chunk in a transfer must specify the same policy. Binary tool-sync frames use bit 7 for clean-all. Older workers retain their existing cleanup behavior.

## Persistent warm remote execution (`exec.v1`)

When both peers negotiate `exec.v1` in `DroneHello`, Pilot routes terminal and agent commands directly to `DroneWarmExecEngine` without spawning `/usr/bin/script`, remote Perl, or cold `DronePipe` lifecycles:

- **Authorization and gating:** Every `exec.*` envelope requires the `.terminal` permission grant and negotiated `exec.v1`. `execStart` rejects requests when the worker is draining. All session operations (`execAttach`, `execInput`, `execResize`, `execCancel`, `execClose`) enforce `controllerID` ownership.
- **Direct process execution:** Interactive (`tty: true`) commands allocate a PTY via `openpty` with initial `(rows, columns, xpixel, ypixel)` and `posix_spawn` the allowlisted shell with `POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT`, TCC responsibility disclaiming, and FD 8 CWD capture. Non-TTY commands use `POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT` with separate stdout, stderr, and CWD pipes. Process exit is driven by `DISPATCH_SOURCE_TYPE_PROC` (`kqueue` `EVFILT_PROC`/`NOTE_EXIT`), and teardown uses PID-reuse-safe process-group reaping (`SIGHUP`/`SIGTERM` followed by `SIGKILL`).
- **Live resize and memory-only environment:** `pilot-route` forwards `SIGWINCH` as in-band `"W"` `(rows, cols, xpixel, ypixel)` frames to `CommandRouteServer`, which sends `execResize` to update remote PTY `TIOCSWINSZ`. The worker's login shell environment is cached strictly in memory (600 s TTL, 256 KiB / 4,096-entry cap, allowlisted keys only, stripping `PWD`, `OLDPWD`, `SHLVL`, and `_`).
- **Clean-tree fast path and fallback:** `execProbe` flushes the copy's FSEvents watcher and reads `.git/blau-synced` directly without spawning Git, letting Pilot skip `takeFiles()`, `Script.snapshot`, and `Script.checkOut` when local and remote generations are clean. Against older workers that do not advertise `exec.v1`, Pilot falls back automatically to `DronePipe` and the Perl runner.

### Upgraded connection negotiation

Drone accepts the existing raw first flight for classical connections. An upgraded
flight begins with the ASCII marker `BLAUDRONEPQ1` and a one-byte suite identifier.
The pair-key variant carries no additional key material on the wire. The hybrid
variant sends a fresh 1,184-byte encapsulation key and returns a 1,088-byte
ciphertext in the response. Both variants use the same two handshake messages
and continue to require the pinned X25519 peer identity.

The worker derives the reported suite and PQC flag from the authenticated exchange.
`drone status`, `drone controllers`, and `drone doctor` show one row per live
connection. A managed requirement for an upgraded transport ends a classical
connection. Pair-key records bind to both static public keys and are removed on
revocation. Hybrid connections for existing manually paired hosts can use their
static pins without an enrollment secret.

Peers advertising `rekey.v1` use the v2 packet header and independent directional
traffic epochs. Rotation accompanies the next application record. Each receiver
keeps the current and immediately preceding epoch for late records. Packet
counters continue across rotations. Older peers retain their v1 record format.
