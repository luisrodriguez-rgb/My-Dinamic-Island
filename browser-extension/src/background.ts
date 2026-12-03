import {
  clampGain,
  computeEffectiveGain,
  detectBrowserName,
  isCapturableTabUrl,
  isGestureRequiredError,
  mergeWireTabs,
  nextBackoffMs,
  parseServerMessage,
  type TabAudioRecord,
} from "./gainLogic";
import {
  GAIN_UNITY,
  PROTOCOL_VERSION,
  WS_ENDPOINT,
  type ActivateTabResponse,
  type BackgroundRequest,
  type ClientMessage,
  type ConnectionState,
  type OffscreenRequest,
  type OffscreenResponse,
  type PopupStatusResponse,
  type PopupTabStatus,
  type ServerMessage,
} from "./protocol";

const CLIENT_ID_STORAGE_KEY = "mysound_client_id";
const TAB_RECORDS_SESSION_KEY = "mysound_tab_records";
const KEEPALIVE_ALARM_NAME = "mysound-keepalive";
const TABS_UPDATE_DEBOUNCE_MS = 60;
const NEEDS_ACTIVATION_MESSAGE =
  "Haz clic en el icono de My-Sound y pulsa «Activar control en esta pestaña».";

const tabRecords = new Map<number, TabAudioRecord>();
const tabOperationQueues = new Map<number, Promise<void>>();
const pendingVolumeByTab = new Map<number, { gain: number; generation: number }>();
const activeVolumeFlushers = new Set<number>();
const tabGenerations = new Map<number, number>();
const suppressNativeMuteCounts = new Map<number, number>();

function getTabGeneration(tabId: number): number {
  return tabGenerations.get(tabId) ?? 0;
}

function bumpTabGeneration(tabId: number): number {
  const next = getTabGeneration(tabId) + 1;
  tabGenerations.set(tabId, next);
  return next;
}

async function setChromeTabMutedSuppressed(tabId: number, muted: boolean): Promise<void> {
  const current = await chrome.tabs.get(tabId).catch(() => null);
  if (!current || current.mutedInfo?.muted === muted) {
    return;
  }
  const count = (suppressNativeMuteCounts.get(tabId) ?? 0) + 1;
  suppressNativeMuteCounts.set(tabId, count);
  setTimeout(() => {
    const remaining = suppressNativeMuteCounts.get(tabId) ?? 0;
    if (remaining > 1) {
      suppressNativeMuteCounts.set(tabId, remaining - 1);
    } else {
      suppressNativeMuteCounts.delete(tabId);
    }
  }, 1500);
  await chrome.tabs.update(tabId, { muted }).catch(() => {});
}

let clientId = "";
let browserName = "Chrome";
let ws: WebSocket | null = null;
let connectionState: ConnectionState = "disconnected";
let serverName: string | null = null;
let reconnectAttempt = 0;
let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
let tabsUpdateTimer: ReturnType<typeof setTimeout> | null = null;
let creatingOffscreenPromise: Promise<void> | null = null;
let readyPromise: Promise<void> | null = null;

function isBackgroundRequest(message: unknown): message is BackgroundRequest {
  return (
    typeof message === "object" &&
    message !== null &&
    (message as { target?: unknown }).target === "background"
  );
}

function enqueueTabOperation(tabId: number, operation: () => Promise<void>): Promise<void> {
  const previous = tabOperationQueues.get(tabId) ?? Promise.resolve();
  const next = previous
    .catch(() => {})
    .then(operation)
    .finally(() => {
      if (tabOperationQueues.get(tabId) === next) {
        tabOperationQueues.delete(tabId);
      }
    });
  tabOperationQueues.set(tabId, next);
  return next;
}

function resolveBrowserName(): string {
  const nav = navigator as Navigator & {
    userAgentData?: { brands?: Array<{ brand: string }> };
    brave?: unknown;
  };
  if (nav.brave) {
    return "Brave";
  }
  return detectBrowserName(navigator.userAgent ?? "", nav.userAgentData?.brands);
}

async function persistTabRecords(): Promise<void> {
  try {
    const entries = Array.from(tabRecords.entries());
    await chrome.storage.session.set({ [TAB_RECORDS_SESSION_KEY]: entries });
  } catch {
    // Session storage is best-effort.
  }
}

