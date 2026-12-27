# Drone installation and controlled rollout

Drone is a per-user worker for running Pilot terminals, builds, tests,
offloaded AI agent harness jobs, and provider-neutral tool calls on another Mac
over a trusted LAN or Tailscale tailnet. It is not a GitHub Actions runner and
does not use VNC, the rendezvous relay, or a cloud control plane. Drones hold
no GitHub credentials and never push to remotes; Pilot remains the single brain
that owns repository remotes and orchestrates worktrees. Drones remain disabled
unless the worker owner explicitly configures an authorized workspace and
operation permissions. See the
[Drone fleet offload architecture and runbook](drone-fleet-offload.md) for the
complete Pilot-to-Drone offload design.

## Menu bar app

On a Mac running macOS 26 or later, open `Drone.app` from the Drone release
archive. From a checkout, run `bun drone` or choose the `DroneApp` scheme in
Xcode. Opening the app checks for an existing worker. It leaves the installed
worker, workspace, and permissions in place until you apply changes.

1. Click the radar in the menu bar and select **Set Up Drone**. Install `tmux`
   if prompted. Check the suggested name (defaults to this Mac's Computer
   Name), workspace (`~/Developer/Drone`), and allowed operations (terminals,
   jobs, files, and Git).
   **Install & Start** installs the bundled worker and starts the per-user
   `app.blau.drone` LaunchAgent at login. Select **Install optional agent tools
   with Homebrew** to install the six agent tools. Credentials remain opt-in.
2. In Pilot, open **Settings → Drones** and choose the worker. Compare the
   code on both Macs. Approve in Pilot, then click **Pair** in Drone. The Pilot
   can use everything the Drone allows; clear a box first to allow it less.
   Reject unexpected requests.
3. Click the radar to check connected Pilot Macs, active jobs, open terminals,
   and system-wide CPU and memory usage. A sweep indicates running work,
   workspace sync, or recent output on an attached terminal. Reduce Motion
   keeps the beam still. A dot signals a pairing request and an exclamation
   mark indicates a worker problem.

**Pause New Jobs** lets existing work finish. **Resume Jobs** accepts new
work again. **Quit Drone** closes just the menu bar app. **Stop Worker**
disconnects Pilot and interrupts jobs. Applying settings reinstalls the bundled
worker and restarts it. For older workers that lack activity counters, the
menu shows dashes until you update the worker.

## Quick bootstrap (one step)

In Pilot, open **Settings > Drones**, click **Copy Setup Command**, and paste it
into Terminal on the other Mac, which needs macOS 26 or later and Homebrew:

```bash
brew update && brew install joeblau/hb/drone && drone setup --yes --enroll <token>
```

That installs or updates Drone, allows terminals, jobs, files, and Git, and pairs
with that Pilot. There are no codes to compare and nothing to approve. The token is
what proves the pairing, so treat it as a secret. On an existing Drone, let active
jobs finish first, because the worker restarts. Requires Drone 0.0.6 or later.

To update a Drone that is already paired, click **Copy Update Command** in the same
place and run it there. It keeps the pairings and settings:

```bash
brew update && brew install joeblau/hb/drone && drone setup --yes --no-pair
```

A Drone pane that is waiting for access offers the same command, and opens its
terminal once the Drone allows it.

To pair by comparing codes instead, run `drone setup` on the worker and choose
**Pair** in Pilot.

For an agent-ready Mini, use **Settings → Drones → Copy Agent Setup Command** and run it in Terminal on the Mini. The command includes the installer and pairs the worker with this Pilot. You can also run the installer directly from this checkout:

```bash
sh packaging/install-drone.sh --pilot-agents
```

