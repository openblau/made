# Local device pairing and FrameLink security

Pilot accepts remote-control commands and mirrored-screen clients only after an
explicit device pairing. A nearby service name is never an authorization
credential.

## iPhone/iPad → Pilot Device pane

In a Device pane, choose **Share Wirelessly…**. On the same Wi-Fi network, open
**Control Center → Screen Mirroring** on the iPhone or iPad, select the
**Pilot XXXX** name shown in the pane, then enter its four-digit pairing code.
No companion app or Bluetooth pairing is required. USB capture remains available
through **Use USB**. Wireless sharing currently displays video only; the existing
USB recording and screenshot controls are disabled for wireless sessions.

This path uses a separately packaged AirPlay receiver, independent of FrameLink
and control sync. It advertises `_airplay._tcp` and `_raop._tcp` only after the
user starts sharing. Each start creates a new identity and a private temporary
pairing key. The on-screen PIN authorizes access; peer registrations live only
for that receiver process. **Stop**, hiding/closing the pane, or quitting Pilot
ends the receiver. Starting again requires pairing again. Temporary keys are
deleted when the worker finishes; a process crash can leave a private temporary
directory for the OS to clean up.

The receiver runs outside the UI process. Its pipe and H.264 parser have size
limits, and video decoding runs on a dedicated queue. Startup, incomplete
messages, pairing, helper heartbeat and device feedback have separate deadlines.
If a deadline expires, the pane shows a retry action; stopping never waits on
the UI thread for the helper to exit. An idle listener can wait for a device,
and feedback keeps a static mirrored screen connected.

Registration and local-network permission failures show distinct recovery
messages. Build/install steps refresh bundle directory dates so macOS discards
obsolete Bonjour declarations after an update. Alongside unit tests, run
`python3 apple/bin/check-airplay-receiver.py /Applications/Pilot.app` against
the signed installation to check real discovery, pairing startup and shutdown.
This smoke check does not replace physical-device screen-mirroring validation.
It authenticates the displayed PIN with an independent SRP client; the additional
`uv run apple/Tests/AirPlay/pairing_test.py --helper /Applications/Pilot.app/Contents/MacOS/PilotAirPlayReceiver`
suite checks encrypted key exchange, signature verification, retries and reconnects.

The receiver build pins UxPlay, libplist and OpenSSL by SHA-256, builds both Mac
architectures, and bundles licenses and complete corresponding source. See
[AirPlay receiver build and protocol notes](../apple/Packages/AirPlayReceiver/README.md).

## Walkie ↔ Pilot control sync

`PeerSyncService` advertises a public Curve25519 identity and includes the same
identity in its invitation context. On first contact, both apps show the same
SHA-256 verification code derived from the ordered pair of public keys and
require the user to approve it. Users should compare the codes displayed on
both devices before selecting **Pair**.

The approved peer key is stored in the Keychain. Every Multipeer connection
then performs a fresh, nonce-bound X25519/HMAC possession proof. `isConnected`
remains false and application messages are ignored until both proofs succeed.
Each command is carried in a session-bound authenticated envelope with a
monotonic replay window. Multipeer transport encryption remains required, but
it is not treated as peer authentication.

Only one peer is authorized at a time. A changed public key produces a separate
**Trust New Key** confirmation; a `.deviceKey` message cannot create or replace
the stored pin.

## Pilot ↔ Copilot FrameLink

FrameLink has one supported production transport: the `_blau-frames._tcp`
Bonjour service. The retired UDP and standalone annotation services have been
removed. Annotation commands and screen frames share the same authenticated
TCP connection.

Bonjour metadata contains no identity or other sensitive identifier. Once the
direct TCP connection is open, Pilot and Copilot exchange a public key and a
fresh 32-byte nonce. Unknown or changed keys require the same verification-code
approval described above. The peers then prove possession of their pinned
X25519 keys with a transcript-bound HMAC.

After authentication, every protocol packet is protected with
ChaCha20-Poly1305. Direction-specific keys, nonces, and authenticated associated
data bind the ciphertext to the current handshake transcript, sender identity,
and sequence number. Tampered, replayed, wrong-key, prior-session, plaintext,
and surplus-client traffic is rejected before Pilot sends a frame or accepts an
annotation.

The TCP decoder rejects zero, overflowing, or over-budget length prefixes
immediately. Packet kinds also enforce video-dimension, parameter-set, sample,
JPEG, and annotation ceilings. Diagnostics expose only aggregate invalid/drop
counters, never payload contents.

Copilot ink is mirrored stroke for stroke (issue #431). Copilot sends
`.addStroke` / `.undo` only for a provable append or last-stroke removal, and a
full rebuild otherwise and after every Pilot authentication, Pilot-originated
undo or clear, and layout re-anchor. A rebuild is one `.replaceDrawing` when it
fits in `maxAnnotationBytes`; a drawing within Pilot's ceilings that does not
(about 23k full-precision points) is rebuilt as `.clear` followed by one
`.addStroke` per stroke, and counts as delivered only if every message was;
that rebuild starts only after every stroke is checked to encode on its own. An
annotation that cannot be encoded is refused, never queued. Copilot clamps ink
colors into the wire's `0...1` range (wide-gamut ink reports extended-sRGB
components outside it). Copilot enforces Pilot's total stroke/point ceilings
before sending; when a drawing is over them, or one of its strokes is too large
to encode on its own, Copilot sends Pilot a single `.clear` (never a partial
rebuild), shows that the drawing is too large to mirror, and sends only full
rebuilds until one succeeds. Pilot, after rejecting a message, refuses
incremental messages until a replacement or clear arrives.

### Copilot workspace replica