async function hasOffscreenDocument(): Promise<boolean> {
  const offscreenUrl = chrome.runtime.getURL("offscreen.html");
  const contexts = await chrome.runtime.getContexts({
    contextTypes: [chrome.runtime.ContextType.OFFSCREEN_DOCUMENT],
    documentUrls: [offscreenUrl],
  });
  return contexts.length > 0;
}

async function ensureOffscreenDocument(): Promise<void> {
  if (await hasOffscreenDocument()) {
    return;
  }
  if (!creatingOffscreenPromise) {
    creatingOffscreenPromise = chrome.offscreen
      .createDocument({
        url: "offscreen.html",
        reasons: [chrome.offscreen.Reason.USER_MEDIA],
        justification: "Capture and scale per-tab audio output via Web Audio GainNode.",
      })
      .finally(() => {
        creatingOffscreenPromise = null;
      });
  }
  await creatingOffscreenPromise;
}

async function sendToOffscreen(request: OffscreenRequest): Promise<OffscreenResponse> {
  try {
    const response = (await chrome.runtime.sendMessage(request)) as OffscreenResponse | undefined;
    if (!response) {
      return { ok: false, error: "Offscreen document did not respond." };
    }
    return response;
  } catch (error) {
    return {
      ok: false,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

function getTabMediaStreamId(tabId: number): Promise<string> {
  return new Promise((resolve, reject) => {
    chrome.tabCapture.getMediaStreamId({ targetTabId: tabId }, (streamId) => {
      const lastErr = chrome.runtime.lastError;
      if (lastErr) {
        reject(new Error(lastErr.message ?? "Failed to get media stream ID."));
        return;
      }
      if (!streamId) {
        reject(new Error("Empty media stream ID returned by chrome.tabCapture."));
        return;
      }
      resolve(streamId);
    });
  });
}

async function setNeedsActivationBadge(tabId: number): Promise<void> {
  await chrome.action.setBadgeBackgroundColor({ color: "#CC0000", tabId }).catch(() => {});
  await chrome.action.setBadgeText({ text: "!", tabId }).catch(() => {});
}

async function clearTabBadge(tabId: number): Promise<void> {
  await chrome.action.setBadgeText({ text: "", tabId }).catch(() => {});
}

function getOrCreateRecord(tabId: number, initialMuted = false): TabAudioRecord {
  const existing = tabRecords.get(tabId);
  if (existing) {
    return existing;
  }
  const created: TabAudioRecord = {
    gain: GAIN_UNITY,
    muted: initialMuted,
    captureState: "idle",
    errorMessage: null,
  };
  tabRecords.set(tabId, created);
  return created;
}

function sendClientMessage(message: ClientMessage): void {
  if (!ws || ws.readyState !== WebSocket.OPEN) {
    return;
  }
  try {
    ws.send(JSON.stringify(message));
  } catch {
    // Socket error/close handler will manage reconnection.
  }
}

function sendTabState(tabId: number, record: TabAudioRecord): void {
  if (!clientId) {
    return;
  }
  sendClientMessage({
    type: "tabState",
    clientId,
    tabId,
    gain: clampGain(record.gain),
    muted: record.muted,
    captureState: record.captureState,
    errorMessage: record.errorMessage,
  });
}

async function sendTabsUpdate(): Promise<void> {
  await ensureReady();
  if (!ws || ws.readyState !== WebSocket.OPEN) {
    return;
  }
  const tabs = await chrome.tabs.query({});
  const wireTabs = mergeWireTabs(tabs, tabRecords);
  sendClientMessage({
    type: "tabsUpdate",
    clientId,
    tabs: wireTabs,
  });
}

function scheduleTabsUpdate(): void {
  if (tabsUpdateTimer !== null) {
    return;
  }
  tabsUpdateTimer = setTimeout(() => {
    tabsUpdateTimer = null;
    void sendTabsUpdate();
  }, TABS_UPDATE_DEBOUNCE_MS);
}

async function captureAndApplyGain(tabId: number, record: TabAudioRecord): Promise<void> {
  await ensureOffscreenDocument();
  // Ensure native Chrome tab mute does not doubly mute an active GainNode pipeline without clobbering `record.muted`.
  await setChromeTabMutedSuppressed(tabId, false);
  const streamId = await getTabMediaStreamId(tabId);
  const effectiveGain = computeEffectiveGain(record.gain, record.muted);
  const response = await sendToOffscreen({
    target: "offscreen",
    action: "CAPTURE_AND_SET_GAIN",
    tabId,
    streamId,
    gain: effectiveGain,
  });

  if (!response.ok) {
    throw new Error(response.error);
  }

  record.captureState = "active";
  record.errorMessage = null;
  await clearTabBadge(tabId);
}

async function applyCaptureFailure(
  tabId: number,
  record: TabAudioRecord,
  error: unknown
): Promise<void> {
  if (isGestureRequiredError(error)) {
    record.captureState = "needsActivation";
    record.errorMessage = NEEDS_ACTIVATION_MESSAGE;
    await setNeedsActivationBadge(tabId);
  } else {
    record.captureState = "error";
    record.errorMessage = error instanceof Error ? error.message : String(error);
    await clearTabBadge(tabId);
  }
}

async function applySingleVolumeUpdate(
  tabId: number,
  rawGain: number,
  capturedGeneration: number
): Promise<void> {
  await enqueueTabOperation(tabId, async () => {
    if (getTabGeneration(tabId) !== capturedGeneration) {
      return;
    }

    const tab = await chrome.tabs.get(tabId).catch(() => null);
    if (!tab) {
      tabRecords.delete(tabId);
      await persistTabRecords();
      return;
    }

    const record = getOrCreateRecord(tabId, tab.mutedInfo?.muted === true);
    record.gain = clampGain(rawGain);

    // Avoid spamming chrome.tabCapture.getMediaStreamId while waiting for popup activation.
    if (record.captureState === "needsActivation") {
      await persistTabRecords();
      sendTabState(tabId, record);
      return;
    }

    if (record.captureState === "active") {
      const response = await sendToOffscreen({
        target: "offscreen",
        action: "SET_GAIN",
        tabId,
        gain: computeEffectiveGain(record.gain, record.muted),
      });

      if (response.ok) {
        record.errorMessage = null;
        await persistTabRecords();
        sendTabState(tabId, record);
        return;
      }
      // Offscreen lost the pipeline (e.g. offscreen reloaded); re-capture below.
      record.captureState = "idle";
    }

    if (
      Math.abs(record.gain - GAIN_UNITY) < 0.0005 &&
      !record.muted &&
      record.captureState === "idle"
    ) {
      await persistTabRecords();
      sendTabState(tabId, record);
      return;
    }

    try {
      await captureAndApplyGain(tabId, record);
    } catch (error) {
      await applyCaptureFailure(tabId, record, error);
    }

    await persistTabRecords();
    sendTabState(tabId, record);
  });
}

async function handleSetVolume(tabId: number, rawGain: number): Promise<void> {
  const generation = getTabGeneration(tabId);
  pendingVolumeByTab.set(tabId, { gain: clampGain(rawGain), generation });
  if (activeVolumeFlushers.has(tabId)) {
    return;
  }

  activeVolumeFlushers.add(tabId);
  try {
    while (pendingVolumeByTab.has(tabId)) {
      const pending = pendingVolumeByTab.get(tabId)!;
      pendingVolumeByTab.delete(tabId);
      await applySingleVolumeUpdate(tabId, pending.gain, pending.generation);
    }
  } finally {
    activeVolumeFlushers.delete(tabId);
  }
}

async function handleSetMute(tabId: number, muted: boolean): Promise<void> {
  await enqueueTabOperation(tabId, async () => {
    const tab = await chrome.tabs.get(tabId).catch(() => null);
    if (!tab) {
      tabRecords.delete(tabId);
      await persistTabRecords();
      return;
    }

    const record = getOrCreateRecord(tabId, tab.mutedInfo?.muted === true);
    record.muted = muted;

    if (record.captureState === "active") {
      const response = await sendToOffscreen({
        target: "offscreen",
        action: "SET_GAIN",
        tabId,
        gain: computeEffectiveGain(record.gain, muted),
      });
      if (!response.ok) {
        record.captureState = "idle";
        await setChromeTabMutedSuppressed(tabId, muted);
      }
    } else {
      // Native Chrome tab mute works immediately even when tabCapture has not been activated yet.
      await setChromeTabMutedSuppressed(tabId, muted);
    }

    await persistTabRecords();
    sendTabState(tabId, record);
  });
}

async function handleResetTab(tabId: number): Promise<void> {
  pendingVolumeByTab.delete(tabId);
  bumpTabGeneration(tabId);

  await enqueueTabOperation(tabId, async () => {
    pendingVolumeByTab.delete(tabId);
    bumpTabGeneration(tabId);

    const resetRecord: TabAudioRecord = {
      gain: GAIN_UNITY,
      muted: false,
      captureState: "idle",
      errorMessage: null,
    };

    await setChromeTabMutedSuppressed(tabId, false);
    if (await hasOffscreenDocument()) {
      await sendToOffscreen({
        target: "offscreen",
        action: "RELEASE_TAB",
        tabId,
      });
    }
    await clearTabBadge(tabId);

    tabRecords.delete(tabId);
    await persistTabRecords();
    sendTabState(tabId, resetRecord);
    scheduleTabsUpdate();
  });
}

async function handleActivateTab(tabId: number): Promise<{
  ok: boolean;
  record: TabAudioRecord;
}> {
  let finalRecord: TabAudioRecord = {
    gain: GAIN_UNITY,
    muted: false,
    captureState: "idle",
    errorMessage: null,
  };
  let ok = false;

  await enqueueTabOperation(tabId, async () => {
    const tab = await chrome.tabs.get(tabId).catch(() => null);
    if (!tab) {
      tabRecords.delete(tabId);
      await persistTabRecords();
      finalRecord = {
        gain: GAIN_UNITY,
        muted: false,
        captureState: "error",
        errorMessage: "La pestaña seleccionada ya no está abierta.",
      };
      ok = false;
      return;
    }

    const record = getOrCreateRecord(tabId, tab.mutedInfo?.muted === true);

    if (record.captureState === "active") {
      if (await hasOffscreenDocument()) {
        const res = await sendToOffscreen({
          target: "offscreen",
          action: "SET_GAIN",
          tabId,
          gain: computeEffectiveGain(record.gain, record.muted),
        });
        if (res.ok) {
          await clearTabBadge(tabId);
          record.errorMessage = null;
          finalRecord = { ...record };
          ok = true;
          return;
        }
      }
      record.captureState = "idle";
    }

    try {
      await captureAndApplyGain(tabId, record);
      ok = true;
    } catch (error) {
      await applyCaptureFailure(tabId, record, error);
      ok = false;
    }

    await persistTabRecords();
    sendTabState(tabId, record);
    scheduleTabsUpdate();
    finalRecord = { ...record };
  });

  return { ok, record: finalRecord };
}

async function handleServerMessage(message: ServerMessage): Promise<void> {
  if ("type" in message) {
    if (message.type === "welcome") {
      serverName = message.serverName;
      connectionState = "connected";
    }
    return;
  }

  switch (message.action) {
    case "ping": {
      sendClientMessage({
        type: "pong",
        timestamp: message.timestamp,
      });
      return;
    }

    case "requestSync": {
      await sendTabsUpdate();
      return;
    }

    case "setVolume": {
      await handleSetVolume(message.tabId, message.gain);
      return;
    }

    case "setMute": {
      await handleSetMute(message.tabId, message.muted);
      return;
    }

    case "resetTab": {
      await handleResetTab(message.tabId);
      return;
    }
  }
}

function scheduleReconnect(): void {
  if (reconnectTimer !== null) {
    return;
  }
  const delayMs = nextBackoffMs(reconnectAttempt);
  reconnectAttempt += 1;
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    void connectWebSocket();
  }, delayMs);
}

async function connectWebSocket(): Promise<void> {
  await ensureReady();

  if (
    ws &&
    (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)
  ) {
    return;
  }

  if (reconnectTimer !== null) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }

  connectionState = "connecting";
  let socket: WebSocket;
  try {
    socket = new WebSocket(WS_ENDPOINT);
  } catch {
    connectionState = "disconnected";
    scheduleReconnect();
    return;
  }

  ws = socket;

  socket.addEventListener("open", () => {
    if (socket !== ws) {
      return;
    }
    reconnectAttempt = 0;
    connectionState = "connected";
    sendClientMessage({
      type: "hello",
      version: PROTOCOL_VERSION,
      clientId,
      browserName,
    });
    void sendTabsUpdate();
  });

  socket.addEventListener("message", (event) => {
    if (socket !== ws || typeof event.data !== "string") {
      return;
    }
    const parsed = parseServerMessage(event.data);
    if (!parsed) {
      return;
    }
    void handleServerMessage(parsed);
  });

  socket.addEventListener("error", () => {
    // Reconnection is handled cleanly in the close listener.
  });

  socket.addEventListener("close", () => {
    if (socket !== ws) {
      return;
    }
    ws = null;
    connectionState = "disconnected";
    serverName = null;
    scheduleReconnect();
  });
}

