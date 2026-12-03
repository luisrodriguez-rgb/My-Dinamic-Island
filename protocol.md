# My-Sound WebSocket Local IPC Protocol (v1 + Media/Dynamic Island Extensions)

- **Transport**: WebSocket (RFC 6455) bound strictly to loopback `ws://127.0.0.1:48921`
- **Encoding**: UTF-8 JSON text frames (`NWProtocolWebSocket.Opcode.text`)
- **Schema Version**: `1`
- **Gain Range**: `0.0` (silence) to `2.0` (200% boost), where `1.0` is unity (100%).
- **Gain Strategy**: `0.0–1.0` can be applied with **0 clicks** directly in HTML5 `<audio>`/`<video>` elements across frames (`content.ts`). Boost `> 1.0` routes through `chrome.tabCapture` + Offscreen `AudioContext` (`GainNode` + `WaveShaperNode`).
- **Media Time Bounds**: `currentTime` and `duration` are validated finite numbers clamped to `[0, 31_536_000]` seconds (`GainLimits.maxMediaSeconds` / `MAX_MEDIA_SECONDS`). Seek requests (`seekBy`) clamp `deltaSeconds` to `[-300, 300]` (`SEEK_MAX_ABS_SEC`).

---

## Security & Resource Limits

1. **CSWSH Prevention (`Origin` Enforcement)**:
   - `WebSocketBridgeServer` validates the HTTP `Origin` header during WebSocket upgrade via `NWProtocolWebSocket.Options.setClientRequestHandler`.
   - Only `chrome-extension://<extension-id>` origins (alphanumeric / `-` / `_` host, no userinfo/port/path/query/fragment) are accepted by default. Requests from `http://`, `https://`, `file://`, `null`, or missing `Origin` are rejected with `.reject`.
2. **Handshake Prerequisite**:
   - Clients MUST send a valid `hello` (`version == 1`, trimmed non-empty `clientId` ≤ 128 chars) before sending `tabsUpdate` or `tabState`. Pre-`hello` tab updates are ignored.
   - Reconnecting with an existing `clientId` cleanly replaces and cancels the previous connection.
3. **Frame & Connection Caps**:
   - Maximum WebSocket message size: **256 KB** (`262,144` bytes).
   - Maximum concurrent connections: **16**.
   - Maximum tracked tabs per client (`tabsUpdate`): **200**.
4. **Timeouts & Heartbeat**:
   - Connections that fail to complete the WebSocket handshake within **10 s** (`handshakeTimeoutSeconds`) are evicted on the 10 s heartbeat sweep.
   - Server sends `ping` every **20 s**; ready sessions silent for > **65 s** (`heartbeatTimeoutSeconds`) are disconnected and their tabs cleared.
5. **Favicon & Artwork Sanitization**:
   - `isPublicHttpsUrl` (`gainLogic.ts`), `offscreen.ts`, and `SafeFaviconValidator` / `SafeFaviconCache` (`SafeFaviconImage.swift`) accept only public `https://` URLs (≤ 2,048 chars, rejecting private/reserved IPv4 CIDRs `0/8`, `10/8`, `100.64/10`, `127/8`, `169.254/16`, `172.16/12`, `192.0.0/24`, `192.0.2/24`, `192.168/16`, `198.18/15`, `198.51.100/24`, `203.0.113/24`, `224/4+` and IPv6 `::`, `::1`, `fc00::/7`, `fe80::/10`, `ff00::/8`, `::ffff:0:0/96`, `::/96`, non-canonical numeric/octal/hex hosts, private DNS resolutions, and HTTP redirects) or raster `data:image/*` URIs (`png`, `jpeg`, `jpg`, `webp`, `gif`, `x-icon`, `vnd.microsoft.icon` ≤ 65,536 bytes). SVG data URIs are rejected in Swift and rasterized to `64×64` PNG inside the extension's offscreen canvas before transmission.
   - Streaming HTTP downloaders (`offscreen.ts` `readBoundedResponseBytes` and Swift `URLSession.bytes(for:)`) abort at `256 KB` (`MAX_FAVICON_FETCH_BYTES` / `maxDownloadedBytes`) before full buffering.

---

## 1. Browser Extension -> macOS App (`ClientMessage`)

Discriminator key: `"type"`.

### 1.1 `hello`
Sent immediately upon WebSocket connection open. Required before `tabsUpdate` / `tabState`.

```json
{
  "type": "hello",
  "version": 1,
  "clientId": "b8c4e1c4-4f2d-4a8e-9b2a-91d6b8e3c012",
  "browserName": "Chrome"
}
```

### 1.2 `tabsUpdate`
Full snapshot of all currently tracked browser tabs for this client (tabs with `audible: true` or an active/pending/modified `GainNode` record, capped at 200 entries).

