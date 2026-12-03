# My-Sound WebSocket Local IPC Protocol (v1)

- **Transport**: WebSocket (RFC 6455) bound strictly to loopback `ws://127.0.0.1:48921`
- **Encoding**: UTF-8 JSON text frames (`NWProtocolWebSocket.Opcode.text`)
- **Schema Version**: `1`
- **Gain Range**: `0.0` (silence) to `2.0` (200% boost), where `1.0` is unity (100%).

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
5. **Favicon Sanitization**:
   - `mergeWireTabs` (extension) and `SafeFaviconValidator` (macOS UI) accept only public `https://` URLs (≤ 2,048 chars, rejecting private/loopback/link-local/multicast IPs, non-canonical numeric/octal/hex hosts, private DNS resolutions, and HTTP 3xx redirects) or raster `data:image/*` URIs (`png`, `jpeg`, `jpg`, `webp`, `gif`, `x-icon`, `vnd.microsoft.icon` ≤ 65,536 bytes). SVG data URIs are rejected.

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
      "favIconUrl": "https://www.youtube.com/favicon.ico",
      "audible": true,
      "gain": 1.0,
      "muted": false,
      "captureState": "idle",
      "errorMessage": null
    }
  ]
}
```

Valid `captureState` values:
- `"idle"`: Tab has not been captured by `tabCapture` yet (gain is `1.0`).
- `"active"`: `AudioContext` + `GainNode` + `WaveShaperNode` soft-clipper is actively routing and scaling this tab's audio.
- `"needsActivation"`: MV3 `chrome.tabCapture.getMediaStreamId` requires a user gesture on the extension popup for this tab.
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

### 2.5 `requestSync`
Ask connected clients to send a fresh `tabsUpdate` snapshot.

```json
{
  "action": "requestSync"
}
```

### 2.6 `ping`
Periodic keepalive heartbeat (sent every 20 s).

```json
{
  "action": "ping",
  "timestamp": 1700000000
}
```