async function buildPopupStatus(activeTabId: number | null): Promise<PopupStatusResponse> {
  await ensureReady();
  const tabs = await chrome.tabs.query({});
  const audibleCount = tabs.filter((tab) => tab.audible === true).length;

  let capturedCount = 0;
  for (const record of tabRecords.values()) {
    if (record.captureState === "active") {
      capturedCount += 1;
    }
  }

  let activeTab: PopupTabStatus | null = null;
  if (typeof activeTabId === "number") {
    const tab = tabs.find((candidate) => candidate.id === activeTabId) ?? null;
    if (tab && typeof tab.id === "number") {
      const record = tabRecords.get(tab.id);
      activeTab = {
        tabId: tab.id,
        title:
          typeof tab.title === "string" && tab.title.trim().length > 0
            ? tab.title
            : tab.url ?? `Tab ${tab.id}`,
        url: tab.url ?? null,
        audible: tab.audible === true,
        gain: clampGain(record?.gain ?? GAIN_UNITY),
        muted: record?.muted ?? tab.mutedInfo?.muted === true,
        captureState: record?.captureState ?? "idle",
        errorMessage: record?.errorMessage ?? null,
        capturable: isCapturableTabUrl(tab.url),
      };
    }
  }

  return {
    connectionState,
    endpoint: WS_ENDPOINT,
    serverName,
    capturedCount,
    audibleCount,
    activeTab,
  };
}

