# CLI and platform compatibility

Last inspected: 2026-09-23. These are observed development-machine versions,
not a completed real-provider support matrix.

| Component | Version | Current evidence |
| --- | --- | --- |
| macOS | 26.6.2 (25G83), M5 Pro / 48 GB | Native app/runtime build; fixture integrations run |
| Swift | 6.2.4 | Swift 6 package builds; concurrency checking enabled |
| Xcode | 26.3 (17C529) | Native app builds and is signed locally |
| tmux | 3.6a | Alternate-screen redraw, resize, input, detachment/restart, native mouse/link forwarding, and sustained bounded capture pass; attachments advertise OSC 8 hyperlinks |
| libghostty-spm | 1.6.20260922 (Ghostty `3c47ca159368`) | Pinned; desktop terminal views (host-managed I/O) exercised by the Debug probe |
| SwiftTerm | 1.20.0 | Pinned; iOS terminal view |
| Hummingbird | 2.26.0 | Actual loopback MCP requests exercised with fixture credentials |
| Codex | 0.154.0 | Three real sessions/two profiles; authenticated messages, native approvals/completion, scoped stop, explicit resume and runtime reconnect pass. Native UI input/clipboard/resize/history and normal/forced UI quit preserve the process and draft |
| Codex | 0.155.1 | Authenticated cross-provider MCP delegation, messages/results, model/effort overrides, same-session follow-up, retry and retained closure pass; see [orchestration validation](orchestration-validation.md) |
| Codex | 0.156.1 | Inbox-reminder hooks in the interactive TUI: whole-map selective hook trust, `UserPromptSubmit`/`PostToolUse` context and one `Stop` continuation, MCP `PostToolUse`, and `/new`, `/clear`, `/resume`, `/fork` identity tracking, with a mock provider; see [inbox reminders](#inbox-reminders) |
| Claude Code | 2.1.280 | Inbox-reminder hooks, one `Stop` continuation, and `/clear`/`/resume` identity tracking in the interactive TUI with a mock provider; cross-provider mail with Codex 0.156.1 |
| Claude Code | 2.1.278 | Same orchestration checks pass in both coordinator and worker roles |
| Claude Code | 2.1.272 | Three real sessions/two profiles; native account/process configuration, authenticated messages, permission/completion hooks, scoped stop, explicit resume and runtime reconnect pass; both profiles report the same account |
| Claude Code | 2.1.273 | Basic-terminal launch/resume and checkout recovery pass; native UI input/clipboard/resize/history and normal/forced UI quit preserve the process and draft. Native permission/completion hooks, read-only MCP discovery and normal exit pass; full coordination remains unverified |
| OpenCode | 1.18.32 | Plugin status, MCP, inbox continuation, coordinator waiting and composer detection verified in the [V9 spike](decisions/V9-opencode-integration.md) with a local MLX model; end-to-end evidence below under [OpenCode](#opencode) |
| Kimi Code | 2.1.1 | CLI identification, shared-home plugin loading, MCP handshake through the stdio bridge, lifecycle hooks, ordinary CLI use and explicit resume checked with a local mock model. Initial-task trust/composer handling is covered by a terminal fixture. |
| Pi | 0.87.1 | Extension loading, authenticated tool bridge against a mock MCP server, lifecycle reporting, standard composer and saved-session resume checked with isolated profiles and a local mock model; see [Pi](#pi) |
| Antigravity CLI | 1.5.15 | Shared-plugin hooks and MCP bridge, workspace trust before the initial task, status, conversation adoption, prompt-time inbox reminder and explicit resume checked against the signed-in account with Gemini 3.8 Flash (Low); see [Antigravity CLI](#antigravity-cli) |

`Prototypes/native_profile_selection.py` verifies two concurrent native project
windows per current CLI in the signed Release app. Native `/status` account
displays match the authorized clones, and actual child process indicators prove
the selected configuration directories and removal of inherited fake provider
credentials. Both live basic-mode sessions report **Activity unknown**. The
Codex clones have distinct stored account contexts; Claude A/B share an account,
and the different-account Claude check remains deferred by the user. No model
prompts are sent by this check.

## Capability behavior

### Team setup authentication

The onboarding adapters were checked against Codex 0.155.0 and Claude Code
2.1.278 help and unauthenticated status commands in fresh, isolated temporary
profiles. Codex reports `Not logged in` on stderr; Claude returns JSON status.
Parser fixtures also cover successful status, unknown output, and errors.
Login PTY lifecycle, environment isolation, and verification use fake CLIs in
automated tests. Real browser OAuth completion with separate provider accounts
has not been exercised for this wizard.

Setup uses `codex login` / `codex login status` and
`claude auth login` / `claude auth status --json`. For these providers, unsupported
status output is reported as Unable to verify, never inferred from credential-file
presence. Kimi's local credential check is described below.
This authentication check is independent of the coordination capability matrix
below and does not send a model prompt.

### Agent sessions

The adapter checks `--version` and `--help` before spawning an agent. Codex and
Claude Code are recognized by provider identity, without a version allowlist.
New releases remain coordination candidates; the table records tested versions,
not permitted versions. Missing `--add-dir` support rejects a multi-directory launch.
Missing native conversation IDs disable resume; no global resume selector is used.

Codex 0.154.0 rejects `--add-dir` with a read-only sandbox. Chauffeur reports an
explicit `-s read-only` or `--sandbox read-only` agent preset combined with additional
folders before inspecting or spawning the CLI (including `=read-only` forms).
Remove additional folders or explicitly choose `workspace-write` in the agent preset.
Native configuration and managed policy can also affect effective permissions;
the CLI still enforces them. Ordinary sessions retain their configured permissions.
Delegated orchestration workers explicitly use native YOLO mode, as described in
[orchestration validation](orchestration-validation.md); this does not change presets
or the coordinating session.

`Prototypes/real_checkout_recovery.py` verifies a moved main repository,
replacement primary/additional Git metadata, restored-checkout resume with actual
conversation recall, live-removal refusal, and clean removal preserving the
branch. It passed with Codex 0.154.0 and Claude Code 2.1.273 in basic-terminal
mode, using authorized private profile clones. Hook evidence is recorded
separately below; full coordination remains unverified.

`Prototypes/real_repository_access.py` also passes on these versions using the
signed Release runtime. Real tools read and write the selected primary worktree
and additional repository, including paths with spaces. The main checkout is
not added to the launch and remains unchanged, as does a sibling worktree.
Killing and restarting only the private runtime preserves the real CLI process,
conversation and recorded launch; both providers complete another tool-using
turn after recovery. Claude uses explicit basic-terminal mode. This does not
claim OS sleep/wake or LaunchAgent-update coverage.

`Prototypes/real_terminal_controls.py` uses the same authorized clones in a
signed isolated Debug app. Both current CLIs pass native trust prompts, Unicode
typing, copy/paste, resize, normal/forced UI quit, preserved unsent input and
same-process reattachment, followed by another provider reply. Unicode replies
are searchable and copyable from their captures. Native link/mouse forwarding and
sustained bounded-history rotation have separate fixture evidence in
[implementation status](implementation-status.md). Final workload coverage is
deferred to V2.

`Prototypes/native_attention_smoke.py` passes with Codex 0.154.0 and Claude Code
2.1.273 in an isolated signed Debug app. Each session makes one authenticated,
read-only discovery call with native one-time approval. The app shows Claude's
permission request as **Needs attention**, clears it after tool use, and shows
**Turn finished** after the reply. Completion remains finished after the idle
notification interval. Both CLIs provide native conversation IDs and report
**Exited** after `/exit`. No messages or delegation are exercised. Claude
2.1.273 now has the candidate integration path, still labelled unverified.

Codex's status path is turn completion through `notify`. It does not
prove approval or input status; these remain unknown when no supported event is
available. Claude uses launch-scoped hooks, which may be affected by native trust
or managed policy. Silence and output volume never set completion.

The private native LaunchAgent lifecycle check also passes with Codex 0.154.0
and Claude Code 2.1.273: normal UI quit, launchd crash recovery, the Settings
restart button, bundled-helper replacement, and a real user-performed sleep/wake
cycle. Both providers reply afterward with the original conversation context,
unchanged process/terminal identities, and correct Unicode output. See
[service recovery](service-recovery.md#private-native-service-fixture).

The default Codex and Claude launch routes have real credential and scoped-stop evidence.
Cross-provider orchestration has the dated evidence above; broader release workload
coverage remains open. See
[V3](decisions/V3-mcp-and-status.md). Both baseline CLIs pass native metadata
discovery/isolation/removal checks for the optional
[Chauffeur skill](coordination-skill.md). File installation status does not
override CLI skill policies or establish model use of the guidance.

### Inbox reminders

Coordinated Claude Code and Codex sessions get a short "Chauffeur: N new inbox
messages" reminder through native hooks when mail arrives while they are busy:
after the next tool call (`PostToolUse`, including MCP tools), at the start of a
prompt (`UserPromptSubmit`), or as one continuation before the turn ends (`Stop`).
Reminders never include senders or bodies and never wake an idle session.

- **Claude Code** runs the hooks from Chauffeur's launch-scoped `--settings` file.
  Its TUI labels the one intended continuation "Stop hook error: Chauffeur: …";
  that label is Claude's, and the turn continues normally.
- **Codex** skips hooks it does not trust. Before each launch Chauffeur runs
  `codex app-server --stdio` in an empty temporary `CODEX_HOME`, reads
  `hooks/list`, and trusts exactly its own session-flag hooks with a whole
  `-c hooks.state={…}` map. Hashes are cached per executable, version and hook
  definition. The user's own trusted hooks keep running, untrusted ones stay
  skipped, and nothing is written to `~/.codex`. If `hooks/list` fails, times out
  or lists anything unexpected, the session launches without reminders and
  discovery reports "Inbox reminders unavailable for this Codex version".
- Codex still prompts "Hooks need review" at startup when the **user** has
  untrusted hooks of their own; "Continue without trusting" keeps Chauffeur's.
- Codex's title generator runs a side thread whose `notify` carries another
  thread ID. Chauffeur takes the native conversation from the trusted
  `SessionStart` hook instead.

`Prototypes/codex_inbox_hooks_smoke.py` and
`Prototypes/cross_provider_inbox_smoke.py` check these behaviors through the real
runtime and the real TUIs with local mock providers, so they need no accounts.

### Idle coordinators

- **Claude Code** starts a new turn when a background Bash command exits, and its
  `Stop` hook lists running `background_tasks`. Coordinators wait with
  `chauffeurctl wait-for-work` in the background and use no tokens meanwhile.
- **Codex** keeps background commands running but never starts a turn when one
  exits. With the result wake on (the default), Chauffeur types a one-line prompt
  into an idle Codex coordinator when a worker reports or stops. Otherwise the
  coordinator waits inside `chauffeur_inbox`.
- **Codex sandboxes** (`workspace-write`, `read-only`) block commands from the
  runtime socket. `wait-for-work` and progress auto-registration then fail with a
  fallback message; MCP tools and hooks are unaffected.

### Orchestrated follow-up turns

Automatic terminal submission checks provider identity, completion, live pane
identity, cursor state, and an empty recognized composer before every submission.
There is no version allowlist. Busy sessions, drafts, dialogs, and unknown composer
layouts are refused; the coordinator can close and replace a worker instead.
Delegated Claude launches disable prompt suggestions in launch-scoped settings
so ghost suggestions do not occupy the composer. Ordinary sessions keep their settings.

Worker completion is an attributed MCP result, separate from terminal submission
or native turn-finished status. Messages do not wake an idle agent; coordinators
wait for results while their turn remains active.

### OpenCode

OpenCode runs its own TUI in tmux, like the other agents. Each launch adds a configuration layer through `OPENCODE_CONFIG_CONTENT`;
nothing is written into the user's OpenCode configuration. See [V9](decisions/V9-opencode-integration.md) for the measured
behaviour and the rejected alternatives.

- **Identification:** a semver `--version` and `opencode serve` / `opencode acp` in `--help`, which OpenCode prints to stderr. No
  version is pinned.
- **Configuration:** OpenCode always reads `~/.config/opencode`. A team's OpenCode directory is passed as `OPENCODE_CONFIG_DIR`,
  which OpenCode loads as an extra layer on top of the global one, not as a separate profile. Setup therefore copies nothing into
  it.
- **Models:** models and providers, including local servers, come from the OpenCode configuration. Chauffeur suggests models from
  `opencode models` and doesn't check that a local server is running; OpenCode reports that error in its TUI.
- **Environment:** inherited `OPENCODE_*` variables are removed, as are provider credentials such as `OPENAI_API_KEY` and
  `ANTHROPIC_API_KEY`. A configuration that reads a key with `{env:OPENAI_API_KEY}` doesn't get it under Chauffeur; store the key
  with `opencode auth login` or in the configuration instead.
- **Status:** a bundled plugin reports session start, running, attention (permission and question dialogs, including a subagent's,
  and model errors) and turn end through `chauffeurctl`. Subagent sessions never change the session's status or conversation.
  Pressing Esc is not an attention state.
- **Blocked options:** `--pure` (disables plugins, and so status), `--mini`, `--no-replay` and `--replay-limit` (a different UI),
  and the options Chauffeur manages: `-s`, `-c`, `--fork`, `--prompt`, the server options, subcommands and the project argument.
- **Additional folders:** granted through `permission.external_directory`, since OpenCode has no `--add-dir`.
- **Auto-approve:** `--auto` approves anything the configuration doesn't explicitly deny. Delegated workers always get it.
- **Inbox reminders and waiting:** mail at turn end continues the turn once through the plugin, and mail during a turn is appended
  to the next tool result. An idle coordinator is woken by the plugin's own `wait-for-work` when a worker reaches a milestone, so
  it ends its turn while workers run. OpenCode's MCP client drops a call after about 300 s whatever its timeout, so
  `chauffeur_inbox` waits at most 240 s in OpenCode sessions.
- **Follow-ups:** the composer is recognized from the prompt box around the cursor, as described in V9.
- **Evidence:** `Prototypes/opencode_smoke.py` passes against the real runtime, OpenCode 1.18.32 and Claude Code 2.1.281 with
  scripted mock models: plugin loading from a data root with a space, permission and question attention (none under `--auto`),
  mid-turn and turn-end mail, an OpenCode coordinator waking once per result from an OpenCode and a Claude worker, a follow-up
  through the composer rule, resume with `-s`, `/new` taking the session over (mail and a later resume follow it), and the
  240 s inbox cap. `Prototypes/opencode_live_smoke.py` passes with a local
  Qwen3 14B (4-bit) served by `mlx_lm.server`: status, the adopted `ses_…` ID, a `chauffeur_discover` call and a bash command.
- **Tool names:** OpenCode shows MCP tools as `<server>_<tool>`, so Chauffeur lists its tools to OpenCode sessions without the
  `chauffeur_` prefix, and OpenCode shows the names the skills use.
- **Conversation switches:** OpenCode's server can't see which session the TUI shows, so the plugin follows the root session that
  last turned busy. `/new`, `/fork` and a session picked in `/sessions` move the Chauffeur session once the user prompts there.
- **Known limits:** any other root session that turns busy in the same OpenCode server (another attached client, a plugin that
  creates root sessions) takes the Chauffeur session over too. OpenCode reads skills from both `~/.claude/skills` and
  `~/.agents/skills`, so managed skills can appear twice there.


## Kimi Code

Kimi Code uses the `kimi` executable and shares `~/.kimi-code` across teams by
default. A team configuration folder or preset override selects another home
with `KIMI_CODE_HOME`; it does not require another executable. The integration
targets the current TypeScript CLI (2.x), not the older Python `kimi-cli`.

Chauffeur registers a `chauffeur` plugin in the selected home's
`plugins/installed.json`, preserving other registrations. Its hooks are active
only with a Chauffeur launch token. Its MCP helper exposes no tools in ordinary
Kimi launches; coordinated launches forward requests to the launching runtime
using credentials held only in the process environment. An existing disabled or
conflicting plugin is preserved and reported as a launch error.

Kimi's `--prompt` runs noninteractively. Chauffeur instead opens the interactive
terminal and waits for its empty composer before submitting an initial task.
Workspace trust must be answered in the terminal. If input is not ready within
60 seconds, the terminal remains open and shows an attention error; the initial
task remains in the session record. `--auto` is the full auto-approval option;
`--yolo` still asks for some actions.

Only `UserPromptSubmit` injects inbox reminders. Tool hooks report activity and
`Stop` reports completion without blocking: Kimi skips subsequent Stop hooks
after a hook continuation. Worker results wake idle coordinators through
Chauffeur's existing composer checks. Other peer messages remain available via
`chauffeur_inbox` and are announced at the next prompt.

Setup runs `kimi login`. Kimi has no authentication-status command, so setup
reports locally stored login credentials or configured provider API keys, with
an explicit note that account access and quota were not tested. New homes can
copy instructions and reusable skills/agents; provider configuration and
credentials are not copied. Model suggestions come from `kimi provider list
--json` for the selected home. Kimi also discovers Chauffeur's shared
`~/.agents/skills` installation.

Native checks used isolated temporary homes and a loopback mock model/MCP
server. Real-account OAuth, paid model execution, and a real-model multi-agent
workflow were not exercised. See the [Kimi CLI reference](https://www.kimi.com/code/docs/en/kimi-code-cli/reference/kimi-command)
and [hook contract](https://www.kimi.com/code/docs/en/kimi-code-cli/customization/hooks.html).

Validation for this integration: all Kimi tests and 38 plugin tests passed;
macOS and iOS Simulator builds passed with signing disabled. The final full
Swift run passed 558 of 559 tests: `ProgressRegistrationTests.bundledScriptRegistersAndUpdatesWithoutCoordinationMCP`
timed out, then all three `ProgressRegistrationTests` passed in isolation.
Earlier full runs also saw intermittent failures in
`RemoteAccessServiceTests.pairingExpiresAfterItsTimeoutOrWhenCancelled` and
`RemoteEndToEndTests.protocolMismatchIsReported`; both passed isolated reruns.

## Pi

Pi 0.87.1 was inspected on 2026-09-27. Coordination requires Pi 0.87.0 or newer
for the `agent_before_settle` lifecycle boundary. Chauffeur discovers `pi`, seeds a Pi
preset, and selects each team's agent directory with `PI_CODING_AGENT_DIR`
(default `~/.pi/agent`). Setup opens interactive Pi; enter `/login` to connect a
provider. The status check recognizes local `auth.json` credential records;
it does not resolve credential commands or verify account access, expiry, or
quota. New profiles can copy instructions, skills, prompts and themes, but not
credentials, provider settings, extensions or session history.

Coordinated launches load the bundled extension with `--extension`; the user's
Pi settings and extension registry are not changed. The extension exposes
Chauffeur tools directly through the authenticated loopback MCP endpoint,
reports native session IDs and lifecycle status, adds inbox hints after tools,
allows one inbox continuation, and waits for worker results when appropriate.
Nested Pi processes cannot take ownership of the parent Chauffeur session.
Session switches and forks update the native identity. New launches use an
explicit session UUID; resume selects that recorded UUID.

Pi tools already run without approval prompts. The auto-approve control maps
to `--approve`, which trusts project-local resources for that invocation;
the caption describes that distinction. Additional folders are supplied as
working-directory context because Pi has no filesystem directory-grant flag.
Model suggestions come from `--list-models`; reasoning maps to `--thinking`.
Follow-up input is limited to the recognized empty standard editor and footer;
custom editors, multiline drafts and dialogs fail the readiness check.

Validation used temporary profiles and local mock services. The installed Pi
successfully loaded the extension, exposed and executed a Chauffeur tool,
reported startup/running/completion, and resumed with saved tool history. An
isolated interactive terminal confirmed the standard composer layout. Node
fixtures exercise lifecycle, inbox continuation, waiting, cancellation,
request timeouts and nested-process handling. Swift fixtures cover profile
isolation, launch arguments, discovery, authentication and migration. Real
provider OAuth and paid-model coordination were not exercised.

## Antigravity CLI

Antigravity CLI 1.5.15 was inspected on 2026-11-23. It is Google's terminal
agent (`agy`), the successor to Gemini CLI, installed with
`curl -fsSL https://antigravity.google/cli/install.sh | bash` into
`~/.local/bin/agy`; it updates itself. The Antigravity desktop app and IDE are
separate products. The IDE also installs an `agy` editor launcher, which
identification rejects: Chauffeur requires a bare semver `--version` and the
CLI's flag usage (`Usage of agy:`, `--prompt-interactive`, `--conversation`).
Setup and new presets look for `agy`.

The CLI has one profile: settings, conversations and skills live in
`~/.gemini/antigravity-cli` and plugins in `~/.gemini/config/plugins`, and no
variable selects another folder. A team that names a different folder fails to
launch with an explanation, and setup copies nothing. Setup opens interactive
`agy`, which shows Google sign-in when no account is signed in. The status
check runs `agy models`, which lists models only when signed in (or with a
Gemini API key or ADC) and does not run a model. Model suggestions come from the
same list; reasoning maps to `--effort`.

`--settings` rejects `hooks` and `mcpServers`, so coordinated launches write a
shared `chauffeur` plugin (`plugin.json`, `hooks.json`, `mcp_config.json`) into
`~/.gemini/config/plugins/chauffeur`. A directly written plugin loads without
`agy plugin install`. Its hooks act only when the launch sets
`CHAUFFEUR_ANTIGRAVITY_TOKEN` and otherwise print `{}`. Its MCP server is
`chauffeurctl antigravity-mcp`, a stdio bridge that lists no tools outside a
coordinated launch and otherwise forwards to the launching runtime. Hooks and
stdio MCP servers inherit the launch environment. The plugin holds the helper
path and environment references, never a session ID or token. A different
plugin named `chauffeur` is preserved and reported as a launch error. So is a
Chauffeur plugin disabled with `agy plugin disable chauffeur`, which the CLI
records in `~/.gemini/config/config.json`. Outside Chauffeur, plain `agy` shows
the server connected with no tools and the hooks listed under `/hooks`.

Each coordinated launch also passes a `--settings` file the CLI never saves.
It allows `mcp(chauffeur_chauffeur/*)`, so Chauffeur's tools run without
approval prompts in every agent mode. The layer merges with saved rules: a saved
`deny` for the same tools still wins. Plugin servers are namespaced
`<plugin>_<server>`, and Chauffeur's tools are eager, so the model sees them as
`mcp_chauffeur_chauffeur_<tool>` without first looking them up. Their
timeout is 360 s; the CLI's default is 180 s. A session that runs with
`--dangerously-skip-permissions`, as delegated workers do, also lists its
checkout in `trustedWorkspaces`, because that flag does not skip the workspace
trust prompt. Other sessions answer trust in the terminal. The initial task is
passed as `--prompt-interactive=<task>`, which the CLI submits once trust is
answered, and the attached form keeps a leading dash. Resume uses
`--conversation=<uuid>`. Extra folders use `--add-dir`.

There is no prompt-submit or notification hook:

- `PreInvocation` runs before every model call. The first call of a turn
  (`invocationNum` 0) stands in for prompt submission, and later calls stand in
  for tool results. Both report Running and add any inbox reminder as an
  ephemeral step.
- `PostToolUse` reports Running.
- `Stop` reports Turn finished. With new mail it continues once with a
  `{"decision":"continue"}` reason instead. `continuationActive` stayed `false`
  on the repeated `Stop`, so the ledger's per-turn Stop limit prevents a loop.
  `fullyIdle: false` marks background work.
- `SessionStart` has no source. It fires on the first message of each new
  conversation (launch, `/clear`, `/new`) and not on `--conversation` resume,
  so every `SessionStart` moves the session to its conversation.
- Subagents run as their own conversations and fire the same hooks, with an
  empty `lastUserInput`. Main-conversation events always carry the user's
  message, including after `/clear` and when a subagent's report resumes the
  parent. `chauffeurctl` ignores events with an empty `lastUserInput`, so
  subagents change neither the status nor the conversation. While a subagent
  runs, the parent's `Stop` reports `fullyIdle: false`, and the session waits
  on background work until the parent's next turn.

Esc does not fire `Stop`, so an interrupted turn stays Running until the next
event. Permission dialogs fire no hook, so approval prompts are not reported as
Needs attention. Idle coordinators are woken by a typed prompt. Follow-ups
require the recognized composer: a `>` line between two rules with
`? for shortcuts` below. A mode hint such as `Auto mode: … (shift+tab to
cycle)` counts as empty while the cursor sits at its start. The footer reads
`esc to cancel` while busy, and dialogs move the cursor out of the box.
A nested `agy` that the agent itself runs inside a coordinated session would
report as that session; this was not exercised. Inherited `ANTIGRAVITY_*`
variables are removed from launches. Chauffeur's skills are installed in
`~/.gemini/antigravity-cli/skills`, which the CLI lists once as slash commands.
The team settings show the single profile instead of a folder picker.

`Prototypes/antigravity_live_smoke.py` runs two coordinated sessions through a
throwaway runtime with the real HOME and signed-in account, using
`gemini-3.8-flash-low`. It checks trust, the initial task, the discover tool and
a shell command, Running → Turn finished, and the adopted conversation UUID.
It then delegates to a worker in a new worktree. The worker starts without a
trust prompt, runs and reports, and the result wakes the idle coordinator
through a typed prompt; the coordinator then reads the result. It also checks a
prompt-time reminder for mail from the second session, and resume. The reminder
came from a neutral prompt and the model read its inbox.
The script removes the plugin (unless it existed before) and the trust entries
it created. Stop continuation with live mail was checked only with fixtures and
an earlier hook probe.