Copilot renders Pilot's workspaces, Inbox and inspector lists natively.
That state travels on the same authenticated FrameLink session as three
additional packet kinds, defined in `apple/Sources/Shared/CopilotSync.swift`;
there is no second connection and no change to pairing.

- **Pilot → Copilot:** `kneeboardState` (workspaces, panes, sidebar
  groups, agent jobs) and `kneeboardInspector` (workflow runs, issues and pull
  requests for the one workspace Copilot subscribed to). Pilot rebuilds
  them once a second while a Copilot is authenticated and sends only a
  changed value.
- **Copilot → Pilot:** `kneeboardCommand`. Pilot is the source of truth:
  a command names a workspace or pane by identifier, and Pilot looks it up
  in its own store and ignores it if it is gone. Commands can rename or pin a
  workspace, open a terminal or Agent Chat pane, request a pane close (which
  keeps Pilot's own confirmation), mark an Inbox job seen, choose which
  repository lists to poll, and paste the fixed "implement issue #N" prompt
  into a workspace's terminal. No command carries free text to a shell.
- **Bounds:** each kind has its own byte ceiling (512 KiB, 256 KiB and 4 KiB)
  plus row, pane and string limits. Initializers clamp what is sent; the
  decoder rejects any value that would not survive the same clamping, so
  out-of-range input is dropped rather than trimmed.
- **Selection is local.** Which workspace, pane and inspector section are
  showing, and whether the sidebar or inspector is visible, are stored on the
  iPad and never sent as Pilot state.
- **Links:** Copilot opens a run, issue or pull request address only when
  it is an `https` URL.
- **Video:** the replica does not show the window mirror, so Copilot sends
  `setMirroring(false)` on every authentication and Pilot stops capturing.
  The last state is cached in Copilot's Application Support directory so
  the lists remain readable while Pilot is unreachable.

## Revocation and key rotation

- Copilot can revoke its Pilot pin by long-pressing the connection badge and
  choosing **Forget Paired Pilot**. The active connection is closed immediately
  and the next connection requires approval.
- The transport objects also expose `revokePairing()` for Pilot-side settings
  and administrative flows; it removes the Keychain pin and disconnects the
  authenticated client.
- Regenerating a device identity is a rotation, not an automatic replacement.
  The control-sync and FrameLink transports drop every session proven with the
  old key at once and reconnect with the new one, so the other device sees a
  key-change warning and must explicitly approve the new verification code.
  Rejecting it preserves the old pin. Settings shows "Waiting" rather than
  "Synced" until the approved peer reconnects. A secure-messaging channel
  (connected or still handshaking) is closed and marked failed; it never
  restarts with the old key, and **Connect** builds a new channel with the new
  one. Each transport also reloads the stored key right after it subscribes,
  so a rotation during startup is not missed.
- Uninstalling an app or clearing its Keychain removes its local identity and
  therefore requires a new pairing ceremony.

Pairing state is stored with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
and is never synchronized to another device or written to `UserDefaults`.

## Follow-on PFS + PQC migration design (`PeerSyncAuthenticator` & `FrameLinkSecureSession`)

While Pilot ↔ Drone and `SecureChannel` now ship ephemeral Noise IK PFS,
in-band zero-stall symmetric transport rekeying, and two-tier PQC
(`Noise_IKpsk2` + 1-RTT hybrid `X25519+ML-KEM-768`), the companion local-link
transports (`PeerSyncAuthenticator` for Walkie ↔ Pilot Multipeer control sync
and `FrameLinkSecureSession` for Pilot ↔ Copilot TCP mirroring and ink) still
derive session keys from static-static X25519 DH plus nonces without ephemeral
PFS or post-quantum KEX.

The planned follow-on migration reuses the same pure-CryptoKit building blocks
without breaking paired pins or adding round trips:

1. **Shared versioned pin format (`v2:<alg>:<base64>`):** Both
   `PeerSyncAuthenticator` and `FrameLinkPairingStore` already delegate key
   parsing to `DeviceIdentity.parsePeerPublicKey`, so existing 32-byte X25519
   Keychain pins remain valid and algorithm-tagged `v2:x25519:<base64>` /
   `v2:x25519+mlkem768:<base64>` pins are accepted without re-pairing.
2. **FrameLink v2 handshake (ephemeral X25519 + ML-KEM-768):** Introduce a
   versioned record type (`0xF3` hello-v2) alongside `0xF0` hello-v1 carrying
   an ephemeral X25519 public key `e` and (on `#available(macOS 26, iOS 26, *)`)
   an ephemeral `MLKEM768` encapsulation key `ek` (1,184 B), answered by `0xF4`
   proof-v2 carrying the responder ephemeral `e_R`, `MLKEM768` ciphertext `ct`
   (1,088 B), and transcript-bound HMAC proof. Mixing `DH(e_A, e_B)` and the
   32-byte `MLKEM768` shared secret with `DH(s_A, s_B)` before deriving
   `sendKey`/`receiveKey` upgrades FrameLink to full PFS + NIST Level-3 HNDL
   confidentiality in 1-RTT while retaining backward compatibility with v1
   peers unless `requirePostQuantum` is enabled.
3. **PeerSync v3 envelope (Multipeer control sync):** Extend
   `PeerSyncAuthenticator` with a `v3` handshake frame carrying ephemeral
   X25519 + `MLKEM768` key exchange (and optional per-pair PSK derived during
   the verification-code pairing ceremony) before deriving directional session
   keys and switching data frames onto `TransportRekeyState` (`PacketCodec` v2)
   for bounded-epoch key rotation over long-lived Multipeer sessions.
4. **Uniform anti-downgrade policy:** Bind the negotiated suite byte into both
   protocols' transcript hashes and honor the same `requirePostQuantum` policy
   gate so managed deployments can disable legacy static-DH handshakes
   consistently across Drone, FrameLink, and PeerSync.
