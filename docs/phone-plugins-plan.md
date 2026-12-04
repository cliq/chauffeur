# Chauffeur — Phone plugins

Status: implemented 2026-12-04. User-facing behaviour is in
[mobile-remote.md](mobile-remote.md#4-using-it). Where the implementation differs from this plan, see
[Deviations](#deviations-from-the-plan) at the end.

Two project-specific things should work from the iPhone while away from the Mac:

1. **See a screen the Mac produces**, such as the PS5 picture that ps5-mcp captures.
2. **Let an agent make HTTP requests through the iPhone** into the network the phone is on.

These run in opposite directions over the existing connection. The first is a new phone→Mac request. The second needs the Mac to ask the phone something and wait for the answer, which the protocol cannot do today.

## Decisions from the interview

| Topic | Decision |
| --- | --- |
| What a plugin is | A JSON file on the Mac that points generic building blocks in the app at a project's resources. No plugin code in the iPhone app, and no project names in Chauffeur's source. |
| Where plugin files live | `<data root>/plugins/*.json` on the host (`AppBuild.applicationSupport`: `~/Library/Application Support/Chauffeur/plugins/` on macOS, `Chauffeur Debug` for Debug; `$XDG_DATA_HOME/chauffeur/plugins/` on Linux), never in a repository, so a cloned repo cannot make the phone fetch anything. |
| What the phone may fetch | Only views a plugin file names, by `pluginID`/`viewID`. URLs never leave the Mac, as with the progress panel. |
| Live video | Not now. The phone reaches the Mac over a VPN, so v1 shows a still screenshot with Refresh and an optional auto-refresh every few seconds. Pushed streaming is deferred. |
| Which sessions can use the phone's network | Only a session whose terminal this phone currently controls: it took control, and the Mac or another device has not taken it back. Screens pushed over the terminal (Documents, plugin views) keep control. Going to the background, switching to another session, or **Close** give it up. |
| "Any request" | HTTP and HTTPS, any method, to any address once the phone allows it. Raw TCP/UDP is out of scope. |
| Which addresses | Private addresses by default. A phone setting lifts that to any address, because any request through the phone should be possible. |

## Current state

- The phone sends requests (`RemoteOperation`) and gets responses. The Mac pushes one-way events (`RemoteEvent`). Both decoders throw on a `kind` they do not know, so the Mac sends a new event only to a client that listed the capability in `HelloRequest.capabilities`.
- A frame carries at most 4 MiB (`RemoteFraming.maxPayloadBytes`). `Data` fields are base64 in JSON, so one response holds about 3 MiB of bytes.
- `RemoteClientConnection.attachments[sessionID]` is set while the phone holds a session's terminal, and holding it means controlling it: `TmuxHost.attach` throws `terminal_busy` unless the client takes control. When the Mac takes control back, the attachment ends with `AttachmentEndReason.controlLost`. The phone detaches in `MobileAppModel.handleBackground`, `selectTab` and `closeTab`, and keeps the attachment while a screen is pushed over the terminal. `RemoteAccessService.canAskAboutWorktreeRemoval(sessionID:)` already finds "the phone showing this session" this way.
- Agents call Chauffeur through the runtime's MCP server: `MCPTools.definitions` in `ChauffeurCore` and `RuntimeCoordinator.callTool`, with the caller's session known from its token. `chauffeur_await_message` shows a tool call may block for a bounded time.
- `RuntimeCoordinator.inboxWait` limits blocking calls to the provider's `maxInboxWaitSeconds` (240 s for one provider), because some MCP transports drop long calls.
- A session's repository comes from `worktreeID` → `Worktree.repositoryPath`. A session without a worktree has only its launch `workingDirectory`.
- `MCPTools.validate` accepts only `string`, `boolean`, `integer` and string arrays, so the new tool's arguments use only those types.
- The iPhone's session **More** menu (`SessionTerminalView`) already has Progress and Documents. `ImagePreviewView` already does zoom, pixel size, Share and Copy Image.
- `project.yml` gives the iPhone app `NSLocalNetworkUsageDescription` but no App Transport Security keys.

## Phase 1 — Plugin views (PS5 screenshot)

### Plugin file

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

- `repositories`: a session matches when its worktree's `repositoryPath` is one of these paths, so sessions in that repository's worktrees match too. A session without a worktree matches when its working directory is at or under one of them. If this field is left out, the plugin applies to every session.
- `kind`: only `image` in v1. The field leaves room for `web` (HTML panel) and later kinds.
- `url`: `http` or `https`, on any host the Mac can reach. The user writes this file, so the Mac does not restrict hosts.
- `refreshSeconds`: auto-refresh interval when the phone has auto-refresh on; a minimum of 1 is enforced.
- `hint`: shown with fetch errors.
- The runtime reads the folder on each `listSessionPlugins` call, so edits apply without a restart. A file that does not parse is skipped and logged; it does not hide the others.

### Protocol (capability `plugins.v1`)

- `listSessionPlugins(sessionID)` → `[PluginViewSummary]` (`pluginID`, `viewID`, `title`, `kind`, `refreshSeconds`).
- `fetchPluginImage(sessionID, pluginID, viewID)` → `PluginImage` (`data`, `contentType`, `fetchedAt`).
  - The Mac checks that the view matches the session, then fetches its URL with an ephemeral `URLSession`: 5 s timeout, no cookies, at most 2.5 MiB, and only `image/*` content.
  - Errors return the URL, the underlying message and the `hint`.
- The fetch code lives in `ChauffeurRuntimeKit` with Foundation only, so it builds on Linux.

### iPhone

- **More menu:** lists each matching view under Documents. The phone calls `listSessionPlugins` when the menu opens, so an older Mac (no `plugins.v1`) shows nothing.
- **`PluginImageView`:**
  - Reuses `ImagePreviewView`'s zoom, Share and Copy Image.
  - Bottom bar: "Updated 4 s ago" and the pixel size.
  - Toolbar: **Refresh** and an **Auto-refresh** toggle, which is off by default to save VPN bandwidth.
  - Requests stop while the view is off screen or the app is in the background, like the document reader's polling.
- On error, the last image stays with "Last image · <error>", like the progress view.

### ps5-mcp side

- The stream server must be running. Set `PS5MCP_STREAM_PORT=8090` in the ps5 MCP server's environment, or run `uv run ps5mcp stream` (it binds 127.0.0.1, which is what we want).
- Optional, in the ps5-mcp repo: `/snapshot.jpg?width=960` so a VPN refresh moves about 100 KB instead of a full 1080p frame.

## Phase 2 — Phone network bridge

### Agent tool `chauffeur_phone_http`

| Argument | Type | Notes |
| --- | --- | --- |
| `url` | string, required | `http` or `https` |
| `method` | string | Default `GET` |
| `headers` | string array | `"Name: value"` |
| `body` | string | UTF-8 body |
| `bodyBase64` | string | Binary body; exclusive with `body` |
| `timeoutSeconds` | integer 1–60 | Default 15 |
| `allowInsecureTLS` | boolean | Accept self-signed certificates (routers, NAS); honoured only for private addresses |
| `maxBytes` | integer 1–262144 | Largest text body returned inline; default 32768 |

- **Result:** `status`, `headers`, `url` (after redirects), `contentType`, `byteCount`.
  - A UTF-8 body up to `maxBytes` comes back inline as `body`, so large pages don't flood the agent's context.
  - Any larger or binary body is written to a file on the host, readable only by that user, like uploads (`RemoteUploadStore`). The result gives `bodyPath`, and the agent reads or inspects that file.
  - The phone sends at most 2.5 MiB of body. Above that, the result has `truncated: true`.
- **Description:** the tool description tells agents it runs on the user's iPhone, works only while the user has the session open there, and is limited by the phone's settings.
- **Always listed:** the tool is always in the tool list. Without an eligible phone it fails at once with a clear message:
  - no phone holds this session;
  - the phone holds it but sharing is off;
  - the phone's app is too old.

### Runtime (`ChauffeurRuntimeKit`)

- **`PhoneRequestBroker`** (new actor, owned by `RemoteAccessService`):
  1. **Pick the phone.** It is the authenticated connection with `attachments[callerSessionID] != nil`, capability `device.http.v1`, and sharing turned on. If several phones qualify, use the most recently attached one.
  2. **Hold the call.** Store a continuation under a new request ID. Send that connection `RemoteEvent.deviceRequest(DeviceHTTPRequest)`.
  3. **Resume the call** on the matching answer, on timeout (`timeoutSeconds` + 5 s, limited by `inboxWait` for the caller's provider), or with an error if the connection closes or the attachment ends.
  4. **Ignore stray answers.** An answer from a different device, or for an unknown ID, is dropped.
- **Capability `device.http.v1`, with two meanings:**
  - **Mac:** it accepts `setNetworkSharing` and `answerDeviceRequest`.
  - **Phone:** it handles `deviceRequest`.
  - The Mac sends `deviceRequest` only to phones that listed it, and the phone shows the sharing setting only for Macs that listed it.
- **New operations (phone→Mac):**
  - `answerDeviceRequest(DeviceHTTPAnswer)`: the result or an error with a code (`blocked_by_scope`, `sharing_off`, `timeout`, `network`, `too_large`).
  - `setNetworkSharing(NetworkSharingState)`: `enabled`, `scope`. The phone sends it after `hello` and whenever its setting changes. It exists only so the Mac can fail fast with the right message; the phone still enforces its own rules on every request.
- **Logging:** each call is logged as a runtime tool call with host, method, status and duration. Bodies are not logged.

### iPhone

- **Setting per paired Mac:** **Share this iPhone's network with agents**, off by default.
  - **Scope:** *Private addresses* (default) or *Any address*.
  - **Turns itself off** after 1 h, 4 h, or when the app quits.
- **Indicator:** an antenna symbol on the terminal key bar while sharing is on and this terminal is eligible. Tapping it shows the last 50 requests (time, method, host, status, session).
- **Executor:** an ephemeral `URLSession` with no cookies, no cache and no credential storage.
  - The scope is checked before sending and on every redirect (`willPerformHTTPRedirection`), so a private host cannot redirect to a public one under *Private addresses*.
  - **Private** means 10/8, 172.16/12, 192.168/16, 169.254/16, fc00::/7, fe80::/10, `.local` names and single-label names.
  - Other host names are resolved first and must resolve only to private addresses. 100.64/10 (Tailscale) is left out: the Mac already reaches its tailnet.
- **Where the logic lives:** scope checks and request/answer mapping go in `ChauffeurRemoteClient`, which is portable, so `swift test` covers them. The app only wires up settings and UI.
- **`project.yml`:**
  - `NSAllowsLocalNetworking` for plain `http://` on the LAN.
  - `NSAllowsArbitraryLoads` for plain `http://` to public hosts under *Any address*. This is acceptable because the app is not distributed through the App Store; drop it if that changes.
- **VPN routing:** a full-tunnel VPN without local network access may send LAN requests into the tunnel, so the phone's network must still be reachable while the VPN is on (for Tailscale, an exit node needs *Allow LAN access*).
- **Foreground only.** iOS drops the connection soon after the app goes to the background. Pending requests then fail with "The iPhone went offline", and the session stops being eligible until the phone reattaches.

## Testing

- **`ChauffeurRemoteProtocol`:** Codable round trips for the new operations, results and the `deviceRequest` event, and old-client decoding stays untouched.
- **`ChauffeurRuntimeKit`:**
  - Plugin files: parsing, matching by repository and through worktrees, a bad file skipped, and URLs never present in summaries.
  - `fetchPluginImage` against a local test server: size cap, non-image content, timeout.
  - Broker with fake connections: picking the phone, failing fast with each reason, timeout, the connection closing mid-request, the attachment ending (`controlLost`), and an answer from the wrong device.
- **`ChauffeurRemoteClient`:** scope classification (IPv4/IPv6 ranges, `.local`, resolved names), redirect checks, the body cap, base64 vs text.
- **Manual:**
  - On the iPhone over the VPN, open the PS5 view in a ps5-mcp session; check Refresh, auto-refresh and the error hint with the stream server stopped.
  - From a session controlled on the phone, have Claude call `chauffeur_phone_http` against a device on the phone's LAN.
  - The same call fails at once after the Mac takes control back, and fails with `blocked_by_scope` for a public host under *Private addresses*.

## Out of scope

- Pushed live video (a binary stream message type) and MJPEG.
- `web` panel views, and plugin actions such as buttons that POST to an endpoint.
- Raw TCP/UDP through the phone, and running the bridge while the app is in the background.
- Plugin files inside repositories.

## Deviations from the plan

- **Operation name:** `fetchPluginImage` is as planned. The Mac's event is `deviceHTTPRequest` (the plan said `deviceRequest`).
- **Ending a request early:** a pending agent request ends early when the phone's connection closes (`phone_offline`) or the
  call is cancelled, not when the attachment ends mid-request. The phone has already received the request by then and
  still answers it.
- **Host names under *Private addresses*:** `.local` names pass without lookup. Every other name, single-label names included,
  must resolve only to private addresses. 127/8 and ::1 count as private.
- **Where the code lives:**
  - The tool's argument parsing and result shaping are in `PhoneHTTPTool`.
  - Plugin files are handled by `PluginCatalog`.
  - Phone selection and pending requests are in `RemoteAccessService` (`performDeviceHTTP`, `canMakeDeviceHTTP`).
  - On the phone, `NetworkAddressPolicy` and `DeviceHTTPExecutor` are in `ChauffeurRemoteClient`, and `RemoteHostSession` answers the events.
- **Sharing setting:** the phone keeps it per Mac in `UserDefaults`. "Until the app quits" is restored as off.