Run it as the macOS user who will run Drone. It installs Drone and tmux, prepares Claude Code, Codex, Kimi Code and Grok Build and Node/npm for the Claude and Codex chat adapters, then starts the worker, offers pairing and runs `drone doctor`. For an already paired, idle Mini use `sh packaging/install-drone.sh --pilot-agents --yes --no-pair`. In Pilot, use **Sync Agent Sign-Ins** for a readiness check of these four CLIs and to authorize the paired Mini for job-scoped credentials.

For a worker without the agent runtimes, the installer also supports unattended setup.

```bash
sh packaging/install-drone.sh --no-pair --yes
```

The CLI built from this checkout and the menu bar app both default to
`~/Developer/Drone` and allow `terminal,jobs,files,git`. Terminals and jobs run as
your macOS user and can access files outside that folder. Use `--name`,
`--workspace`, and `--permissions` (or `BLAU_DRONE_NAME`,
`BLAU_DRONE_WORKSPACE`, and `BLAU_DRONE_PERMISSIONS`) to choose other
settings. Re-running setup preserves the installed name, workspace,
permissions, and listener port unless you override them with flags or
environment variables. By default, Bonjour advertises this Mac's name, local
hostname, model, and chip as untrusted discovery hints so Pilot can tell
machines apart before pairing.

Pairing is the only gate. A paired Pilot can use whatever the Drone allows, and
keeps up when you change that with `--permissions`. To allow one Pilot less, use
`drone pair --grant`, `drone grant`, or `drone revoke-grants`; that choice then
stays as you set it. `agent` is never on by default because it lets jobs use stored
secrets.

Before 0.0.6 a Drone allowed only jobs by default, and so did each pairing. Setup
moves a Drone that still has that default to the new one and says so. A pairing
that was granted only jobs then follows the Drone's settings, except for `agent`.
To keep a Drone jobs-only, run `drone setup --permissions jobs`. Setup with
`--enroll` adds the default operations to whatever is already allowed.
`drone enroll <token> --grant <list>` changes only the pairing, and warns when the
Drone's settings block a requested grant.

Setup checks for `tmux`, starts the per-user LaunchAgent, runs health checks
and offers pairing. Verify the code before granting access. Use `--no-pair`
to defer pairing and `--yes` to accept the workspace without a prompt.
Neither flag approves a controller.

## Optional agent tools

To install the six agent tools, run `drone setup --install-agent-tools`
with the CLI built from this checkout or select the Homebrew option in
Drone settings. The first opt-in runs `brew bundle --no-upgrade` with the
[Drone Brewfile](../packaging/drone/Brewfile). Grant `agent` permission
separately if needed.

```brewfile
# Drone node agent harnesses
cask "claude-code"       # Anthropic
cask "codex"             # OpenAI
cask "cursor-cli"        # Cursor
cask "antigravity-cli"  # Google
cask "grok-build"        # xAI
brew "opencode"          # homebrew-core, tracks v2, pulls ripgrep
```

The bootstrapper records the installed package versions and Brewfile SHA-256 in
`bootstrap-manifest.json` (mode `0600`) under the private worker state directory.
Once `bootstrapped_at` is recorded, setup skips subsequent bundle installs.

After opt-in or with `--brewfile`, `drone doctor` checks that
every harness binary (`claude`, `codex`, `cursor-agent`, `agy`, `grok`,
`opencode`) resolves as an executable on `PATH` and runs `brew bundle check`
as the pass-fail gate. Both must succeed for the bootstrap gate to report `ok`.

## Keychain-backed secrets (`drone setup --secrets` / `drone secrets add`)

Agent harness CLI tokens are stored exclusively in the drone user's macOS login
Keychain under service `app.blau.drone.secrets` — never in wire frames, logs,
or persisted request JSON.

- **Interactive setup or individual entry:**
  ```bash
  drone setup --secrets
  drone secrets add ANTHROPIC_API_KEY "<token>"
  ```
- Each entry is written via `security add-generic-password -U -s app.blau.drone.secrets -a <name> -w <value> -T <path-to-droned>`,
  granting silent read ACL access only to the installed `droned` binary after
  the initial one-time authorization.