```json
{
  "type": "tabsUpdate",
  "clientId": "b8c4e1c4-4f2d-4a8e-9b2a-91d6b8e3c012",
  "tabs": [
    {
      "tabId": 123,
      "windowId": 1,
      "title": "YouTube - Lo-Fi Beats",
      "url": "https://www.youtube.com/watch?v=...",
      "favIconUrl": "data:image/png;base64,...",
      "audible": true,
      "gain": 1.0,
      "muted": false,
      "captureState": "idle",
      "errorMessage": null,
      "isPlaying": true,
      "hasMedia": true,
      "currentTime": 142.5,
      "duration": 3600.0,
      "mediaTitle": "Lo-Fi Beats",
      "mediaArtist": "ChilledCow",
      "artworkUrl": "https://i.ytimg.com/vi/.../hqdefault.jpg"
    }
  ]
}
```

Optional media fields on `WireTab` (`isPlaying`, `hasMedia`, `currentTime`, `duration`, `mediaTitle`, `mediaArtist`, `artworkUrl`) power per-tab playback controls and the Dynamic Island **Now Playing** strip. `hasMedia` remains `null` until `content.ts` confirms a controllable HTML5 player via `isControllableMediaDescriptor` (excluding WebRTC `srcObject` call streams like Google Meet and short `< 5 s` notification pings, which still report `hasVolumeTarget: true` internally for 0-click `0.0–1.0` volume scaling). On macOS, `BrowserTab.supportsPlaybackControls` (`hasMedia == true`), `BrowserTab.supportsSeekControls` (`hasMedia == true && (duration ?? 0) >= 15.0`), and `BrowserTab.displayDomain` drive the row UI and concise domain subtitles.

Valid `captureState` values:
- `"idle"`: Tab is not captured by `tabCapture`; gains in `0.0...1.0` still attenuate immediately via the content script (`CONTENT_SET_VOLUME`) with zero clicks.
- `"active"`: `AudioContext` + `GainNode` + `WaveShaperNode` soft-clipper is actively routing and scaling this tab's audio (required for boost `> 1.0`).
- `"needsActivation"`: MV3 `chrome.tabCapture.getMediaStreamId` was needed for boost `> 1.0` and requires a user gesture in the extension popup.
- `"error"`: Capture or audio routing encountered an error (see `errorMessage`).

### 1.3 `tabState`
Incremental state update for a single tab (e.g., after applying a command or encountering `needsActivation`).

```json
{
  "type": "tabState",
  "clientId": "b8c4e1c4-4f2d-4a8e-9b2a-91d6b8e3c012",
  "tabId": 123,
  "gain": 0.4,
  "muted": false,
  "captureState": "active",
  "errorMessage": null
}
```

### 1.4 `pong`
Heartbeat response to server `ping`.

```json
{
  "type": "pong",
  "timestamp": 1700000000
}
```

---

## 2. macOS App -> Browser Extension (`ServerMessage`)

Commands use `"action"` as the discriminator key, while handshake `welcome` uses `"type"`.

### 2.1 `welcome`
Sent by the macOS app immediately after accepting a valid `hello` (`version == 1`).

```json
{
  "type": "welcome",
  "version": 1,
  "serverName": "My-Sound"
}
```

### 2.2 `setVolume`
Set per-tab gain (`0.0` to `2.0`).

```json
{
  "action": "setVolume",
  "tabId": 123,
  "gain": 0.4
}
```

### 2.3 `setMute`
Set per-tab mute state. When `captureState == "active"`, mutes smoothly via `GainNode`; otherwise falls back to `chrome.tabs.update(tabId, { muted })`.

```json
{
  "action": "setMute",
  "tabId": 123,
  "muted": true
}
```

### 2.4 `resetTab`
Reset tab gain to `1.0`, unmute, and release any active `tabCapture` stream/`AudioContext`.

```json
{
  "action": "resetTab",
  "tabId": 123
}
```

### 2.5 `togglePlayPause`
Toggle play/pause on the active controllable media element inside the tab (targeted by frame ID, supporting top-level pages and embedded iframes).

```json
{
  "action": "togglePlayPause",
  "tabId": 123
}
```

### 2.6 `seekBy`
Seek relative to the current media playback position in seconds (`deltaSeconds` is finite and clamped to `[-300, 300]`).

```json
{
  "action": "seekBy",
  "tabId": 123,
  "deltaSeconds": 10
}
```

### 2.7 `focusTab`
Activate the target tab and focus its browser window across Spaces/desktops.

```json
{
  "action": "focusTab",
  "tabId": 123
}
```

### 2.8 `requestSync`
Ask connected clients to send a fresh `tabsUpdate` snapshot.

```json
{
  "action": "requestSync"
}
```

### 2.9 `ping`
Periodic keepalive heartbeat (sent every 20 s).

```json
{
  "action": "ping",
  "timestamp": 1700000000
}
```
