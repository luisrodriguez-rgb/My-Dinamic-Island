# My-Sound WebSocket Local IPC Protocol (v1)

- **Transport**: WebSocket (RFC 6455) over `ws://127.0.0.1:48921`
- **Encoding**: UTF-8 JSON text frames (`NWProtocolWebSocket.Opcode.text`)
- **Schema Version**: `1`
- **Gain Range**: `0.0` (silence) to `2.0` (200% boost), where `1.0` is unity (100%).

---

## 1. Browser Extension -> macOS App (`ClientMessage`)

Discriminator key: `"type"`.

### 1.1 `hello`
Sent immediately upon WebSocket connection open.

```json
{
  "type": "hello",
  "version": 1,
  "clientId": "b8c4e1c4-4f2d-4a8e-9b2a-91d6b8e3c012",
  "browserName": "Chrome"
}
```

### 1.2 `tabsUpdate`
Full snapshot of all currently tracked browser tabs for this client (tabs with `audible: true` or an active/pending `GainNode` capture).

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
- `"idle"`: Tab has not been captured by `tabCapture` yet (gain is 1.0).
- `"active"`: `AudioContext` + `GainNode` is actively routing and scaling this tab's audio.
- `"needsActivation"`: MV3 `chrome.tabCapture.getMediaStreamId` requires a user gesture on the extension popup for this tab.
- `"error"`: Capture or audio routing encountered an error (see `errorMessage`).

### 1.3 `tabState`
Incremental state update for a single tab (e.g. after applying a command or encountering `needsActivation`).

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

Note: Commands use `"action"` as the discriminator key (while handshake `welcome` uses `"type"` for clarity, and `ServerMessage` serialization enforces this exact wire representation).

### 2.1 `welcome`
Sent by the macOS app immediately after receiving `hello`.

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
Set per-tab mute state.

```json
{
  "action": "setMute",
  "tabId": 123,
  "muted": true
}
```

### 2.4 `resetTab`
Reset tab gain to `1.0`, unmute, and release `tabCapture` stream if active.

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
Periodic keepalive heartbeat.

```json
{
  "action": "ping",
  "timestamp": 1700000000
}
```