async function reconcileStateOnStartup(): Promise<void> {
  browserName = resolveBrowserName();

  const stored = await chrome.storage.local.get(CLIENT_ID_STORAGE_KEY);
  const existingId = stored[CLIENT_ID_STORAGE_KEY];
  if (typeof existingId === "string" && existingId.length > 0) {
    clientId = existingId;
  } else {
    clientId = crypto.randomUUID();
    await chrome.storage.local.set({ [CLIENT_ID_STORAGE_KEY]: clientId });
  }

  try {
    const sessionData = await chrome.storage.session.get(TAB_RECORDS_SESSION_KEY);
    const savedEntries = sessionData[TAB_RECORDS_SESSION_KEY];
    if (Array.isArray(savedEntries)) {
      for (const entry of savedEntries) {
        if (
          Array.isArray(entry) &&
          typeof entry[0] === "number" &&
          typeof entry[1] === "object" &&
          entry[1] !== null
        ) {
          const rec = entry[1] as TabAudioRecord;
          tabRecords.set(entry[0], {
            gain: clampGain(rec.gain),
            muted: Boolean(rec.muted),
            captureState: rec.captureState ?? "idle",
            errorMessage: rec.errorMessage ?? null,
          });
        }
      }
    }
  } catch {
    // Session storage might be empty on cold start.
  }

  // Verify offscreen document truth so active captures aren't stale after SW wakeups.
  const offscreenAlive = await hasOffscreenDocument();
  let activeSet = new Set<number>();
  if (offscreenAlive) {
    const res = await sendToOffscreen({ target: "offscreen", action: "GET_CAPTURED_TABS" });
    if (res.ok && res.capturedTabIds) {
      activeSet = new Set(res.capturedTabIds);
    }
  }

  for (const [tabId, record] of tabRecords.entries()) {
    if (record.captureState === "active" && !activeSet.has(tabId)) {
      record.captureState = "idle";
      record.errorMessage = null;
    }
  }
  for (const capturedId of activeSet) {
    const rec = getOrCreateRecord(capturedId);
    rec.captureState = "active";
    rec.errorMessage = null;
  }

  await persistTabRecords();
}