- After writing each secret, the CLI immediately performs a round-trip
  read-back verification (`security find-generic-password`) and records **only**
  the reference name and metadata (never the secret value) in `secret-refs.json`
  (mode `0600`).
- **Headless Mac Mini requirement:** the login Keychain must be unlocked for
  silent access (macOS auto-login on a headless Mac Mini satisfies this; a
  locked Keychain fails closed with `errSecInteractionNotAllowed`).
- At spawn time, `toolRun` and agent `create` requests supply `envReferences`
  (`[ENV_VAR: secret_ref_name]`). `droned` resolves values strictly in memory
  into the child process environment and feeds every decrypted value into
  `DroneSecretScrubber`, which strips matching lines (and encoded variants)
  before output hits the wire or logs.

## Throughput benchmark (`drone doctor --bench`)

Run `drone doctor --bench` (or Pilot's benchmark probe over the authenticated
Noise channel) to send a 64 MiB chunked probe and classify the link:

- **`local`**: `latency_ms < 5` and `throughput_mbps > 500` → Pilot transfers
  uncompressed git bundles (`compression: "none"`).
- **`tailnet`**: `latency_ms <= 50` (including sub-5 ms links at `<= 500 Mbps`) →
  Pilot transfers zstd-compressed bundles (`compression: "zstd"`).
- **`remote`**: `latency_ms > 50` → Pilot transfers zstd-compressed bundles
  (`compression: "zstd"`).

Benchmark results are cached per drone for 24 hours and invalidated immediately
on reconnect. Unbenchmarked or expired links default conservatively to zstd
compression regardless of drone advertisement.

## Maintenance draining (`drone drain` / `drone resume`)

Each worker runs a single unified state machine (`idle`, `busy`, `syncing`,
`draining`) persisted to `machine-state.json` (mode `0600`) and advertised in
the 10-second heartbeat (`status` + `active_job_id`). Workspace locking and
busy status share one gate so a busy, syncing, or draining drone never accepts
new work.

```bash
drone drain   # Finish any active sync/job, reject new work (drone_draining), transition to draining
drone resume  # Clear drain flag and return to idle once no work is active
```

When a node enters `draining` mid-fleet, Pilot's `DroneFleetScheduler`
immediately stops routing new work to it and rebalances queued requests onto
remaining idle nodes.

## Prerequisites and installation

- macOS 26 or later and `tmux` on both Macs.
- For a source build, use a checkout of this repository and the pinned Xcode
  toolchain. Build `DroneTools` or use `apple/bin/build-drone.sh` for a signed
  universal package.
- Direct TCP reachability between the Macs (same LAN or over Tailscale).
  Internet access is not required for LAN execution; provider and build traffic
  is separate and is never proxied by Pilot. Drones never hold GitHub
  credentials or authenticate to git remotes.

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
`BLAU_DRONE_PERMISSIONS` is the owner-configured ceiling: what a paired controller
can use unless it was granted less. Terminals and process jobs
intentionally run with the worker user's authority; they are not an OS sandbox.
Pair only Macs you trust, and narrow the ceiling where a Drone should do less.
Typed tool calls additionally need a worker-issued lease from the local
approval/control path. The hardening and recovery checklist remains a
prerequisite for broader rollout. Installation creates a per-user `app.blau.drone` LaunchAgent with
`RunAtLoad`, crash supervision, restart throttling, private state directories,
and two bounded log generations. It does not install a root daemon, cron job,
or unmanaged shell loop.

## Pairing Pilot

1. Start `droned` on the worker (for example via `drone setup`) on the same LAN
   or joined to the same Tailscale tailnet.
