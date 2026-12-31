# Agent Chat pane

Pilot's **Agent Chat** pane provides a native chat UI for Claude Code, Cursor,
Codex, Kimi Code, Grok Build, and Gemini through Antigravity. It speaks
the [Agent Client Protocol](https://agentclientprotocol.com) (ACP, v1) using
one JSON-RPC 2.0 message per line over the agent's stdin/stdout.

Source: `apple/Sources/Pilot/AgentChat/`. Tests: `AgentChatTests`,
`AgentTranscriptTests`, `AgentToolVerbTests`, `AgentRedactionTests`,
`AgentActivityMachineTests`, `AgentTimelineTests`, `AgentQuestionTests`, and
`AgentChatGalleryTests`.

## How each agent is launched

| Agent  | Command                | Notes |
|--------|------------------------|-------|
| Claude | `claude-agent-acp`     | ACP adapter around the Claude Agent SDK. `CLAUDE_CODE_EXECUTABLE` points it at the user's installed `claude`. |
| Cursor | `cursor-agent acp`     | Native ACP. |
| Codex  | `codex-acp`            | ACP adapter around `codex app-server`. `CODEX_PATH` points it at the user's installed `codex`. |
| Kimi   | `kimi acp`             | Native ACP. |
| Grok   | `grok agent stdio`     | Native ACP. |
| Gemini | `agy acp`              | Native ACP through Antigravity CLI. Sign in with `agy login` in a terminal. |

For remote Google chats, Pilot prepares Antigravity CLI on the selected Drone and checks its subscription with `agy login --status`. Pilot opens Google in the main Mac’s browser to authorize a new Mini. Paste the code or callback URL into Pilot to finish. For Claude, Codex, Kimi and Grok, the paired Mini can use the main Mac’s subscription when enabled in Drone settings.

For local chats, Pilot never downloads or bundles the adapters. When one is missing, the pane
shows the exact pinned install command (`@agentclientprotocol/claude-agent-acp@0.101.0`,
`@agentclientprotocol/codex-acp@2.5.0`, the versions Pilot was verified
against). Pointing each adapter at the installed CLI keeps the chat on the same
CLI version, configuration, and login as the user's terminal.

The executable and environment come from the user's login shell
(`$SHELL -l -i -c 'env -0'`, captured once per launch, delimited by random
markers so shell start-up output is ignored). A GUI app otherwise inherits
launchd's minimal environment and would not find the CLIs or their runtimes.
Variables a parent Claude Code session exports (`CLAUDECODE`,
`CLAUDE_CODE_SESSION_ID`, …) are removed so a nested `claude` does not think it
is a subprocess of that session; user configuration such as
`CLAUDE_CODE_USE_BEDROCK` is kept. Environment values are never logged.

## Trust boundary

Agent stdout and stderr are untrusted input:

- Lines longer than 16 MiB close the connection before they are parsed, and the
  framer rescans only new bytes, so a long line costs linear time.
- JSON nesting deeper than 64 levels is rejected.
- Non-JSON stdout lines are ignored (some agents print diagnostics there).
- Only the last 16 KiB of stderr is retained, for error messages.
- At most 32 permission requests queue; more are answered `cancelled` and
  leave no record. So are malformed requests: an id that is not a number or a
  string of at most 256 bytes, or no usable option. Only the first 16 options
  are kept.
- Each pane keeps at most 2,000 transcript items per session, dropping the
  oldest 10% at once when over (pending approvals are never dropped); the
  agent keeps the full history. At most 64 child sessions are rendered.
- Tool-call fields are bounded before they are kept: paths 4 KiB, names and
  ids 256 bytes, subjects 512 characters, error summaries 200 characters
  (redacted before they are clipped), 64 content blocks and 512 KiB of their
  text, 64 locations, 256 KiB per thought and per terminal-output buffer
  (newest bytes kept; the partial line at the cut is dropped so a secret cut
  in half cannot lose the key or prefix its redaction rule needs).
- Raw `rawInput`/`rawOutput` JSON is size-measured by an early-exit walk; over
  256 KiB only a bounded text prefix is kept. These per-step payloads share a
  64 MiB budget per pane; past it, the least recently written settled steps
  are evicted (running steps never are) and the Inspector says
  "Detail evicted".
- Writes to stdin use `F_SETNOSIGPIPE`, so an exited agent surfaces as a write
  error rather than a `SIGPIPE` that terminates Pilot.

Pilot advertises **no** `fs` or `terminal` client capabilities. Agents use
their own built-in file and shell tools under their own permission rules,
exactly as in their TUI; Pilot never reads or writes files on an agent's
behalf. Requests for those methods are answered `Method not found`.

Permission requests are shown to the user and never auto-approved (see
[Approvals](#approvals)). Cancelling a turn first answers every open request
`cancelled`, as ACP requires.

Sign-in is never initiated from Pilot. If an agent reports `auth_required`,
Pilot completes only a silent method the agent itself marks as cached (Grok's
`cached_token`); otherwise the pane shows the CLI's login command to run in a
terminal. Pilot never opens a browser or selects API-key auth, which could
change how the user is billed.

## Context, prompt caching, and usage

The agent owns the conversation. Pilot sends only each new prompt
(`session/prompt`), so the agent builds every model request with its own prompt
caching, compaction, and context management. To keep caching intact, a pane
keeps one long-lived agent process per session, passes no extra MCP servers
(the agent keeps its configured ones, and with them its cacheable prompt
prefix), and adds nothing to the system prompt.

Usage appears in two places only: a disabled item at the end of the
Conversation menu (the ⋯ button left of the model trigger; "Context 58.1k /
258.4k · Cache 97%") and the
Inspector's Meta tab for the run, which **Show Run Usage** in the Inspector's
Actions menu opens from any subject (never per step or per subagent: agents
report usage only for the root session). The composer shows no meter. Usage is normalized because agents disagree on what
`inputTokens` means: Grok's includes cache reads, Claude's and Codex's do not,
Codex reports no cache writes, and Kimi reports no per-turn usage over ACP
(only context size). These semantics were measured against Claude Code
2.1.318, Codex 0.166.0, Kimi Code 2.5.0, and Grok Build 1.0.70; re-verify
`ChatAgent.inputTokensIncludeCacheReads` when an agent changes its reporting.

In the Meta tab the meter reads `used / window · Cache NN% · cost`, labelled
"reported by <agent>". Tokens are reported per turn, never per step or per
subagent, because no agent reports per-tool or per-subagent usage. Step,
thought, and group subjects show the session's model.

## Transcript tiers

The transcript has three tiers of disclosure.

1. **Narrative**: user messages, agent prose, code and diff blocks, notices,
   and plan rows. Agent prose has no bubble, is selectable, and offers a
   hover-only **Copy** for the whole message plus one per fenced code block;
   ` ```diff ` fences are colored by `+`/`−` line. Only `http`, `https`, and
   `mailto` links survive. User messages are right-aligned bubbles with no copy
   control, and their attachments are small chips above the text. A prompt
   queued for the next turn is an outlined bubble at the end of the transcript.
   A closing questionnaire renders as a form (see [Questions](#questions)).
   Plans render as one `☰ Plan · 3/7 done` row at the latest position
   of their turn.
2. **Activity**: consecutive tool calls, reasoning, and subagents between two
   narrative rows fold into one activity card that streams while live and
   settles into a one-line receipt.
3. **Inspector**: a trailing drawer with the raw, redacted detail of one step,
   thought, agent, group, plan, or the whole run.

Raw commands never label a row in the thread. In the thread, copy controls
appear only on hover and only for prose, code blocks, and step commands.

## Activity cards

`AgentTimeline.project` folds the root transcript into rows. Approval records
and plan updates do not split a group. Consecutive subagents inside a group
become one roster. Decided approval records render after the group holding
their tool call, except automatic ones, which fold into their step as a check
mark and "Auto-approved".

The collapsed header is one plain line,
`{summary}  {n} steps, {n} commands auto-approved, {k} failed, {n} stopped  {duration}`,
for example `Explored files  9 steps, 1 failed  42s`. A narrow header drops the
auto-approved count first. The failed count (drawn in the failure color),
stopped count, and duration always stay. The summary comes from the dominant kind of step: reads and searches
give "Explored files" (or the repository name when one is supplied), edits
"Edited files", commands "Ran commands", fetches and web searches
"Researched", and subagents "Coordinated agents". When no single kind covers at
least half the steps, the summary is "Worked". A live group uses the present
tense ("Exploring files", "Working").

Expanded steps sit in a card indented under the header, with the verb in a
muted column and the subject beside it.

Weight scales with size:

- A settled group of at most three rows with no failures, subagents, or
  pending approval renders inline without card chrome.
- A live group past 15 rows shows its last 6 under "N earlier steps".
- An expanded settled group past 15 rows shows its first 2 and last 2 around
  "Show N more".
- A collapsed group still lists its failed steps and failed agents beneath
  the header; past 6, the older ones fold into "N earlier failures".

### State machine

Each card's state is `idle → live → settling → settled`, computed by the pure
`AgentActivityMachine` from typed events: `stepStart`, `stepEnd`, `stepFail`,
`agentSpawn`, `agentEnd`, `reasoningDelta`, and `reasoningEnd`. The projection
rebuilds every group's inputs from the transcript on each render, so no live
event can be lost.

- Any start event (`stepStart`, `agentSpawn`, `reasoningDelta`) makes the
  group live, including a late start after it settled.
- A live group starts settling once it is closed (a narrative row follows it,
  or the turn ended) and nothing in it is running.
- A settling group becomes settled when the view acknowledges that the 0.18 s
  ease-out collapse animation finished. Under Reduce Motion, in a hidden
  window, or for an inline group, the acknowledgement is immediate.
- Replayed history is always settled.

Collapse is never driven by a timer or the scroll position. Live and idle
cards are expanded; settling and settled cards are collapsed. A user's
disclosure toggle overrides that for the group. While live, the card streams
the newest step at the bottom and shows the elapsed time in its header. When no
step is running, a shimmer status line (static under Reduce Motion, updated at
most four times a second) joins the header.

### Verbs and glyphs

`verbForTool` turns each call into a human verb with a 14 pt monochrome
vector glyph. It resolves the tool name first (ACP `name`, Claude's
`_meta.claudeCode.toolName`, or Grok's `_meta["x.ai/tool"].name`), then the
shape of `rawInput`, then title heuristics, then the ACP `kind`.

| Glyph | Example (settled) | While running |
|-------|-------------------|---------------|
| Command | `Ran git status` | `Running git status` |
| Read | `Read Package.swift`, `Read 3 files` (sub-line: two names `+N`) | `Reading …` |
| Search | `Searched "chain\|protocol" in hyperevm` | `Searching …` |
| Edit / Create | `Edited transport.ts (+42 −7)`, `Created notes.md` | `Editing …` / `Creating …` |
| Delete / Move | `Deleted old.swift`, `Moved a.swift` | `Deleting …` / `Moving …` |
| Fetch | `Fetched example.com/path` | `Fetching …` |
| Web search | `Searched the web for "…"` | `Searching the web …` |
| Plan | `Updated plan` | `Updating plan` |
| Agent | `Delegated: <description>` | `Delegating: …` |
| Tool server | `Used <server> · <tool>` (MCP) | `Using …` |
| Tool | `Used skill <name>`, `Compacted conversation`, `Switched mode` | |

An unknown tool falls back to its title, then its tool name, then "Tool
call", never raw JSON. "Thought" is reserved for reasoning. Edit line counts
are computed once, when a call completes, and omitted past 20,000 lines per
side or when a diff was truncated. Hovering a step shows the exact command or
arguments (redacted, with control and bidirectional characters escaped) in a
tooltip, plus a **Copy command** button that copies at most 64 Ki characters,
redacted. Clicking a step opens it in the Inspector. Each step also exposes
**Copy command**, **Open in Inspector**, and (when offered) **Ask to retry**
as accessibility actions.

### Failed, stopped, and rejected steps

Outcomes come from the ACP status plus Claude's
`_meta.claudeCode.nonExecutionKind`:

- **Failed**: `failed` status. Red status dot and inline error summary (the
  first meaningful line, at most 200 characters). Counted in `{k} failed`.
- **Stopped**: `interrupted` or `cancelled` (including ACP's `cancelled`
  status), or a call still running when the turn ended. Hollow gray dot,
  counted in `{n} stopped`, never as a failure.
- **Rejected**: `nonExecutionKind` of a rejection, a permission rule, or an
  auto mode decision. Counted as stopped.

When a turn ends, calls still running become stopped: `cancelled` when the
stop reason was `cancelled`, otherwise "not finished". Calls inside a subagent
the agent still reports running stay live (see [Subagents](#subagents)).
Durations are client receive times; replayed history has none.

## Reasoning

While the newest item of a running turn is an open thought, the card's live
line is the last complete sentence of that thought (Markdown stripped,
redacted, at most 80 characters). Otherwise it shows "Waiting for approval"
when a request is pending, then "Working…". It is hidden while a step is
running, because that step's own row already says so.
When the thought ends (at the next item in its session, a new message ID, or
the end of the turn), it settles into the card as `Thought for 12s`. Without
both times, for example in replayed history, it reads `Thought`.

Full reasoning text is only shown in the Inspector's **Reasoning** tab. It is
never copyable from the thread, and in the Inspector it is selectable only
when reasoning export is allowed (see [Inspector](#inspector)).

Pilot does not enable Claude's thinking summaries; it does not set
`CLAUDE_CODE_THINKING_DISPLAY`. Claude Code sends no thought chunks by
default, so for Claude the live line normally shows "Working…" and never claims
a thought.

## Subagents

Pilot opts into ACP's subagents RFD (`clientCapabilities.subagents`):

- Claude and Codex announce each subagent with `subagent_update` and run it as
  a child session.
- Grok runs a child session without announcing it; its chip takes the title of
  the parent's running spawn call and ends when the turn ends.
- Kimi reports delegation as one tool call with streamed updates, which renders
  as a step.

Parallel subagents render as a roster: a wrapping row of chips
`{status dot} {name} · {steps}`, each at most 160 pt with tail truncation and a
tooltip giving the name, lifecycle, elapsed time, and step counts. Clicking a
chip opens that agent in the Inspector with its own nested activity card and
final prose. When no subagent is running, the roster collapses to
`{n} agents · {done} done · {failed} failed` (plus `{s} stopped` when any
were cancelled), and its chevron shows the chips again.

| Lifecycle | When | Dot |
|-----------|------|-----|
| queued | Announced, no work reported yet | Gray dashed ring |
| running | Reported running | Filled live color, pulsing (static under Reduce Motion) |
| done | Idle with a stop reason | Green check |
| ended | Idle without a stop reason | Green check |
| failed | Stop reason `error`, or an error reported | Red cross |
| cancelled | Stop reason `cancelled` | Hollow gray ring |
| background | Still reported running after the root turn ended | Half ring |

When the agent process exits or is shut down, every running or background
subagent ends as cancelled and its running steps and open reasoning close, so
nothing stays live for a process that is gone.

## Inspector

The Inspector is a trailing overlay drawer above the transcript. It does not
reflow the table, resizes from 240 pt to the smaller of 520 pt and 85% of the
pane, and slides in over 0.18 s (instantly under Reduce Motion). It is closed
by its close button or Esc, and by a click outside it when the pane is
narrower than 560 pt. While open, Tab cycles only among its own controls.

| Subject | Tabs | Opens on |
|---------|------|----------|
| Step | Input, Output, Meta | Output |
| Thought | Reasoning, Meta | Reasoning |
| Agent | Output (nested card and final prose), Reasoning when the child reasoned, Meta | Output |
| Plan | Output, Meta | Output |
| Group, run | Meta | Meta |

Meta lists the start, end, duration, tool, kind, status, exit code, locations,
edit counts, and model, plus group counts and member lines for a group.
Missing data is named rather than left blank: "No input reported by <agent>",
"No output reported by <agent>", "No reasoning reported by <agent>", or
"Detail evicted".

### Redaction

Every string that reaches a sink passes through `AgentOutputRedaction.swift`
first. The sinks are step labels, detail lines, tooltips, **Copy command**,
live status lines, error summaries, chip names and tooltips, approval
subjects and option names, accessibility labels and announcements, plan text,
Inspector text, every copy except **Copy Unredacted**, and every export.

The policy masks values with `••••` and leaves the rest in place:

- `Authorization` and `Proxy-Authorization` headers, `Bearer` tokens, `Cookie`
  and `Set-Cookie` headers, and the password in `scheme://user:password@host`.
- Prefixed tokens: Anthropic and OpenAI `sk-`, GitHub `ghp_`/`gho_`/`ghs_`/
  `ghu_`/`ghr_`/`github_pat_`, Slack `xox?-`, AWS `AKIA`/`ASIA`, Google `AIza`,
  GitLab `glpat-`, npm `npm_`, Stripe `sk_`/`rk_` live and test keys, and JWTs.
  Tokens of 16 characters or more may keep their known prefix as a hint.
- Values of secret-named keys in env, YAML, JSON, and CLI flags: any key
  named or ending in `password`, `passwd`, `secret`, `token`, `apikey`,
  `authorization`, or `cookie`, joined by `_`, `-`, `.`, or nothing
  (`accessToken`, `clientSecret`, `PGPASSWORD`); a `secret` segment anywhere
  (`SECRET_KEY_BASE`); any `*_key`, `*_pass`, or `*_pwd` behind a separator;
  `privateKey`, `accessKey`, and similar qualified keys; and `auth`, ignoring
  case. The key stays visible; numbers, booleans, `null`, and `$VAR`
  references are left alone.
- PEM and PGP private-key bodies (`-----BEGIN PGP PRIVATE KEY BLOCK-----`) and
  PuTTY `Private-Lines`; an unterminated `BEGIN` masks to the end of the text,
  and an `END` with no `BEGIN` before it masks everything before it.
- The whole content of files named `.env*`, `*.pem`, `id_rsa*`,
  `id_ed25519*`, `.netrc`, `.npmrc`, `.pgpass`, `.git-credentials`,
  `credentials*`, or `.docker/config.json`, at every sink: Inspector, exports,
  step tooltips, **Copy command**, and the approval card (where the raw input
  sits behind **Reveal secrets**).

JSON is redacted key by key and string by string before it is printed. Prose
and notices are masked only for known-secret shapes (prefixed tokens, bearer
tokens, Authorization headers, URL passwords, PEM keys), so a sentence such as
"the token is invalid" is untouched. Every quantifier is bounded, and text over
64 KiB is redacted off the main actor. A `redacted` chip appears whenever
something was masked.

Text is redacted before it is truncated, so a secret that straddles the cut
cannot leak its head. Inspector pages stop at 200 lines with a
`truncated · show all` chip, which re-redacts the full text without the limit.

### Copy and export

The Actions menu offers only what applies to the current subject:

- **Copy Input** and **Copy Output** copy the full redacted text.
- **Copy Unredacted** copies the raw text of the current Input or Output tab
  (or Reasoning, only when reasoning export is allowed). It also declares
  `org.nspasteboard.ConcealedType` so clipboard managers skip recording it.
- **Export Step JSON…** and **Export Run Trace JSON…** write redacted JSON.
- **Export Reasoning…** writes redacted plain text and appears only when
  reasoning export is allowed.
- **Ask to Continue…** appears for a failed agent.

Exports ask for a location first, suggesting a sanitized file name. Nothing is
written without a chosen URL, and the file is never opened. A run trace is
`{"schema": "cockpit.agent-chat.trace/1", "redacted": true, "reasoningIncluded": …, "agent": …, "items": […], "subagents": [{"childSessionID": …, "items": […]}]}`;
a step export carries the same `schema`, `redacted`, and `reasoningIncluded`
keys around one `step`. Each item has `key`, `session`, `turn`, `replayed`, and
`type` (`user`, `assistant`, `notice`, `thought`, `step`, `plan`, `agent`, or
`approval`) plus that type's fields. Unless reasoning is included, a thought
carries `"reasoningExcluded": true` instead of its text.

Reasoning export is off by default. Turn it on with:

```bash
defaults write app.blau.pilot agentChat.allowReasoningExport -bool true
```

The setting is read each time it is needed, so it takes effect without
relaunching.

## Controls

- **Stop** cancels the root turn (`session/cancel`) after answering every open
  permission request `cancelled`. Calls still running become stopped. Subagents
  the agent keeps running are shown as background rather than stopped.
- **Steer** is used only when the agent's `initialize` result advertises
  `_meta.steering.supported`. A message sent during a turn then goes to
  `_session/steering` with `_meta.steering.idleBehavior = "promptRequired"`,
  with its attachments encoded as in a prompt. The user bubble appears once the
  agent reports `injected`. A `promptRequired` answer queues the message while
  the turn runs, sends it at once if the turn already ended with `end_turn`, and
  otherwise returns it to the composer. A failure (such as a model without image
  input), an unrecognized outcome, or no answer within 15 seconds returns the
  text and attachments to the composer with an error.
- **Queue for next turn** applies to agents that do not advertise steering.
  The queued message fills one slot (later text and attachments are appended,
  up to the limit for one message) and shows as an outlined bubble, "Queued for
  after this turn". It can be removed there, which also deletes its attachment
  copies, and is sent only after the turn ends with stop reason `end_turn`.
  Any other ending returns it to the composer, as do stopping, restarting, or
  switching the agent and a closed connection.
- A message is not steered or queued while its attachments are still being
  added.
- **Ask to retry…** (failed steps) and **Ask to continue…** (failed agents)
  only pre-fill the composer with a redacted request naming the step or agent.
  They never send, and never resume a tool call. Ask to retry is not offered
  for replayed, stopped, or rejected steps.
- **Send again** appears on the notice of a failed turn and resends the last
  prompt's text and attachments.

## Questions

Some agents end a turn with a questionnaire written as Markdown. Pilot shows it
as a form when the reply **ends** with one to twelve questions, each followed by
two to twelve choices numbered from 1. Choices must be written `[1]`, or as a
plain numbered list with at least one marked "(Recommended)". Anything else,
including replies with code blocks, over 32 KiB, or with prose after the
choices, stays ordinary prose. Replayed questionnaires also stay prose.

- Each question takes one answer, or several when it says so ("choose any") or
  recommends more than one. The agent's own "Other" choice becomes the
  **Something else** field that every question ends with.
- A pane at least 520 pt wide shows all questions in the transcript, with
  **Use Recommended** and **Send Answers** below them. A narrower pane docks
  them above the composer one at a time, with **Back** and **Next**. Resizing
  keeps the answers.
- The agent's recommended choices start out selected, but nothing is sent until
  the user presses **Send Answers**. A questionnaire is never treated as an
  approval.
- Answers go to the agent as an ordinary prompt with one numbered line per
  question, such as `1. [2] App-local only`. Written answers are marked
  "Other:".
- The user can type in the composer instead. Its placeholder says "Or answer in
  your own words", and an unsent draft survives sending the form. A narrow pane
  with a draft keeps the composer in place of the docked questions.
- **Copy Questions** in the form's context menu copies the redacted message.

Source: `AgentQuestions.swift` (parsing and drafts),
`AgentQuestionFormView.swift`, and `AgentQuestionPresenter.swift` (inline or
docked).

## Approvals

A pending request docks above the composer as an approval card for the head of
the queue, with "N more" when others wait. The card asks for the action
("Run a command in made?", never "Running" before it is approved) over the full
command or arguments in monospaced text, which scrolls when it is long. It names
the requesting agent when that is not the root agent (the subagent's title, or
"untracked subagent").
Control and bidirectional characters are escaped so the input reads exactly as
it will run, and secrets are masked behind **Reveal secrets**.

- The card shows one button per option the agent sent, with the agent's own
  names (single-line redacted). The agent's first option is the rightmost.
  Pilot keeps no
  allowlist and never answers on the user's behalf unless the user turned on
  [Auto-approve](#auto-approve) for the session.
- Only the first option can be the default, and never when it is
  `allow_always`, an `exit-plan` option, or any option of a `switch_mode`
  request.
- The card never takes focus by itself. Return chooses the default only after
  the user focuses the card, and only for the request that was showing when it
  was focused.
- **Cancel Request** answers `cancelled`. It is in the card's context menu and
  accessibility actions, and is also a button when no option rejects.

A decision is recorded only after the answer was written to a live connection.
The record stays in the timeline after its group as "Approved · <option>"
(allow options), "Rejected · <option>" (any other option), "Cancelled",
"Withdrawn by agent", or "Stopped", followed by the requested action
("Approved · Allow · Run git push origin main"); the raw request title is
only its tooltip. An agent can withdraw an open request with
`$/cancel_request`. The id must match exactly (a string never matches a
number), and Pilot answers the withdrawn request with error `-32800`.
Stopping a turn, a closed connection, or a restart records open requests as
"Stopped".

### Auto-approve

A small **Auto-approve** switch sits beside the paperclip under the composer's
input. Narrow composers drop its label, and the narrowest move it above the
input. It appears only while a session
is up (ready or running a turn) and is hidden while the agent starts, needs
setup, or failed.

- It is session-scoped and in memory only: off for every new session, never
  saved, and reset whenever the agent stops — a new conversation, an agent
  switch, a restart or reconnect, a closed connection, or closing the pane.
- Turning it on first asks on a sheet ("Approve <Agent> requests
  automatically?"; Cancel is the default). Cancel leaves it off. Turning it
  off needs no confirmation and applies to every later request.
- While on, a `session/request_permission` is answered with the agent's
  `allow_once` option. Pilot never chooses `allow_always` or a reject
  option on its own. A request with no `allow_once` option, a `switch_mode`
  request (such as leaving plan mode), or an `exit-plan` option is left for
  the user on the normal approval card, so the agent's mode never changes
  automatically.
- A request already waiting when the user confirms is approved the same way.
- Each automatic answer still produces its decided record, shown as
  "Auto-approved" on its step (or as its own row when the step is not in the
  transcript) and exported with `autoApproved: true` in the
  Inspector's run trace. It follows the same rule as a manual decision: the
  record is written only after the answer reached a live connection.

## Keyboard

- In the composer, Return sends and Option-Return or Shift-Return inserts a
  newline. An input method's marked text keeps Return. While a turn runs,
  Return steers (when the agent advertises steering) or queues for the next
  turn instead of starting a new one.
- Cmd-. stops the running turn from the composer or the transcript. Esc closes
  the Inspector first; otherwise it stops a running turn only when the
  composer is empty, so a half-written steer is never lost.
- In the transcript, `j` and `k` move a step cursor (with a focus ring) over
  visible steps, collapsed cards, roster chips, and approval records; a
  collapsed card is one stop. Enter or Return opens the item under the cursor
  in the Inspector and `/` focuses the composer. Shift-Tab from the composer
  moves focus to the transcript, and clicking a row focuses the transcript
  and places the cursor there. The keys apply only while the transcript is
  first responder, so typing elsewhere is never intercepted.
- Approval cards never take focus automatically; see [Approvals](#approvals).
- In the Inspector, Esc closes the drawer and returns focus to where it was,
  and Tab and Shift-Tab cycle within the drawer.

## Persistence

The composer accepts photos and videos through its paperclip picker, paste,
or drag and drop. Removable thumbnail chips appear above the draft. Messages
can contain media without text. Images are downsampled to at most 2,048 pixels
and 1 MiB each before sending; up to eight attachments are allowed per message.
Source images are limited to 20 MiB and videos to 100 MiB. Decoding and copying
run off the UI thread, and invalid files leave the draft intact.

Images use ACP image content when the agent advertises image support. Otherwise,
images and videos use ACP resource links to pane-owned local copies; the agent's
tools and model determine which media it can analyze. Videos are not advertised
as native video prompt content. Copies live in Application Support under
`app.blau.pilot/ChatAttachments/<pane UUID>` and are removed when the pane is
deleted. Removing an unsent chip also removes its copy.

### Model picker

The composer's model trigger (`agent-chat.agent`, "Model and provider") shows
the model and reasoning level when available, for example "6.1 Sol Low", and
the agent's name until a model is known. Compact composers show the provider
mark alone. The trigger opens a Liquid Glass card above the composer. A blue
glass dot marks the current model and reasoning level.

- The right rail opens on the running agent. Hover over an icon to see the
  provider name. Select another provider or Favorites to browse its models.
- The list shows up to seven models, including the current selection.
  **Show more** reveals the remaining models. Search checks all models by
  name or ID, ignoring case and diacritics. Hover over a row or open its
  context menu to star it.
- Drag a row under Favorites to reorder it. Esc during the drag puts it back.
  VoiceOver offers Move Up and Move Down. Search results do not reorder.
- Click a grid cell to select a model and reasoning level together. Models
  without a `thought_level` option have a Default column.
- The running agent's tab shows speed and session mode controls in the footer
  when the agent offers them.

Typing searches, ↑/↓ and Return pick a row, Tab moves from the list to the
reasoning column and the footer, and Esc closes the popover. Closing returns
focus to the composer unless a click moved it out of the pane. A reasoning
choice or a model on another provider closes the popover; a model choice on
the running agent keeps it open when a reasoning column follows it, because
Codex re-advertises reasoning levels per model.

Every option comes from the agent. Pilot prefers `configOptions` (model,
`thought_level`, `mode`, `model_config` categories) and changes them through
`session/set_config_option`, applying the full option list the reply carries;
older adapters advertising `models` or `modes` lists use `session/set_model`
and `session/set_mode`. `config_option_update` (full list or a bare
`currentModelId`) and `current_mode_update` are displayed as reported. A
selection is shown only after acknowledgement or an agent update; a rejected
change keeps the previous value and draft and shows the failure under the
composer. Advertised names and descriptions are bounded and stripped of
control and bidi formatting characters before they are kept; a choice or
current value with no name displays its ID cleaned the same way (the raw ID is
used only in requests). `xhigh` reads "Extra High", and a repeated option-name
prefix ("Thinking Low") is dropped.

Picking a model on another provider switches the pane to that agent (as a
provider switch always did) and selects the model once the new session is
ready, if it still advertises it; otherwise the composer says it is no longer
offered. Picking another model on the agent that is still starting replaces
the pending choice, so the latest pick is the one applied. Opening the picker
automatically discovers missing provider catalogs through the installed ACP
agents. A loading row is replaced with selectable models as soon as discovery
finishes, without switching the active provider or modifying the draft or
conversation. Failed discovery offers a retry row with the setup/error detail
in its tooltip. Closing the picker cancels outstanding discovery.

A row for the running agent, on its own tab or under Favorites, is enabled only
while the session can change models (ready, not mid-turn or mid-change) and
advertises that model. When the live session advertises no model list, its tab
shows the cached rows dimmed with the tooltip "Not offered by the running
session". The footer classifies a current mode the agent did not list by its
reported ID and name, so an unlisted unrestricted mode still shows the warning
shield.

**Mode safety.** A mode whose ID or name marks it unrestricted (Claude
`bypassPermissions`, Codex `agent-full-access`, Kimi `yolo`, or any name with
"bypass", "full access", "yolo", or "danger") is sent only after the user
confirms a sheet on the pane's window, "Allow <Agent> to run without
asking?", whose default button is Cancel. The popover closes first. Pilot
never selects such a mode by itself, including on restore; a mode the agent
switches to on its own is only displayed. Configuration changes, mode
included, require an idle session.

**Catalog cache and favorites.** Each agent's last advertised model list and
reasoning levels are cached in `UserDefaults` under
`agentChat.modelCatalog.<agent>` (at most 200 models and 64 KiB, descriptions
dropped first; corrupt or oversized data is ignored) so other providers' tabs
can list models immediately on subsequent opens. Missing catalogs are loaded
using a separate short-lived connection (`initialize`, then `session/new`),
without a prompt, configuration change, history replay, or saved pane session
ID. Discovery uses the chat launcher and existing authentication, supports
advertised silent authentication, bounds requests to 45 seconds each, and
closes its process on success, failure, timeout, or cancellation. Interactive
sign-in remains in the terminal. The cache stores only what the agent
advertised; Pilot does not maintain a hard-coded catalog or modify
authentication to select a model, and the agent may still refuse a cached
model. Favorites live under `agentChat.favoriteModels` as an ordered list of
`{agent, model}` (at most 50) and show with each agent's cached name, falling
back to the sanitized model ID. The order is the user's; a new favorite goes
last.

**Conversation menu.** New Conversation, Restart Agent, and the disabled
context item (`agent-chat.context`) live in the borderless ⋯ button
(`agent-chat.conversation-menu`) immediately left of the model trigger.

The pane kind is stored in SwiftData as a raw string, so adding it needed no
schema migration. The selected agent and each agent's ACP session ID live in
UUID-keyed `UserDefaults`, like terminal fast commands, and are removed when
the pane is deleted. When the agent supports `session/load`, reopening a pane
replays the previous conversation; otherwise a new session starts and the pane
says so.

## Running on a Drone

Claude Code stays on this Mac, and **Run on** sends only its commands to a Drone.
See [Choosing where a terminal runs](drone-rollout.md#choosing-where-a-terminal-runs).
The rest of this section is about the other agents.

**Run on** in the window toolbar moves the conversation to a Drone, to another
Drone, or back to Local. The agent stops on the old Mac and starts on the new
one; the pane, its transcript, and the approval cards stay the same. A chat can
move whenever no turn is running.

`AgentChatDroneRun` does this in `prepare`, `turnWillStart`, `turnDidEnd`, and
`leave`:

- **Agent.** It runs over a [pipe](drone-execution-protocol.md#pipes-pipev1) with
  the environment of a login shell on the Drone, so it uses the Drone's own
  sign-in, settings, and approval rules. The agent and its adapter must be
  installed there; the pane names whatever is missing and the command for it.
  Pilot sends no credentials.
- **Project.** The workspace must be a Git repository. `DroneProjectSync` copies
  everything Git does not ignore, committed or not, with the last 50 commits, to
  `pilot-chats/<project>-<pane>` in the Drone's workspace folder. Ignored files
  such as `.env` never leave this Mac, so a project that needs them has to get
  them on the Drone separately. Submodules arrive empty and Git LFS files as
  pointers. A large first copy shows its progress and
  [continues after an interruption](drone-rollout.md).
- **Dependencies.** Pilot [prepares project dependencies](drone-rollout.md#preparing-project-dependencies)
  on the Drone before starting the agent and rechecks them before each turn.
  A project’s package install scripts can run on the Drone.
- **Turns.** Files changed here are sent before each message, and files changed
  there come back before the turn ends. They arrive as uncommitted changes; the
  branch, index, and stash are not touched. When both sides changed the same
  lines, this Mac's file stays as it is and a notice says how to see the Drone's.
  Commits made by the agent are kept in `refs/blau/drone-commits/`.
- **Conversation.** Claude Code and Codex get their own saved conversation file
  and continue it. An append-only rule applies in both directions: a longer copy
  replaces a shorter one, and copies that went different ways are never merged.
  Other agents, and any conversation that cannot be loaded, get the visible
  messages as text ahead of the next prompt, at most 120,000 characters.
- **Permissions.** The model and permission mode carry over. Modes that act
  without approval, and Auto-approve, are switched off by a move, because they
  were agreed to for one Mac.

If the connection drops, the agent keeps working for up to 30 minutes and Pilot
picks the stream up where it stopped. Going back to Local, or deleting the pane,
removes the copy on the Drone, but only when everything in it is on this Mac. If
the Drone cannot be reached, choosing Local a second time continues from the
visible messages and leaves the rest there. The agent's conversation file stays
on the Drone.

Photos can be attached if the agent accepts images. Videos stay on this Mac.

## Known gaps

- Agents are stopped when their pane is deleted. On quit, closing stdin is what
  ends them; adapters exit on EOF.
- Slash commands are not exposed yet.
- Kimi's cache figures exist only in its local session logs and are not read.
- Markdown rendering covers inline styles and fenced code blocks only.