function ensureReady(): Promise<void> {
  if (!readyPromise) {
    readyPromise = reconcileStateOnStartup();
  }
  return readyPromise;
}

async function ensureKeepaliveAlarm(): Promise<void> {
  try {
    const existing = await chrome.alarms.get(KEEPALIVE_ALARM_NAME);
    if (!existing) {
      await chrome.alarms.create(KEEPALIVE_ALARM_NAME, { periodInMinutes: 0.5 });
    }
  } catch {
    // Ignore alarm registration failures in restricted environments.
  }
}

chrome.runtime.onInstalled.addListener(() => {
  void ensureKeepaliveAlarm();
  void connectWebSocket();
});

chrome.runtime.onStartup.addListener(() => {
  void ensureKeepaliveAlarm();
  void connectWebSocket();
});

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name !== KEEPALIVE_ALARM_NAME) {
    return;
  }
  if (!ws || ws.readyState === WebSocket.CLOSED) {
    void connectWebSocket();
  }
});

async function handleTabUpdated(
  tabId: number,
  changeInfo: chrome.tabs.TabChangeInfo,
  tab: chrome.tabs.Tab
): Promise<void> {
  await ensureReady();

  if (changeInfo.mutedInfo?.muted !== undefined && tabRecords.has(tabId)) {
    const reason = changeInfo.mutedInfo.reason;
    const suppressedCount = suppressNativeMuteCounts.get(tabId) ?? 0;

    if (suppressedCount > 0) {
      if (suppressedCount > 1) {
        suppressNativeMuteCounts.set(tabId, suppressedCount - 1);
      } else {
        suppressNativeMuteCounts.delete(tabId);
      }
    } else if (reason !== "extension" && reason !== "capture") {
      const record = tabRecords.get(tabId)!;
      if (record.muted !== changeInfo.mutedInfo.muted) {
        record.muted = changeInfo.mutedInfo.muted;
        if (record.captureState === "active") {
          void sendToOffscreen({
            target: "offscreen",
            action: "SET_GAIN",
            tabId,
            gain: computeEffectiveGain(record.gain, record.muted),
          });
        }
        await persistTabRecords();
        sendTabState(tabId, record);
      }
    }
  }

  if (tab.audible || tabRecords.has(tabId)) {
    scheduleTabsUpdate();
  }
}