2. In Pilot, open **Settings > Drones**. Select a Bonjour candidate on LAN, or
   add a worker manually by LAN hostname/IP, Tailscale IPv4 (`100.64.0.0/10`),
   Tailscale IPv6 (`fd7a:115c:a1e0::/48`), or Tailscale MagicDNS hostname
   (such as `mini-2.tailnet-name.ts.net`, or a short node name with a
   configured tailnet domain). `DroneTailscaleResolver` normalizes every
   address into the same `DroneEndpoint.hostPort` so LAN and Tailscale WAN
   connections traverse the identical pinned Noise IK TCP code path with no
   hardcoded IPs. Discovery and DNS names are only reachability hints and are
   never identity or authorization.
3. Run `drone pair` on the worker before choosing
   **Pair** in Pilot. Interactive `drone setup` already waits for pairing.
   Compare the code on that Mac with the code in its **Saved Drones** row.
   If they match, type **y** on the worker and click **Approve** in Pilot.
   You can approve in either order. Both approvals must finish within two
   minutes. An older build on either Mac can limit this to eight seconds.
4. For manual/scripted pairing, compare the verification code printed by
   `drone pairings` on the worker and approve on both sides: **Approve** in
   Pilot and `drone approve <request-id>` on the worker. Add `--grant <list>` to
   allow that Pilot less than the Drone's settings do. Use `drone reject` or **Reject** for an unexpected identity.
   A changed key requires a fresh approval and never replaces the old pin
   implicitly.
5. Run `drone status` and check for **Connected** in Pilot. To recover from
   interrupted pairing or **Unauthorized**, leave `drone pair`
   running on the worker, or restart it if it exited. Choose **Pair Again**
   on its saved row and compare the codes again. The saved identity stays
   in place. If Pilot reports **Identity changed**, verify the Mac separately.
   **Rescan** only refreshes discovery.

Each Pilot/controller and worker has independent key material in
Keychain-protected storage. No fleet-wide key exists. Pairing private keys stay on their originating Mac. Pilot can send a provider access credential to a worker specifically trusted for subscription jobs. Registry and Bonjour metadata are separate from command output. Treat
job output and file/diff results as sensitive: arbitrary executed programs can
print secrets, and bounded output is not automatic redaction.

## Choosing where a terminal runs

The window toolbar has a **Run on** menu while a terminal or Agent Chat pane is
selected: Local (the default), Smart, then every paired Drone. Offline and
draining Drones are listed but cannot be chosen. Type to filter the list.

Local and each connected Drone show system-wide CPU use as a percentage inside
the gauge. The arc fills and changes from green through yellow and orange to red
as load rises. A dash means there’s no fresh measurement. Offline machines have
no gauge. While Pilot is running, it keeps local CPU, local job counts, and
connected Drones’ CPU cached in the background so the menu opens with current
readings instead of starting empty, then refreshes every second while open.
Pilot uses the worker’s heartbeat when available. On older Macs with pipe
support, Pilot measures the change over one second with `iostat` every ten
seconds in the background and at most every five seconds while the menu is
open, a job is active, or a client requests `fleet.status`, discarding cached
readings after 30 seconds or on disconnect. The first request before a reading
completes can still return `null` for `cpu_percent`.

Active job counts appear as text and in each gauge’s tooltip. Local counts
agents working in Pilot terminals and Agent Chat across workspaces. A Drone
counts Smart assignments preparing a copy, routed commands, and working chats.
Pilot uses the higher of the running count and the worker’s reported job count
to avoid counting the same job twice. The `running_jobs` field in `fleet.status`
matches the menu. A local agent sending work to a Drone counts locally while
its command counts on the Drone.

When a Drone sends fleet telemetry with its heartbeat, its count sits in a ring
filled to its CPU use: green, then orange from 70%, red from 90%. Drones without
telemetry show the count alone.

The menu decides where commands run, not where the terminal is. The shell, its
history, and any agent in it stay on this Mac. Requires Drone 0.0.7 or later and
its `terminal` permission.

