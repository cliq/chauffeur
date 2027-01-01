# Mobile remote control

- Date: 2026-09-17
- Status: POC in progress. Requirements: [mobile POC PRD](mobile-poc-prd.md).
  Technical decisions: [M1 transport and terminal](decisions/M1-mobile-transport-and-terminal.md).

## 1. What it is

The Chauffeur iPhone app (`ChauffeurMobile`) is a remote client of the Mac's
background runtime. It browses active sessions across projects, attaches to
their real terminals, and launches new agent or shell sessions. The Mac stays
the execution host and source of truth: repositories, worktrees, CLI
installations, credentials, and processes all remain on the Mac. The phone
never runs a CLI or holds a checkout of its own.

The phone and Mac must be on the same local network. There is no internet
connectivity, relay, or cloud account. The phone can pair with several Macs and
connects to one at a time.

This is a proof of concept, not a finished feature. Final visual design, an
optimized iPad layout, App Store distribution, project/preset editing,
worktree deletion, session-history management, split panes, file browsing,
notifications, and simultaneous terminal writers are all explicitly deferred;
see the PRD's [deferred scope](mobile-poc-prd.md#8-explicitly-deferred) for the
complete list.

The iOS app in this tree is wired to the real remote client: pairing, the
session list, launches and terminals go through `ChauffeurRemoteClient` over the
TLS connection described below, and the terminal surface is the SwiftTerm
adapter (`--fake-terminal` swaps in the fake engine for previews and tests).
What has and has not been verified is recorded in
[mobile-validation.md](mobile-validation.md); physical-iPhone checks are still
open, so where this doc describes device behaviour it is the intended contract,
not an observed result.

## 2. Building

Regenerate the Xcode project after pulling changes, since `project.yml` defines
the `ChauffeurMobile` target and scheme:

```sh
xcodegen generate
```

`ChauffeurMobile` is an iOS application target with a deployment target of
**iOS 18.0** (the only simulators installed for this project are iOS 18.6 and
26.x, so an earlier minimum would be untestable). Build for the simulator with:

```sh
xcodebuild -scheme ChauffeurMobile -destination 'platform=iOS Simulator,name=iPhone 16,OS=18.6' build
```