async function handleTabRemoved(tabId: number): Promise<void> {
  pendingVolumeByTab.delete(tabId);
  bumpTabGeneration(tabId);
  await ensureReady();

  const hadRecord = tabRecords.delete(tabId);
  if (hadRecord) {
    await persistTabRecords();
  }
  await enqueueTabOperation(tabId, async () => {
    if (await hasOffscreenDocument()) {
      await sendToOffscreen({
        target: "offscreen",
        action: "RELEASE_TAB",
        tabId,
      });
    }
  });
  scheduleTabsUpdate();
}

chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  const relevantChange =
    changeInfo.audible !== undefined ||
    changeInfo.title !== undefined ||
    changeInfo.favIconUrl !== undefined ||
    changeInfo.mutedInfo !== undefined ||
    changeInfo.url !== undefined;

  if (!relevantChange) {
    return;
  }
  void handleTabUpdated(tabId, changeInfo, tab);
});

chrome.tabs.onRemoved.addListener((tabId) => {
  void handleTabRemoved(tabId);
});

chrome.tabs.onActivated.addListener(() => {
  scheduleTabsUpdate();
});

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (sender.id !== chrome.runtime.id || !isBackgroundRequest(message)) {
    return false;
  }

  switch (message.action) {
    case "GET_STATUS": {
      void buildPopupStatus(message.tabId)
        .then((status) => sendResponse(status))
        .catch(() => {
          sendResponse({
            connectionState,
            endpoint: WS_ENDPOINT,
            serverName,
            capturedCount: 0,
            audibleCount: 0,
            activeTab: null,
          } satisfies PopupStatusResponse);
        });
      return true;
    }

    case "ACTIVATE_TAB": {
      void ensureReady()
        .then(() => handleActivateTab(message.tabId))
        .then(async ({ ok, record }) => {
          const status = await buildPopupStatus(message.tabId);
          sendResponse({
            ok,
            captureState: record.captureState,
            errorMessage: record.errorMessage,
            status,
          } satisfies ActivateTabResponse);
        })
        .catch(async (error: unknown) => {
          const status = await buildPopupStatus(message.tabId).catch(() => ({
            connectionState,
            endpoint: WS_ENDPOINT,
            serverName,
            capturedCount: 0,
            audibleCount: 0,
            activeTab: null,
          } satisfies PopupStatusResponse));
          sendResponse({
            ok: false,
            captureState: "error",
            errorMessage: error instanceof Error ? error.message : String(error),
            status,
          } satisfies ActivateTabResponse);
        });
      return true;
    }

    case "OFFSCREEN_TAB_ENDED": {
      void ensureReady()
        .then(async () => {
          const record = tabRecords.get(message.tabId);
          if (record && record.captureState === "active") {
            record.captureState = "idle";
            record.errorMessage = null;
            await persistTabRecords();
            sendTabState(message.tabId, record);
            scheduleTabsUpdate();
          }
          sendResponse({ ok: true });
        })
        .catch(() => {
          sendResponse({ ok: false });
        });
      return true;
    }
  }
});

void ensureKeepaliveAlarm();
void connectWebSocket();