- **Claude Code** started in the terminal stays signed in here and sends each
  Bash command to the chosen Mac. Its file tools, hooks, and MCP servers keep
  running here. The choice applies from the next command, also in the middle of a
  conversation. Shell routing uses the controller’s Claude sign-in. Whole-agent delegation in Smart starts Claude on the selected Drone. Its sign-in follows the subscription setting described below.
- **Typed commands** in zsh go too, and are shown as `@drone 'command'`. A line
  that changes the shell itself, such as `export`, or that uses a shell function
  runs here. In bash only Claude's commands are routed.
- **git, gh, editors, and agents** always run here, so commits and pushes use the
  real repository. `CommandRouteTools.localPrograms` is the full list. A command
  line that contains one of them runs here as a whole.
- **Agent Chat** routes Claude's commands the same way. Codex, Cursor, Grok, Kimi,
  and Gemini have no way to hand over their commands, so they move to the Drone
  and need to be installed and signed in there. See
  [Running on a Drone](agent-chat.md#running-on-a-drone).

`CommandRouter` sends the current files, prepares dependencies, runs the
command, brings back changes, and reports the output, exit code, and folder. `DroneProjectSync` makes the copy, with the rules described for Agent Chat:
ignored files such as `.env` and `node_modules` are not sent, and this Mac's
version wins a conflict. Panes on the same project share one copy per Drone. It
stays there for the next command and is not removed automatically.

Choosing a Drone starts the first copy right away. `DroneObjectTransfer` lists
what the Drone is missing, splits it into batches of about 8 MB, and sends several
at once, each as a Git pack. Files that do not get smaller are sent as they are
instead of being compressed again. A finished batch stays on the Drone, so a copy
that is interrupted, or a Pilot that is closed, continues with the batches that
are missing. A batch is sent again after 90 seconds without any movement; there
is no limit on the whole copy. Copies of more than 8 MB show their progress in the
terminal, in the chat, and next to the Drone's name in the **Run on** menu. A
command that is stopped while it waits does not stop the copy.

The project's path in a command, and in its output, is rewritten between the two
Macs. Files outside the project generally remain on this Mac. Smart also supports
Claude scratchpads as described below. If a Drone chosen by name is unavailable
the command fails.
If Pilot is not open, commands run here with a notice.

A command that has started keeps running when Pilot quits. Its terminal, or the
agent that ran it, waits and shows a notice; when Pilot opens again it continues
with the output and keys that had not arrived, so nothing is lost or repeated.
Pilot holds one record per running command in `~/.pilot/commands`: the command's
session on the Drone, its project folders, and how far its output and keys got.
The command itself, its output, and typed keys are not written down. The record
is removed once the command's files are back on this Mac.

- A terminal that closed while Pilot was closed hands its command to the pane's
  next shell, which continues it. Another shell in the same pane leaves it alone.
- Control-C while waiting, or ending the waiting program, stops the command; the
  next Pilot ends it on the Drone and brings back its files.
- An agent's command that does not come back within a minute of Pilot opening is
  ended the same way. So is any command of a pane that is deleted.
- A Drone ends a program after 30 minutes without Pilot. A command that ended
  that way reports it, and its files still come back.

### Preparing project dependencies

Pilot runs `DroneProjectSetup` on the assigned Drone after syncing a checkout
and before starting a routed command, remote chat, or fleet job. Remote chats
check again at the start of each turn. Selecting a destination, warming a copy,
and `fleet.sync` alone do not run installers. Shell routing uses the existing
terminal permission. The separate `fleet.run` API needs a worker that grants
the Git and jobs leases for dependency setup.

| Project files | Automatic setup on the Drone |
| --- | --- |
| `package.json` with `package-lock.json` or `npm-shrinkwrap.json` | `npm ci` including development dependencies |
| `package.json` without a lock or pinned manager | `npm install --no-package-lock` |
| `pnpm-lock.yaml`, `yarn.lock`, `bun.lock`, or `bun.lockb` with `package.json` | Install using the matching manager in frozen or immutable mode |
| `pyproject.toml` with `uv.lock` | `uv sync --frozen` |
| `requirements.txt` | Create a worker-local `.venv` and use pip to install the requirements |

For JavaScript, Pilot checks the working directory and its ancestors up to
the project root, preferring a locked project. An exact `packageManager` pin
selects the manager. Missing package managers are installed under the Drone
checkout's Git metadata. The worker uses an available Node runtime with npm
or installs Node 24 through Homebrew. Numeric `.nvmrc` and `.node-version`
entries request a major version. Provisioning supports majors 20, 22, 24,
and 26 when Homebrew offers the matching formula. Python requirements need
Python 3 with venv support. A missing uv can be installed through Homebrew.

Each checkout serializes setup. A successful install records hashes in the
worker's Git metadata. Changing a manifest, lockfile, or JavaScript tool
version triggers a new install. An absent environment or missing direct
JavaScript package can also trigger setup. Pilot excludes installed
`node_modules` and `.venv` directories from the changes sent home. Setup
has a 15-minute limit. An installer failure reports its step and exit code
and the next job can try again.

Run jobs only from projects you trust. Installers can execute package lifecycle
scripts as the Drone user. They use the worker's network and package registry
configuration. Dependency setup runs before Pilot sends any subscription credential. Keep local secrets and build outputs Git-ignored.
External services, browser applications, and files outside the checkout must
be available separately on the worker.

### Subscription sign-in for agent jobs

In **Settings → Drones**, open the paired Mini’s actions menu and enable **Use This Mac’s Agent Subscriptions**. Pilot binds the setting to that Mini’s verified identity. Changing the identity requires enabling the setting again. Disable it to stop forwarding credentials for new launches.

- Smart assignments and remote chats for Claude, Codex, Kimi, and Grok can use the main Mac’s provider sign-in. Pilot sends the launch credential over its paired, Noise-encrypted pipe after project setup. The credential stays out of the command line, workspace sync, and Pilot’s job recovery record.
- Smart accepts `pilot-route --agent --provider <cli> <mode>` with the assignment on stdin. The five CLI names are `claude`, `codex`, `agy`, `kimi` and `grok`. Codex, Kimi and Grok receive private temporary login directories. Grok obtains its subscription access token through its external-auth provider command. Pilot omits refresh tokens and API keys. Kimi and Grok can refresh expiring credentials on the main Mac before dispatch. An already-running job remains subject to the lifetime of its issued access token. Kimi tokens typically last 15 minutes. For longer uninterrupted Kimi sessions, sign in once on the worker with `kimi login` and use the worker’s own sign-in.
- Google jobs run the Antigravity CLI. Smart installs the CLI if needed and checks `agy login --status` before placement. Starting a Google job on a signed-out Mini offers Google authorization. Pilot opens Google on the main Mac, accepts the authorization code or callback URL and delivers the code over the encrypted pipe. The Mini completes the exchange and keeps the renewable login in its own Keychain. Smart offers this sign-in when its available Minis are signed out. [Google’s Antigravity authentication guide](https://antigravity.google/docs/install/?tab=cli)
- A trusted worker can access the credential while it runs the job. Ending the job removes its temporary login on normal exit or cancellation. Provider expiration and revocation determine how long a copied access token is usable.

### Distributing subagent work

Select **Smart** in **Run on**. Pilot assigns each eligible shell command before
it starts copying files, so simultaneous commands can use different Drones.
While several Drones are working, the toolbar and the Smart row show their count.
Local and named destinations keep their existing behavior.

- Claude Code uses the shell wrapper in both terminals and Agent Chat. Pilot
  matches child-session tool calls to their shell commands when the chat
  supplies both. A notification alone never starts a command. Overlapping
  shell calls can spread out even when the agent supplies no child ID.
- In a new Pilot zsh terminal, select Smart before starting `agy`, `codex`,
  `cursor-agent`, `gemini`, `grok`, `kimi`, or `opencode`. Pilot routes
  noninteractive `zsh -c` commands launched inside linked Git worktrees named
  `subagent-*` or beneath a `worktrees` directory. Open a new terminal after
  upgrading Pilot to load the shell integration. A shell that skips startup
  files, uses another shell, or strips Pilot's environment stays outside this
  integration.
- New Smart Claude sessions launched from Pilot’s zsh integration load a
  session-scoped SubagentStart hook. General-purpose and workflow subagents
  receive instructions to hand their Git project assignment to
  `pilot-route --agent <permission-mode>` on stdin. The local agent forwards
  the assignment and returns the worker’s response. Each invocation reserves a
  Drone, prepares a separate workspace and dependencies, and runs Claude there.
  The worker uses its own execution environment and the configured subscription sign-in. File changes
  are collected before the runner exits. Git conflicts produce a failure and
  a recovery reference. Coordinator files outside the Git workspace must be
  included as task context or handled by the local agent.
- The parent agent keeps its session and credentials. Outside whole-agent delegation, Pilot distributes shell
  work it receives. Private model calls, in-process file tools, and subagents
  that never issue a routable command stay with the parent. A chat already
  hosted on a Drone continues to run there.

Claude shell commands in Smart can use one user-owned
`/private/tmp/claude-<uid>/s/<session>/scratchpad` (also spelled `/tmp/…`).
Pilot copies the top-level files and subdirectories named in the command or
working directory into a private folder for that command. It recognizes simple
shell assignments such as `T=/…/scratchpad` followed by `cd $T/results`. Each
command has its own copy. Wait for a producer to finish before starting a
command that reads its output. Commands cannot share live locks or services
through these copies.

Pilot keeps unrecognized temporary paths, mixed sessions, symlinks, hidden
files, and selections exceeding 16 MiB or 2,048 entries local. Explicit
loopback URLs in the command or selected script also keep the work local.
Dynamically constructed paths, services, and dependencies outside the selection
may be unavailable. On completion, Pilot checks the returned files against
the original hashes before merging. A conflicting edit keeps the Mac’s file
and reports the folder on the Drone. A return larger than 32 MiB also requires
recovery there. Pilot never retries a started command locally.

Smart considers connected workers with pipe support, fresh heartbeats when
available, and spare capacity. It excludes draining workers. For new work it
prefers available, lightly loaded Drones and spreads new worktrees across them.
An idle worktree or recognized child keeps its preferred Drone for ten minutes
so later commands can reuse build products. Concurrent agent commands in one
checkout prefer different Drones. Each uses a separate copy, and Pilot merges
their results one at a time with the conflict rules above.

Smart ordinarily runs a command locally while more than 64 MB still needs to be
copied. Recognized child commands and additional parallel agent commands wait
for their copies so the first large build can run remotely. When no Drone is
available, Smart runs locally with a notice. A started command never moves or
runs twice.

Pilot writes its helper to `~/.pilot` when it starts. `pilot-route` connects to a
socket there that only this user can open. Any program running as this user can
use it to run commands on the Drone a pane has chosen, which is what a terminal on
that Drone already allows. A terminal opened before Pilot could route loads the
helper when a Drone is chosen; a running agent has to be restarted once.

Smart considers connected Drones that aren’t draining. It prefers Drones that
aren’t busy or syncing, then picks the one with the fewest of this Mac’s lanes,
then the fewest running jobs using the same counts shown in the menu. A tie
favors a recorded worktree for this project, then recent use for this project,
recent use overall, and finally
the fleet’s link ranking. Smart chooses again when you select it or when the
Drone handling a pane’s commands disconnects or starts draining.

With Smart, each Git folder a command runs in is a lane: the project, or a
worktree such as the ones Claude Code's parallel agents work in. `DroneLanes`
keeps every command of a lane on one Drone, so the folder is copied once, build
products are reused, and two Drones never send back changes to the same folder.
The pane's Drone takes its first lane. A folder that starts while another of the
pane's lanes is in use goes to the Drone Smart prefers, which is the least busy
one, and is copied there first. Lanes outnumbering Drones share the least busy.
A lane keeps its Drone while a command runs and for 10 minutes after the last
one, so a build and the test after it land together; then its Drone is free
again. A lane whose Drone goes away moves to another one. The **Run on** menu
shows how many other Drones the pane is using, as in `mini-m6-03 +2`. A Drone
chosen by name takes every lane.

A pane can also be opened as a terminal on the Drone itself. That shell runs
there, needs tmux, and starts in the worker's workspace folder. If the Drone has
not allowed terminals, the pane shows the setup command to run there instead.
Choosing anything under **Run on** turns it back into a local terminal, after a
confirmation when a command may still be running.

Pilot renders such a terminal with Ghostty, so full-screen programs work.
Ghostty can only run a local process, so its child is `nc` on a Unix socket in a
private `0700` directory. Pilot accepts one connection from the same user and
removes the socket. Terminal bytes from a Drone are untrusted: they cannot change
the pane's saved folder or resolve links against this Mac's folders. As with
`ssh`, a remote program can set the clipboard but not read it.

## Owner-approved controller permissions and central tools

On the worker, use the private local control socket through the CLI:

```bash
drone controllers
drone grant <controller-uuid> terminal
drone grant <controller-uuid> terminal,jobs,files,git,agent
drone revoke-grants <controller-uuid> terminal
drone grant-tools <controller-uuid> 00000000-0000-0000-0000-000000000001 files,jobs,git 300
drone grant-tools <controller-uuid> 00000000-0000-0000-0000-000000000001 files,jobs,git,agent 3600
drone drain
drone resume
drone revoke <controller-uuid>
```

`controllers` lists authenticated connected controllers. `grant` requires one
of those controllers and a nonempty subset of `terminal,files,jobs,git,agent`
(the `all` shorthand expands to `terminal,jobs,files,git`; `agent` must be
granted explicitly because it allows spawning long-running agent CLIs with
Keychain secret references under separate `DroneAgentResourceCaps`); it
replaces that controller's non-tool grant set. The requested permissions must
also be enabled by `BLAU_DRONE_PERMISSIONS`. Approving a pairing grants everything
enabled there unless the approval names less; connecting or appearing in a list
grants nothing. `revoke-grants` removes only the named
permissions from that controller and works while it is disconnected. Removing
`terminal` denies new terminal requests, detaches its attachments, and stops
output delivery without terminating detached shells.

`grant-tools` requires a connected controller, the configured workspace ID, a
nonempty subset of `files,jobs,git,agent`, and a lifetime of 1–900 seconds
(or 1–3,600 seconds when `agent` is included). It issues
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
requests cancellation of running tool processes, deletes tracked Keychain
secret items per secret reference via `security delete-generic-password` (clearing
`secret-refs.json` so revoked workers retain no stale agent tokens), and reports
success only after pin removal succeeds. Already accepted edits retain their
recorded outcome.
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
- Pilot connects over the regular network and uses peer-to-peer Wi-Fi (AWDL) only
  when that fails or takes longer than two seconds. Peer-to-peer Wi-Fi shares the
  radio with the regular network, and answers can take hundreds of milliseconds.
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
([run 41701765935](https://github.com/openblau/made/actions/runs/41701765935)).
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
  controller on the worker when replacing or retiring it; `drone revoke` also
  purges tracked Keychain secret entries via `security delete-generic-password`
  (and individual secret entries can be removed or verified via the local
  control commands). Backup and restore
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
present on their selected Drone. The separate subscription-enabled agent launches are described above.