A physical-device build additionally needs a `DEVELOPMENT_TEAM` in
`Configuration/LocalSigning.xcconfig` (copy it from
`Configuration/LocalSigning.xcconfig.example` if you haven't already; see
[building and verifying](building.md#signing)). The app's bundle identifier is
`dev.cliq.chauffeur.mobile`, with the existing `.debug` suffix appended in
Debug builds, so Debug and Release installs pair separately even on the same
phone.

Debug and Release stay paired with their matching Mac runtime: the Debug phone
app talks to the `Chauffeur Debug` runtime on port 51848, and the Release phone
app talks to the Release runtime on port 51847 (see
[Debug and Release side by side](building.md#debug-and-release-side-by-side)).
Pairing a Debug phone build with a Release Mac, or vice versa, will not work.

## 3. Enabling remote access and pairing

Remote access is off by default and lives in the Mac's background runtime, not
the desktop app, so it stays available after quitting every project window.
Turn it on from **Settings → Remote Access** on the Mac:

- **Allow remote access** toggle starts the listener.
- Once listening, the section shows the addresses and port it's listening on,
  and a **Key fingerprint** (the first 8 bytes of SHA-256 of the access key, in
  hex) that you can use to confirm you're pairing with the Mac you expect.
- **Pair iPhone…** starts a pairing window and shows a code as
  `XXXX-XXXX-XX` (10 characters, Crockford base32) with a live countdown. The
  code, and the pairing listener that uses it, expire after **120 seconds** or
  one successful pairing, whichever comes first.
- **Reset Remote Access…** rotates the access key and removes every paired
  device; every iPhone has to pair again afterward.
- Each paired device is listed with **Revoke**, which removes that one device
  and disconnects it without affecting others.
- The port can only be changed while remote access is off, using the port
  field and **Apply**.

On the phone, enter the Mac's address — either its IPv4 address or its
`name.local` hostname — and port, then enter the pairing code shown on the Mac
(`ConnectView`/`PairingSheet` format and validate it as `XXXX-XXXX-XX`).
Automatic discovery (Bonjour) is not used in the POC; address and port entry
are manual.

Paired Macs are listed on the connect screen. Tap one to connect to it; the
phone closes the previous Mac's connection and terminal tabs first, and
remembers the choice for the next launch. **Pair Another Mac…** adds one more;
pairing a Mac that is already listed replaces its entry. Swipe a Mac to forget
it on the phone; the Mac keeps its device record until you revoke it there.

What each side stores:

- The Mac keeps `<data root>/runtime/remote-access.json`, mode 0600 inside the
  0700 `runtime/` directory. It holds the raw pre-shared access key and, per
  device, a SHA-256 hash of that device's bearer token — never the token
  itself.
- The phone keeps each paired Mac's device ID, device token, and access key in
  one Keychain item, under a bundle-suffixed service name so Debug and Release
  builds don't share credentials. A Mac saved by an earlier single-Mac build is
  read from its old item and moved on the next save. Pending launches are
  tracked per Mac.

**Revoke** removes one device's record, closes its live connections, and
detaches its terminals, without affecting the access key or other devices.
**Reset** instead rotates the shared access key itself, which invalidates
every device at once and requires re-pairing all of them.

## 4. Using it

**Sessions** lists live sessions grouped by project, across every project —
including ones without an open desktop window. Selecting a session opens its
terminal.

**Session links**: the iPhone app answers to the same session deep link the Mac
exports to every session as `CHAUFFEUR_SESSION_URL`
(`chauffeur://session/<project-id>/<session-id>`; `chauffeur-debug://` for
Debug builds), so another app on the phone (such as Claude Monitor) can open a
session's terminal directly. A link that arrives before the phone is connected
waits while the app connects to the selected Mac and then opens the session,
refreshing the list once if the session just launched. Links are only resolved
against the selected Mac; if it doesn't report that session, the sessions list
shows "That session is no longer available on \<Mac\>". A Debug phone build only
accepts `chauffeur-debug://` links and a Release build only `chauffeur://`, so
the link must come from a Mac running the same kind of build.

**Take Control**: only one client — desktop or phone — controls a session's
terminal input and size at a time. Taking control is an explicit, visible
handoff in both directions: the side that loses control sees a "Terminal is
attached on \<device\>" banner with a **Take control** action, and it never
reclaims control automatically after a deliberate transfer. The controlling
client owns the terminal's size.

The terminal screen shows only the session you opened from the list; return to
the list to switch sessions. Opening an existing session does not start a new
process — it just attaches to what's already running. **Close** in the
terminal's menu detaches the phone's view and returns to the list; it does not
stop the underlying process.

**Sending a screenshot or file**: the paperclip on the terminal's key bar
offers **Photo Library** and **Files**. The phone sends the item to the Mac in
1 MB chunks, then pastes the path it was saved at into the terminal, followed by
a space. Hand it to an agent with a prompt such as "look at this screenshot".
Screenshots keep their PNG format; HEIC and other photo formats are converted to
JPEG. Files go to `chauffeur-uploads/<id>/<name>` in the Mac user's temporary
folder, readable only by that user, with names cleaned so the path needs no
quoting. Files are limited to 100 MB and are deleted after a week. The paperclip
appears only when the Mac supports uploads (`upload.v1`).

**Launching from a ticket**: pasting a ticket link (Jira, Linear, GitHub,
GitLab, or any link with a `KEY-123` segment) into the launch form's title sets
the title to the ticket key, names the new branch with the repository's
template, and puts the link in an empty initial task. Pasting a link into the
branch field only renames the branch, and a bare key such as `MBL-8593` in the
title only changes the suggested branch. The Mac resolves the ticket, so the
template and the link-in-task toggle come from **Repository Settings → Tickets**
on the Mac. Macs without `ticket.resolve.v1` leave both fields as typed.

**Reading documents**: markdown and other text files an agent mentions can be
read on the phone without leaving the app. Tap a file path in the terminal — a
bare path, or Claude Code's `file://` link — and choose **Open Document** (or
**Copy Path**). **More → Documents** lists the files mentioned in the session's
recent terminal output plus markdown files git reports as changed or untracked
(existing files only, up to 100). The reader renders markdown (raw HTML is
disabled); relative links to other documents open another reader, `http(s)`
links open Safari, and `#heading` links scroll. The **Rendered/Source** toggle
switches to selectable monospaced text with Find; non-markdown files open in
Source only. While the reader is visible it checks for changes every 2 seconds
and updates in place, keeping the scroll position. The Mac resolves `~` and
relative paths against the session's launch working directory, so a relative
path after the agent has `cd`'d elsewhere may not be found; the error shows the
resolved path. Files over 2 MiB, directories, binaries and non-UTF-8 files show
an error. The feature uses the `documents.v1` capability (operations
`listSessionDocuments` and `readDocument`); with an older Mac the phone shows
"Update Chauffeur on your Mac" and never sends the request.

**Previewing images**: PNG, JPEG, GIF (first frame), WebP, HEIC/HEIF, TIFF and
BMP paths open in an image preview instead of the reader, from the same terminal
taps and from **More → Documents**, which also lists images the session's output
mentions (changed images from git are left out so asset-heavy diffs don't crowd
the list). Pinch or double-tap to zoom; the bottom bar shows the pixel size and
file size; **More** offers Share (the original file), Copy Image and Copy Path.
Like the reader, the preview checks for changes every 2 seconds and swaps in the
new image. Images up to 50 MiB are sent in 1 MiB chunks (`readDocumentChunk`,
capability `documents.chunks.v1`); a file rewritten mid-download restarts the
download, and the phone decodes at most 4096 pixels on the long side. SVG is text
and opens in the reader's Source view.

**Reviewing changes**: **More → Changes** in a session's terminal opens the
checkout the session runs in, as the Mac's Changes view does: uncommitted
changes, everything since the base branch, and the commits, each marked as
pushed or not pushed when the repository has remote branches. A commit shows its message and changed files; tapping a file
shows its diff with long lines wrapped, and the arrows below go through the
other files. A changed submodule has a section of its own with the commits it
gained, which open too, and the files changed inside it. The view is read-only.
While a screen is visible it checks for changes every 4 seconds, and the Mac
answers in full only when something changed. The item appears for sessions in a
repository checkout when the Mac supports `worktree.changes.v1` (operation
`readWorktreeChanges`). The phone lists up to 1,000 commits already in the base
branch, and what would not fit one 4 MiB frame is shortened and says so.

**Plugin views**: a JSON file in the Mac's `plugins` folder (`~/Library/Application
Support/Chauffeur/plugins/`, `Chauffeur Debug` for Debug builds) can give the
sessions of chosen repositories extra views, such as the screen of a device the
Mac captures. Each view appears in the terminal's **More** menu. The phone names
the view and the Mac fetches its URL, so URLs never reach the phone and the
phone cannot ask the Mac to fetch anything else. Only `image` views exist so
far: the phone shows the latest image with **Refresh**, and **Auto-refresh** (off
by default, remembered per view) fetches again every `refreshSeconds`. Images
are limited to 2.5 MiB, and the Mac re-reads the folder on every request, so
edits apply at once. A file that does not parse is skipped and logged. Example:

```json
{
  "id": "ps5",
  "title": "PS5",
  "repositories": ["~/Documents/Projetos/Personal/ps5/ps5-mcp"],
  "views": [
    {
      "id": "screen",
      "title": "PS5 Screen",
      "kind": "image",
      "url": "http://127.0.0.1:8090/snapshot.jpg",
      "refreshSeconds": 3,
      "hint": "Start the stream server: PS5MCP_STREAM_PORT=8090 on the MCP server, or `uv run ps5mcp stream`."
    }
  ]
}
```

`repositories` lists main checkouts; sessions in their worktrees match too, and
leaving it out offers the plugin to every session. `hint` is added to fetch
errors. Capability `plugins.v1` (operations `listSessionPlugins` and
`fetchPluginImage`).

**Network sharing**: **Settings → Network Sharing → Share Network with Agents**
lets agents on the Mac make HTTP requests through the phone, on whatever network
the phone is on, with the `chauffeur_phone_http` tool. It is off by default and
turns itself off after 1 or 4 hours, or when the app quits. **Addresses** limits
requests to private and link-local addresses (`.local` names, and names that
resolve only to such addresses) or allows any address. Only a session whose
terminal the phone controls can use it: screens pushed over the terminal keep
that, while switching sessions, **Close**, or the Mac taking control end it.
Going to the background (or locking the screen) ends it once the background time
iOS grants runs out, about 30 seconds. While agents' requests keep arriving, the
phone keeps its screen from auto-locking, until 3 minutes after the last one.
The terminal shows an orange antenna while its agent can
use the phone's network; tap it, or **Recent Requests** in Settings, for the
last 50 requests. The tool fails at once, saying why, when no phone qualifies;
the phone checks the address again on every redirect. Responses are capped at
2.5 MiB. The agent gets a UTF-8 body of up to 32 KiB (its `maxBytes`) inline,
and a larger or binary body as a file in the Mac user's temporary folder, named
after the URL and deleted after a day. The Mac keeps the cookies that responses
set, per session and in memory only. It sends them with that session's later
requests to the same site, so a device's login survives between calls. An
explicit `Cookie` header replaces them for one request, and `resetCookies`
clears them. With a full-tunnel VPN, the phone's network must still be
reachable (for a Tailscale exit node, turn on *Allow LAN access*). Capability
`device.http.v1`: the Mac sends `deviceHTTPRequest` events only to phones that
list it, and the phone answers with `answerDeviceRequest` and reports its
setting with `setNetworkSharing`.

On disconnect (Wi-Fi loss, backgrounding, or the Mac becoming unreachable),
terminal input is disabled and the screen shows the last known state as not
live. Reconnecting reattaches to the same process and refreshes the current
screen; the app never queues keystrokes while offline or replays them on
reconnect. The sessions list shows a stale-data banner ("Disconnected · Last
known list, not live", with a "Stale since \<time\>" caption) whenever the
shown inventory might no longer be current, and a **Disconnect**/**Reconnect**
action to recover.

## 5. Recovery and troubleshooting

- **Mac asleep or unreachable**: the phone shows an unavailable/disconnected
  state rather than a stale live view; reconnect once the Mac is awake and
  reachable. Wake-on-LAN is out of scope, so the Mac must already be awake.
- **Runtime restart**: pairing survives a runtime restart because
  `remote-access.json` is persisted on disk. `RemoteOperationHandlers` also
  reconciles any launch or worktree-creation operation left mid-flight by the
  previous process on the next status check or retry, resolving it to
  completed, worktree-ready, or a retryable "interrupted" failure rather than
  duplicating work.
- **Protocol mismatch**: the phone and Mac exchange a `protocolVersion` in the
  connection handshake and framing header; a mismatch means the two builds
  disagree on the wire format and both apps need to be updated to matching
  versions.
- **Revoked device**: a revoked or unknown device's token hash no longer
  matches the Mac's device list, so the connection is closed before it can
  list, launch, or attach to anything.
- **Wrong pairing code**: the pairing listener's TLS pre-shared key is derived
  from the code itself, so a wrong code fails the TLS handshake rather than
  producing an application-level error; the pairing listener also stops after
  5 failed handshakes.
- **Key fingerprint check**: compare the fingerprint shown in **Settings →
  Remote Access** on the Mac against what you expect before trusting a pairing
  or an existing connection — it's a stable, safe-to-share identifier for the
  Mac's access key.
- For anything not explained by the state shown on screen, see
  [service recovery](service-recovery.md) for background-runtime recovery
  behavior in general, and [diagnostics](diagnostics.md) for exporting a
  redacted report (protocol version, runtime state, recent error codes) from
  either the desktop app or `chauffeurctl diagnostics`.

## 6. Security notes

The connection is TLS with a pre-shared key (PSK), carried by Apple's
Network.framework on both sides (`NWListener` on the runtime, `NWConnection`
on iOS); this negotiates TLS 1.2 with `TLS_PSK_WITH_AES_128_GCM_SHA256`
(TLS 1.3 PSK isn't supported by this API). This suite has **no forward
secrecy** — a leaked access key exposes any recorded sessions — which is
accepted for a personal-LAN POC. See
[M1 — transport](decisions/M1-mobile-transport-and-terminal.md#transport) for
the full rationale and the certificate-based fallback if PSK negotiation ever
fails on a supported OS.

Remote access never exposes the local Unix-socket IPC interface or an
unauthenticated shell to the network. It's a separate, authenticated listener
with an explicit operation allowlist (inventory, worktree preview, launch,
operation status, terminal attach/resize/detach, session document list,
read and chunked read, checkout changes, plugin views, network sharing); remote clients cannot dispatch arbitrary local IPC methods.

**Document reads are not path-contained.** `readDocument` (capability
`documents.v1`) reads any regular file the Mac user can read, not only files
inside a project. This is intentional: a paired device already has
shell-equivalent access, because it can launch shell sessions. Reads are
limited to regular files (opened without blocking), at most 2 MiB, valid UTF-8,
and small enough that the encoded result fits the 4 MiB frame. `readDocumentChunk`
(capability `documents.chunks.v1`) has the same reach for any regular file up to
50 MiB, in 1 MiB pieces, without the UTF-8 requirement. Treat pairing a
phone as granting read access to everything your Mac account can read.

**Network sharing turns the phone into a proxy for agents.** While it is on, an
agent in a session the phone controls can reach whatever the phone can reach on
its current network, including routers and other devices without their own
authentication, and with **Any Address** the internet. The phone enforces the
address scope itself, before sending and on every redirect, and keeps no
cookies, cache or stored credentials for these requests. The Mac keeps each
session's cookies in memory and sends them with its later requests. `allowInsecureTLS`
skips certificate checks only for private addresses. The iPhone app allows
plain `http://` everywhere (`NSAllowsArbitraryLoads`), which App Store review
would question.

The main listener rate-limits connections: 8 concurrent connections, 5 failed
`hello` attempts per source address per minute, and a 10-second handshake
deadline. The separate pairing listener stops after 5 failed handshakes and
closes after 120 seconds or one successful pairing.

## 7. Terminal engines

The desktop renders with **Ghostty** (`ChauffeurTerminalGhostty`, libghostty from the pinned
[libghostty-spm](https://github.com/Lakr233/libghostty-spm) xcframework with host-managed I/O);
the iOS client renders with **SwiftTerm** 1.20.0 (`ChauffeurTerminalSwiftTerm`). All
session/launch/transport logic talks to either only through `TerminalEngineAdapter`
(`Sources/ChauffeurTerminalInterface/TerminalEngineAdapter.swift`), an engine-neutral,
`@MainActor` contract: feed ordered output bytes (or replay saved history), reset for a fresh
attachment, focus, dispose, configure appearance, report generated input bytes and cell size,
encode semantic key actions (`TerminalKeyAction`) for the engine's live modes, read screen text,
and search. Engine types never leave their module: nothing else may `import GhosttyKit` or
`import SwiftTerm`.

Ghostty encodes keys and pastes itself from its live modes. SwiftTerm's key-sending API is
internal, so its adapter encodes with `TerminalKeyEncoder` from the reported
`applicationCursor`/`bracketedPasteMode` state.

`TerminalCapabilities` (`Sources/ChauffeurTerminalInterface/TerminalCapabilities.swift`)
is an `OptionSet` describing optional features (selection, clipboard copy,
links, bell, mouse reporting, title, bracketed paste, scrollback, search).
`.required` lists what every production adapter must provide; the app can gate
functionality on a capability without knowing which engine is active.
`TerminalAdapterConformance.check(_:)` is a runtime diagnostic that flags an
adapter missing required capabilities or one whose `makeView()` doesn't return
a stable view instance.

`FakeTerminalEngineAdapter` (`Sources/ChauffeurTerminalTesting`) implements the
same contract with no rendering engine at all, so session/connection logic can
compile and run in tests, and the iOS app can run UI-only builds (via a
`--fake-terminal` launch argument), without SwiftTerm.

Each adapter's header comment lists its manual checks
([`GhosttyTerminalAdapter`](../Sources/ChauffeurTerminalGhostty/GhosttyTerminalAdapter.swift),
[`SwiftTermAdapter`](../Sources/ChauffeurTerminalSwiftTerm/SwiftTermAdapter.swift)). See
[M1 — terminal engine](decisions/M1-mobile-transport-and-terminal.md#terminal-engine) and the
[Ghostty migration plan](ghostty-migration-plan.md) for the decisions behind them.
