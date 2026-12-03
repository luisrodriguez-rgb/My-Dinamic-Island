import {
  clampGain,
  clampMediaSeconds,
  clampSeekDelta,
  computeEffectiveGain,
  detectBrowserName,
  isCapturableTabUrl,
  isGestureRequiredError,
  mergeWireTabs,
  nextBackoffMs,
  parseServerMessage,
  sanitizeFaviconUrl,
  shouldTrackTab,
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
  type ContentMediaSnapshot,
  type ContentRequest,
  type ContentResponse,
  type OffscreenRequest,
  type OffscreenResponse,
  type PopupStatusResponse,
  type PopupTabStatus,
  type ServerMessage,
} from "./protocol";

const CLIENT_ID_STORAGE_KEY = "mysound_client_id";
const TAB_RECORDS_SESSION_KEY = "mysound_tab_records";
const KEEPALIVE_ALARM_NAME = "mysound-keepalive";
const TABS_UPDATE_DEBOUNCE_MS = 150;
const PERSIST_DEBOUNCE_MS = 350;
const OFFSCREEN_IDLE_CLOSE_MS = 12_000;
const MAX_RENDERED_FAVICONS = 100;
const MAX_FAILED_FAVICONS = 100;
const FAILED_FAVICON_TTL_MS = 5 * 60 * 1000;
const NEEDS_ACTIVATION_MESSAGE =
  "Haz clic una sola vez en el icono de My-Sound para activar Boost >100% en esta pestaña.";

interface FrameMediaInfo {
  hasMedia: boolean;
  isPlaying: boolean;
  updatedAt: number;
}

const tabRecords = new Map<number, TabAudioRecord>();
const tabOperationQueues = new Map<number, Promise<void>>();
const pendingVolumeByTab = new Map<number, { gain: number; generation: number }>();
const activeVolumeFlushers = new Set<number>();
const tabGenerations = new Map<number, number>();
const suppressMuteTokens = new Map<number, Set<symbol>>();
const tabFrameInfo = new Map<number, Map<number, FrameMediaInfo>>();
const renderedFavicons = new Map<string, string>();
const failedFaviconUrls = new Map<string, number>();
const pendingFaviconRenders = new Set<string>();
const pendingMediaProbes = new Set<number>();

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
  const token = Symbol("mute-suppress");
  let set = suppressMuteTokens.get(tabId);
  if (!set) {
    set = new Set();
    suppressMuteTokens.set(tabId, set);
  }
  set.add(token);

  setTimeout(() => {
    const active = suppressMuteTokens.get(tabId);
    if (!active) return;
    active.delete(token);
    if (active.size === 0) {
      suppressMuteTokens.delete(tabId);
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
let nextAllowedConnectAt = 0;
let tabsUpdateTimer: ReturnType<typeof setTimeout> | null = null;
let persistTimer: ReturnType<typeof setTimeout> | null = null;
let offscreenIdleTimer: ReturnType<typeof setTimeout> | null = null;
let lastSentTabsJson: string | null = null;
const lastSentTabIds = new Set<number>();
let creatingOffscreenPromise: Promise<void> | null = null;
let closingOffscreenPromise: Promise<void> | null = null;
let offscreenSessionEpoch = 0;
let pendingOffscreenOps = 0;
let readyPromise: Promise<void> | null = null;
let isReady = false;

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
  if (persistTimer !== null) {
    clearTimeout(persistTimer);
    persistTimer = null;
  }
  try {
    const entries = Array.from(tabRecords.entries());
    await chrome.storage.session.set({ [TAB_RECORDS_SESSION_KEY]: entries });
  } catch {
    // Session storage is best-effort.
  }
}

function schedulePersistTabRecords(): void {
  if (persistTimer !== null) {
    clearTimeout(persistTimer);
  }
  persistTimer = setTimeout(() => {
    persistTimer = null;
    void persistTabRecords();
  }, PERSIST_DEBOUNCE_MS);
}

function hasAnyActiveCapture(): boolean {
  for (const record of tabRecords.values()) {
    if (record.captureState === "active") {
      return true;
    }
  }
  return false;
}

function cancelOffscreenIdleClose(): void {
  offscreenSessionEpoch += 1;
  if (offscreenIdleTimer !== null) {
    clearTimeout(offscreenIdleTimer);
    offscreenIdleTimer = null;
  }
}

function beginOffscreenOp(): void {
  pendingOffscreenOps += 1;
  cancelOffscreenIdleClose();
}

function endOffscreenOp(): void {
  pendingOffscreenOps = Math.max(0, pendingOffscreenOps - 1);
  scheduleOffscreenIdleCheck();
}

function scheduleOffscreenIdleCheck(): void {
  cancelOffscreenIdleClose();
  if (
    pendingFaviconRenders.size > 0 ||
    pendingOffscreenOps > 0 ||
    hasAnyActiveCapture()
  ) {
    return;
  }
  const scheduledEpoch = offscreenSessionEpoch;
  offscreenIdleTimer = setTimeout(() => {
    offscreenIdleTimer = null;
    if (
      offscreenSessionEpoch !== scheduledEpoch ||
      pendingFaviconRenders.size > 0 ||
      pendingOffscreenOps > 0 ||
      hasAnyActiveCapture()
    ) {
      return;
    }
    void (async () => {
      try {
        if (!(await hasOffscreenDocument())) {
          return;
        }
        if (
          offscreenSessionEpoch !== scheduledEpoch ||
          pendingFaviconRenders.size > 0 ||
          pendingOffscreenOps > 0 ||
          hasAnyActiveCapture()
        ) {
          return;
        }
        const check = await sendToOffscreen({
          target: "offscreen",
          action: "GET_CAPTURED_TABS",
        });
        if (
          offscreenSessionEpoch !== scheduledEpoch ||
          pendingFaviconRenders.size > 0 ||
          pendingOffscreenOps > 0 ||
          hasAnyActiveCapture() ||
          (check.ok && (check.capturedTabIds?.length ?? 0) > 0)
        ) {
          return;
        }
        if (!closingOffscreenPromise) {
          closingOffscreenPromise = chrome.offscreen
            .closeDocument()
            .catch(() => {})
            .finally(() => {
              closingOffscreenPromise = null;
            });
        }
        await closingOffscreenPromise;
      } catch {
        // Ignore close errors if already torn down.
      }
    })();
  }, OFFSCREEN_IDLE_CLOSE_MS);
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
  cancelOffscreenIdleClose();
  if (closingOffscreenPromise) {
    await closingOffscreenPromise;
    cancelOffscreenIdleClose();
  }
  if (await hasOffscreenDocument()) {
    return;
  }
  if (!creatingOffscreenPromise) {
    creatingOffscreenPromise = chrome.offscreen
      .createDocument({
        url: "offscreen.html",
        reasons: [chrome.offscreen.Reason.USER_MEDIA],
        justification: "Capture and scale per-tab audio output via Web Audio GainNode and rasterize favicons.",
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

function recordFrameMedia(tabId: number, frameId: number, media: ContentMediaSnapshot): void {
  let frames = tabFrameInfo.get(tabId);
  if (!frames) {
    frames = new Map();
    tabFrameInfo.set(tabId, frames);
  }
  frames.set(frameId, {
    hasMedia: media.hasMedia,
    isPlaying: media.isPlaying,
    updatedAt: Date.now(),
  });
}

function chooseBestKnownFrameId(tabId: number): number | null {
  const frames = tabFrameInfo.get(tabId);
  if (!frames || frames.size === 0) {
    return null;
  }
  let bestFrame: number | null = null;
  let bestRank = -1;
  for (const [frameId, info] of frames.entries()) {
    const rank = (info.isPlaying ? 100 : 0) + (info.hasMedia ? 10 : 0);
    if (rank > bestRank) {
      bestRank = rank;
      bestFrame = frameId;
    }
  }
  return bestRank > 0 ? bestFrame : null;
}

async function discoverMediaFrameIds(tabId: number): Promise<number[]> {
  try {
    const results = await chrome.scripting.executeScript({
      target: { tabId, allFrames: true },
      func: () => document.querySelectorAll("video, audio").length,
    });
    const mediaFrames: number[] = [];
    for (const entry of results) {
      if (typeof entry.frameId !== "number") continue;
      if (typeof entry.result === "number" && entry.result > 0) {
        mediaFrames.push(entry.frameId);
      }
    }
    return mediaFrames.length > 0 ? mediaFrames : [0];
  } catch {
    return [0];
  }
}

async function sendToFrame(
  tabId: number,
  frameId: number,
  request: ContentRequest,
  allowInject: boolean
): Promise<ContentResponse> {
  try {
    const response = (await chrome.tabs.sendMessage(tabId, request, { frameId })) as ContentResponse | undefined;
    if (response) {
      return response;
    }
  } catch {
    if (!allowInject) {
      return { ok: false, error: "Content script unavailable in frame." };
    }
  }

  if (allowInject) {
    try {
      await chrome.scripting.executeScript({
        target: { tabId, frameIds: [frameId] },
        files: ["content.js"],
      });
      const retry = (await chrome.tabs.sendMessage(tabId, request, { frameId })) as ContentResponse | undefined;
      if (retry) {
        return retry;
      }
    } catch (error) {
      return {
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      };
    }
  }

  return { ok: false, error: "Content script did not respond." };
}

function collectFrameResponses(
  tabId: number,
  frameIds: number[],
  responses: ContentResponse[],
  earlyReturnOnMedia: boolean
): {
  bestSuccess: Extract<ContentResponse, { ok: true }> | null;
  anyVolumeTarget: boolean;
  lastError: string;
} {
  let bestSuccess: Extract<ContentResponse, { ok: true }> | null = null;
  let anyVolumeTarget = false;
  let lastError = "No media element found in tab frames.";

  for (let i = 0; i < frameIds.length; i += 1) {
    const frameId = frameIds[i];
    const res = responses[i];
    if (res.ok) {
      recordFrameMedia(tabId, frameId, res.media);
      if (res.hasVolumeTarget) {
        anyVolumeTarget = true;
      }
      if (res.media.hasMedia) {
        bestSuccess = res;
        if (earlyReturnOnMedia) {
          break;
        }
      } else if (res.hasVolumeTarget && !bestSuccess?.media.hasMedia) {
        bestSuccess = res;
      } else if (!bestSuccess) {
        bestSuccess = res;
      }
    } else {
      lastError = res.error;
    }
  }
  return { bestSuccess, anyVolumeTarget, lastError };
}

/**
 * Sends a content request accurately to the frame(s) hosting `<video>`/`<audio>` elements.
 */
async function sendToTabContent(
  tabId: number,
  request: ContentRequest,
  tabUrl?: string | null
): Promise<ContentResponse> {
  if (tabUrl && !isCapturableTabUrl(tabUrl)) {
    return { ok: false, error: "Internal browser page cannot run content scripts." };
  }

  const broadcastAllFrames = request.action === "CONTENT_SET_VOLUME";
  const preferredFrame = chooseBestKnownFrameId(tabId);

  if (!broadcastAllFrames && preferredFrame !== null) {
    const direct = await sendToFrame(tabId, preferredFrame, request, true);
    if (direct.ok && direct.media.hasMedia) {
      recordFrameMedia(tabId, preferredFrame, direct.media);
      return direct;
    }
  }

  if (broadcastAllFrames) {
    const knownFrameIds = Array.from(tabFrameInfo.get(tabId)?.keys() ?? []);
    const targetFrames = knownFrameIds.length > 0 ? knownFrameIds : [0];
    const targetResponses = await Promise.all(
      targetFrames.map((frameId) => sendToFrame(tabId, frameId, request, true))
    );
    const fastSummary = collectFrameResponses(tabId, targetFrames, targetResponses, false);
    if (
      fastSummary.bestSuccess &&
      (fastSummary.bestSuccess.media.hasMedia || fastSummary.anyVolumeTarget)
    ) {
      return fastSummary.anyVolumeTarget
        ? { ...fastSummary.bestSuccess, hasVolumeTarget: true }
        : fastSummary.bestSuccess;
    }
  }

  const candidateFrames = await discoverMediaFrameIds(tabId);
  if (candidateFrames.length === 0) {
    return { ok: false, error: "No accessible frames in tab." };
  }

  if (broadcastAllFrames) {
    const parallelResponses = await Promise.all(
      candidateFrames.map((frameId) => sendToFrame(tabId, frameId, request, true))
    );
    const summary = collectFrameResponses(tabId, candidateFrames, parallelResponses, false);
    if (summary.bestSuccess) {
      return summary.anyVolumeTarget
        ? { ...summary.bestSuccess, hasVolumeTarget: true }
        : summary.bestSuccess;
    }
    return { ok: false, error: summary.lastError };
  }

  const sequentialResponses: ContentResponse[] = [];
  const probedFrames: number[] = [];
  for (const frameId of candidateFrames) {
    const res = await sendToFrame(tabId, frameId, request, true);
    sequentialResponses.push(res);
    probedFrames.push(frameId);
    if (res.ok && res.media.hasMedia) {
      break;
    }
  }
  const summary = collectFrameResponses(tabId, probedFrames, sequentialResponses, true);
  if (summary.bestSuccess) {
    return summary.anyVolumeTarget
      ? { ...summary.bestSuccess, hasVolumeTarget: true }
      : summary.bestSuccess;
  }
  return { ok: false, error: summary.lastError };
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

function mergeMediaSnapshot(record: TabAudioRecord, media: ContentMediaSnapshot): boolean {
  const clampedTime = clampMediaSeconds(media.currentTime);
  const clampedDuration = clampMediaSeconds(media.duration);
  const structuralChanged =
    record.hasMedia !== media.hasMedia ||
    record.isPlaying !== media.isPlaying ||
    record.mediaTitle !== media.mediaTitle ||
    record.mediaArtist !== media.mediaArtist ||
    record.artworkUrl !== media.artworkUrl ||
    record.duration !== clampedDuration;

  record.hasMedia = media.hasMedia;
  record.isPlaying = media.isPlaying;
  if (!media.hasMedia || media.isPlaying) {
    record.pausedByUser = false;
  }
  record.currentTime = clampedTime;
  record.duration = clampedDuration;
  record.mediaTitle = media.mediaTitle;
  record.mediaArtist = media.mediaArtist;
  record.artworkUrl = media.artworkUrl;
  return structuralChanged;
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

function cacheRenderedFavicon(sourceUrl: string, dataUrl: string): void {
  if (renderedFavicons.size >= MAX_RENDERED_FAVICONS) {
    const oldest = renderedFavicons.keys().next().value;
    if (oldest) {
      renderedFavicons.delete(oldest);
    }
  }
  renderedFavicons.set(sourceUrl, dataUrl);
}

function recordFailedFavicon(url: string): void {
  if (failedFaviconUrls.size >= MAX_FAILED_FAVICONS) {
    const oldest = failedFaviconUrls.keys().next().value;
    if (oldest) {
      failedFaviconUrls.delete(oldest);
    }
  }
  failedFaviconUrls.set(url, Date.now());
}

function isFaviconRecentlyFailed(url: string): boolean {
  const failedAt = failedFaviconUrls.get(url);
  if (failedAt === undefined) return false;
  if (Date.now() - failedAt > FAILED_FAVICON_TTL_MS) {
    failedFaviconUrls.delete(url);
    return false;
  }
  return true;
}

function queueFaviconRenders(tabs: readonly chrome.tabs.Tab[]): void {
  const candidates = new Set<string>();
  for (const tab of tabs) {
    if (typeof tab.id !== "number") continue;
    const record = tabRecords.get(tab.id);
    if (!shouldTrackTab(tab, record)) continue;

    for (const raw of [tab.favIconUrl, record?.artworkUrl]) {
      if (typeof raw !== "string") continue;
      const trimmed = raw.trim();
      if (
        trimmed.length === 0 ||
        candidates.has(trimmed) ||
        renderedFavicons.has(trimmed) ||
        isFaviconRecentlyFailed(trimmed) ||
        pendingFaviconRenders.has(trimmed)
      ) {
        continue;
      }
      const headLower = trimmed.slice(0, 8).toLowerCase();
      if (!headLower.startsWith("https://")) {
        continue;
      }
      const safe = sanitizeFaviconUrl(trimmed);
      if (safe) {
        candidates.add(trimmed);
      }
    }
  }

  for (const url of candidates) {
    pendingFaviconRenders.add(url);
    beginOffscreenOp();
    void (async () => {
      try {
        await ensureOffscreenDocument();
        const res = await sendToOffscreen({
          target: "offscreen",
          action: "RENDER_FAVICON_DATA_URL",
          url,
        });
        if (res.ok && res.dataUrl) {
          cacheRenderedFavicon(url, res.dataUrl);
          scheduleTabsUpdate();
        } else {
          recordFailedFavicon(url);
        }
      } catch {
        recordFailedFavicon(url);
      } finally {
        pendingFaviconRenders.delete(url);
        endOffscreenOp();
      }
    })();
  }
}

function queueMediaProbes(tabs: readonly chrome.tabs.Tab[]): void {
  for (const tab of tabs) {
    if (
      typeof tab.id !== "number" ||
      tab.audible !== true ||
      !tab.url ||
      !isCapturableTabUrl(tab.url) ||
      pendingMediaProbes.has(tab.id)
    ) {
      continue;
    }
    const existing = tabRecords.get(tab.id);
    if (existing && existing.hasMedia !== undefined) {
      continue;
    }

    const tabId = tab.id;
    const tabUrl = tab.url;
    const initialMuted = tab.mutedInfo?.muted === true;
    pendingMediaProbes.add(tabId);
    void enqueueTabOperation(tabId, async () => {
      try {
        const res = await sendToTabContent(
          tabId,
          { target: "content", action: "CONTENT_QUERY_MEDIA" },
          tabUrl
        );
        if (res.ok) {
          const rec = getOrCreateRecord(tabId, initialMuted);
          if (mergeMediaSnapshot(rec, res.media)) {
            schedulePersistTabRecords();
          }
          scheduleTabsUpdate();
        }
      } finally {
        pendingMediaProbes.delete(tabId);
      }
    });
  }
}

async function sendTabsUpdate(force = false): Promise<void> {
  await ensureReady();
  if (!ws || ws.readyState !== WebSocket.OPEN) {
    return;
  }
  const tabs = await chrome.tabs.query({});
  queueFaviconRenders(tabs);
  queueMediaProbes(tabs);
  const wireTabs = mergeWireTabs(tabs, tabRecords, renderedFavicons);
  const payload: ClientMessage = {
    type: "tabsUpdate",
    clientId,
    tabs: wireTabs,
  };
  const serialized = JSON.stringify(payload);
  if (!force && serialized === lastSentTabsJson) {
    return;
  }
  lastSentTabsJson = serialized;
  lastSentTabIds.clear();
  for (const wt of wireTabs) {
    lastSentTabIds.add(wt.tabId);
  }
  try {
    ws.send(serialized);
  } catch {
    // Socket error/close handler will manage reconnection.
  }
}

function scheduleTabsUpdate(): void {
  if (tabsUpdateTimer !== null) {
    clearTimeout(tabsUpdateTimer);
  }
  tabsUpdateTimer = setTimeout(() => {
    tabsUpdateTimer = null;
    void sendTabsUpdate(false);
  }, TABS_UPDATE_DEBOUNCE_MS);
}

async function captureAndApplyGain(
  tabId: number,
  record: TabAudioRecord,
  tabUrl?: string | null
): Promise<void> {
  beginOffscreenOp();
  try {
    await ensureOffscreenDocument();
    // Obtain streamId and establish the offscreen pipeline BEFORE touching page/tab mute or unity volume.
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
  } finally {
    endOffscreenOp();
  }
  await clearTabBadge(tabId);

  // Now that GainNode owns scaling/muting cleanly, remove any prior 0-click attenuation/mute.
  await setChromeTabMutedSuppressed(tabId, false);
  await sendToTabContent(
    tabId,
    {
      target: "content",
      action: "CONTENT_SET_VOLUME",
      gain: GAIN_UNITY,
      muted: false,
    },
    tabUrl
  );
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
      schedulePersistTabRecords();
      return;
    }

    const record = getOrCreateRecord(tabId, tab.mutedInfo?.muted === true);
    record.gain = clampGain(rawGain);

    // 1. If already captured via tabCapture, scale smoothly (0%–200%) in offscreen GainNode.
    if (record.captureState === "active") {
      const response = await sendToOffscreen({
        target: "offscreen",
        action: "SET_GAIN",
        tabId,
        gain: computeEffectiveGain(record.gain, record.muted),
      });

      if (response.ok) {
        record.errorMessage = null;
        schedulePersistTabRecords();
        sendTabState(tabId, record);
        return;
      }
      record.captureState = "idle";
      scheduleOffscreenIdleCheck();
    }

    // 2. For 0%–100% range, prefer 0-click direct <video>/<audio> control via content.ts across media frames.
    if (record.gain <= GAIN_UNITY + 0.0005) {
      const contentRes = await sendToTabContent(
        tabId,
        {
          target: "content",
          action: "CONTENT_SET_VOLUME",
          gain: record.gain,
          muted: record.muted,
        },
        tab.url
      );

      if (contentRes.ok && (contentRes.media.hasMedia || contentRes.hasVolumeTarget)) {
        mergeMediaSnapshot(record, contentRes.media);
        record.captureState = "idle";
        record.errorMessage = null;
        await clearTabBadge(tabId);
        schedulePersistTabRecords();
        sendTabState(tabId, record);
        scheduleTabsUpdate();
        return;
      }

      if (Math.abs(record.gain - GAIN_UNITY) < 0.0005 && !record.muted) {
        record.captureState = "idle";
        record.errorMessage = null;
        await clearTabBadge(tabId);
        schedulePersistTabRecords();
        sendTabState(tabId, record);
        return;
      }
    }

    // 3. Boost > 100% (or non-HTML5 WebAudio fallback) requires tabCapture.
    if (record.captureState === "needsActivation") {
      schedulePersistTabRecords();
      sendTabState(tabId, record);
      return;
    }

    try {
      await captureAndApplyGain(tabId, record, tab.url);
    } catch (error) {
      await applyCaptureFailure(tabId, record, error);
    }

    schedulePersistTabRecords();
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
      schedulePersistTabRecords();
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
        scheduleOffscreenIdleCheck();
        await setChromeTabMutedSuppressed(tabId, muted);
      }
    } else {
      await sendToTabContent(
        tabId,
        {
          target: "content",
          action: "CONTENT_SET_VOLUME",
          gain: Math.min(GAIN_UNITY, record.gain),
          muted,
        },
        tab.url
      );
      await setChromeTabMutedSuppressed(tabId, muted);
    }

    schedulePersistTabRecords();
    sendTabState(tabId, record);
  });
}

async function handleResetTab(tabId: number): Promise<void> {
  pendingVolumeByTab.delete(tabId);
  // Bump generation once synchronously so only commands issued BEFORE resetTab are discarded.
  bumpTabGeneration(tabId);

  await enqueueTabOperation(tabId, async () => {
    const tab = await chrome.tabs.get(tabId).catch(() => null);
    const resetRecord: TabAudioRecord = {
      gain: GAIN_UNITY,
      muted: false,
      captureState: "idle",
      errorMessage: null,
    };

    if (tab) {
      await sendToTabContent(
        tabId,
        { target: "content", action: "CONTENT_SET_VOLUME", gain: GAIN_UNITY, muted: false },
        tab.url
      );
      await setChromeTabMutedSuppressed(tabId, false);
    }
    const hadActiveCapture = tabRecords.get(tabId)?.captureState === "active";
    tabRecords.delete(tabId);
    if (hadActiveCapture && (await hasOffscreenDocument())) {
      await sendToOffscreen({
        target: "offscreen",
        action: "RELEASE_TAB",
        tabId,
      });
      scheduleOffscreenIdleCheck();
    }
    await clearTabBadge(tabId);

    schedulePersistTabRecords();
    sendTabState(tabId, resetRecord);
    scheduleTabsUpdate();
  });
}

async function handleTogglePlayPause(tabId: number): Promise<void> {
  await enqueueTabOperation(tabId, async () => {
    const tab = await chrome.tabs.get(tabId).catch(() => null);
    if (!tab) return;

    const record = getOrCreateRecord(tabId, tab.mutedInfo?.muted === true);
    const res = await sendToTabContent(
      tabId,
      { target: "content", action: "CONTENT_TOGGLE_PLAY_PAUSE" },
      tab.url
    );
    if (res.ok) {
      mergeMediaSnapshot(record, res.media);
      record.pausedByUser = !res.media.isPlaying;
      schedulePersistTabRecords();
    }
    // Always broadcast authoritative state (reverts optimistic flip if frame/autoplay failed).
    scheduleTabsUpdate();
  });
}

async function handleSeekBy(tabId: number, deltaSeconds: number): Promise<void> {
  await enqueueTabOperation(tabId, async () => {
    const tab = await chrome.tabs.get(tabId).catch(() => null);
    if (!tab) return;

    const record = getOrCreateRecord(tabId, tab.mutedInfo?.muted === true);
    const res = await sendToTabContent(
      tabId,
      { target: "content", action: "CONTENT_SEEK_BY", deltaSeconds: clampSeekDelta(deltaSeconds) },
      tab.url
    );
    if (res.ok) {
      mergeMediaSnapshot(record, res.media);
      schedulePersistTabRecords();
      scheduleTabsUpdate();
    }
  });
}

async function handleFocusTab(tabId: number): Promise<void> {
  const tab = await chrome.tabs.get(tabId).catch(() => null);
  if (!tab) return;
  await chrome.tabs.update(tabId, { active: true }).catch(() => {});
  if (typeof tab.windowId === "number") {
    await chrome.windows.update(tab.windowId, { focused: true }).catch(() => {});
  }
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
      schedulePersistTabRecords();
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
      scheduleOffscreenIdleCheck();
    }

    try {
      await captureAndApplyGain(tabId, record, tab.url);
      ok = true;
    } catch (error) {
      await applyCaptureFailure(tabId, record, error);
      ok = false;
    }

    schedulePersistTabRecords();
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
      await sendTabsUpdate(true);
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

    case "togglePlayPause": {
      await handleTogglePlayPause(message.tabId);
      return;
    }

    case "seekBy": {
      await handleSeekBy(message.tabId, message.deltaSeconds);
      return;
    }

    case "focusTab": {
      await handleFocusTab(message.tabId);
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
  nextAllowedConnectAt = Date.now() + delayMs;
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
    nextAllowedConnectAt = 0;
    lastSentTabsJson = null;
    connectionState = "connected";
    sendClientMessage({
      type: "hello",
      version: PROTOCOL_VERSION,
      clientId,
      browserName,
    });
    void sendTabsUpdate(true);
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
    lastSentTabsJson = null;
    connectionState = "disconnected";
    serverName = null;
    scheduleReconnect();
  });
}

async function buildPopupStatus(activeTabId: number | null): Promise<PopupStatusResponse> {
  await ensureReady();
  const [audibleTabs, activeTabLookup] = await Promise.all([
    chrome.tabs.query({ audible: true }),
    typeof activeTabId === "number"
      ? chrome.tabs.get(activeTabId).catch(() => null)
      : Promise.resolve(null),
  ]);
  const audibleCount = audibleTabs.length;

  let capturedCount = 0;
  for (const record of tabRecords.values()) {
    if (record.captureState === "active") {
      capturedCount += 1;
    }
  }

  let activeTab: PopupTabStatus | null = null;
  if (activeTabLookup && typeof activeTabLookup.id === "number") {
    const tab = activeTabLookup;
    const record = tabRecords.get(tab.id!);
    activeTab = {
      tabId: tab.id!,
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

  const openTabs = await chrome.tabs.query({});
  const openTabIds = new Set(
    openTabs.map((t) => t.id).filter((id): id is number => typeof id === "number")
  );

  try {
    const sessionData = await chrome.storage.session.get(TAB_RECORDS_SESSION_KEY);
    const savedEntries = sessionData[TAB_RECORDS_SESSION_KEY];
    if (Array.isArray(savedEntries)) {
      for (const entry of savedEntries) {
        if (
          Array.isArray(entry) &&
          typeof entry[0] === "number" &&
          openTabIds.has(entry[0]) &&
          typeof entry[1] === "object" &&
          entry[1] !== null
        ) {
          const rec = entry[1] as TabAudioRecord;
          tabRecords.set(entry[0], {
            gain: clampGain(rec.gain),
            muted: Boolean(rec.muted),
            captureState: rec.captureState ?? "idle",
            errorMessage: rec.errorMessage ?? null,
            hasMedia: rec.hasMedia,
            isPlaying: rec.isPlaying,
            pausedByUser: rec.pausedByUser,
            currentTime: clampMediaSeconds(rec.currentTime),
            duration: clampMediaSeconds(rec.duration),
            mediaTitle: rec.mediaTitle,
            mediaArtist: rec.mediaArtist,
            artworkUrl: rec.artworkUrl,
          });
        }
      }
    }
  } catch {
    // Session storage might be empty on cold start.
  }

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
    if (!openTabIds.has(capturedId)) {
      continue;
    }
    const rec = getOrCreateRecord(capturedId);
    rec.captureState = "active";
    rec.errorMessage = null;
  }

  isReady = true;
  await persistTabRecords();
  if (offscreenAlive && activeSet.size === 0) {
    scheduleOffscreenIdleCheck();
  }
}

function ensureReady(): Promise<void> {
  if (!readyPromise) {
    readyPromise = reconcileStateOnStartup();
  }
  return readyPromise;
}

async function ensureKeepaliveAlarm(): Promise<void> {
  try {
    await chrome.alarms.create(KEEPALIVE_ALARM_NAME, { periodInMinutes: 1.0 });
  } catch {
    // Ignore alarm registration failures in restricted environments.
  }
}

function consumeMuteSuppressionToken(tabId: number): boolean {
  const tokens = suppressMuteTokens.get(tabId);
  if (!tokens || tokens.size === 0) {
    return false;
  }
  const first = tokens.values().next().value;
  if (first !== undefined) {
    tokens.delete(first);
  }
  if (tokens.size === 0) {
    suppressMuteTokens.delete(tabId);
  }
  return true;
}

async function handleTabUpdated(
  tabId: number,
  changeInfo: chrome.tabs.TabChangeInfo,
  tab: chrome.tabs.Tab
): Promise<void> {
  await ensureReady();

  await enqueueTabOperation(tabId, async () => {
    if (!tab.audible && changeInfo.audible !== true && !tabRecords.has(tabId) && !lastSentTabIds.has(tabId)) {
      return;
    }

    const needsFreshTab =
      changeInfo.url !== undefined ||
      changeInfo.status === "complete" ||
      changeInfo.audible !== undefined ||
      changeInfo.mutedInfo !== undefined;

    const liveTab = needsFreshTab
      ? await chrome.tabs.get(tabId).catch(() => null)
      : tab;
    if (!liveTab) return;

    if (changeInfo.url !== undefined) {
      tabFrameInfo.delete(tabId);
      const existingOnNav = tabRecords.get(tabId);
      if (existingOnNav) {
        existingOnNav.hasMedia = false;
        existingOnNav.isPlaying = false;
        existingOnNav.pausedByUser = false;
        existingOnNav.currentTime = null;
        existingOnNav.duration = null;
        existingOnNav.mediaTitle = null;
        existingOnNav.mediaArtist = null;
        existingOnNav.artworkUrl = null;
        const hasAudioOverride =
          existingOnNav.captureState !== "idle" ||
          existingOnNav.muted ||
          Math.abs(existingOnNav.gain - GAIN_UNITY) > 0.0005;
        if (!hasAudioOverride && !liveTab.audible) {
          tabRecords.delete(tabId);
        }
        schedulePersistTabRecords();
      }
    }

    if (changeInfo.mutedInfo?.muted !== undefined && tabRecords.has(tabId)) {
      const reason = changeInfo.mutedInfo.reason;
      if (!consumeMuteSuppressionToken(tabId) && reason !== "extension" && reason !== "capture") {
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
          schedulePersistTabRecords();
          sendTabState(tabId, record);
        }
      }
    }

    // Re-apply 0-click volume/mute after page reload or SPA navigation completes.
    if (changeInfo.status === "complete" && tabRecords.has(tabId)) {
      const record = tabRecords.get(tabId)!;
      if (
        record.captureState === "idle" &&
        (record.muted || Math.abs(record.gain - GAIN_UNITY) > 0.0005) &&
        liveTab.url &&
        isCapturableTabUrl(liveTab.url)
      ) {
        const reapplied = await sendToTabContent(
          tabId,
          {
            target: "content",
            action: "CONTENT_SET_VOLUME",
            gain: Math.min(GAIN_UNITY, record.gain),
            muted: record.muted,
          },
          liveTab.url
        );
        if (reapplied.ok && mergeMediaSnapshot(record, reapplied.media)) {
          schedulePersistTabRecords();
          scheduleTabsUpdate();
        }
      }
    }

    if (
      changeInfo.audible === true &&
      liveTab.url &&
      isCapturableTabUrl(liveTab.url) &&
      !pendingMediaProbes.has(tabId)
    ) {
      pendingMediaProbes.add(tabId);
      try {
        const res = await sendToTabContent(
          tabId,
          { target: "content", action: "CONTENT_QUERY_MEDIA" },
          liveTab.url
        );
        if (res.ok) {
          const rec = getOrCreateRecord(tabId, liveTab.mutedInfo?.muted === true);
          if (mergeMediaSnapshot(rec, res.media)) {
            schedulePersistTabRecords();
          }
          scheduleTabsUpdate();
        }
      } finally {
        pendingMediaProbes.delete(tabId);
      }
    }
  });

  if (tab.audible || changeInfo.audible !== undefined || tabRecords.has(tabId) || lastSentTabIds.has(tabId)) {
    scheduleTabsUpdate();
  }
}

async function handleTabRemoved(tabId: number): Promise<void> {
  pendingVolumeByTab.delete(tabId);
  bumpTabGeneration(tabId);
  tabFrameInfo.delete(tabId);
  suppressMuteTokens.delete(tabId);
  pendingMediaProbes.delete(tabId);
  await ensureReady();

  await enqueueTabOperation(tabId, async () => {
    const prev = tabRecords.get(tabId);
    const hadRecord = tabRecords.delete(tabId);
    const wasBroadcasted = lastSentTabIds.delete(tabId);
    if (hadRecord) {
      schedulePersistTabRecords();
    }
    if (prev?.captureState === "active" && (await hasOffscreenDocument())) {
      await sendToOffscreen({
        target: "offscreen",
        action: "RELEASE_TAB",
        tabId,
      });
      scheduleOffscreenIdleCheck();
    }
    if (hadRecord || wasBroadcasted) {
      scheduleTabsUpdate();
    }
  });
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
  if (
    (!ws || ws.readyState === WebSocket.CLOSED) &&
    reconnectTimer === null &&
    Date.now() >= nextAllowedConnectAt
  ) {
    void connectWebSocket();
  }
});

chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  const relevantChange =
    changeInfo.audible !== undefined ||
    changeInfo.title !== undefined ||
    changeInfo.favIconUrl !== undefined ||
    changeInfo.mutedInfo !== undefined ||
    changeInfo.url !== undefined ||
    changeInfo.status === "complete";

  if (!relevantChange) {
    return;
  }
  if (
    isReady &&
    !tab.audible &&
    changeInfo.audible !== true &&
    !tabRecords.has(tabId) &&
    !lastSentTabIds.has(tabId)
  ) {
    return;
  }
  void handleTabUpdated(tabId, changeInfo, tab);
});

chrome.tabs.onRemoved.addListener((tabId) => {
  void handleTabRemoved(tabId);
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
        .then(() =>
          enqueueTabOperation(message.tabId, async () => {
            const liveTab = await chrome.tabs.get(message.tabId).catch(() => null);
            const record = tabRecords.get(message.tabId);
            if (!liveTab || !record || record.captureState !== "active") {
              return;
            }
            const offscreenCheck = await sendToOffscreen({
              target: "offscreen",
              action: "GET_CAPTURED_TABS",
            });
            if (offscreenCheck.ok && offscreenCheck.capturedTabIds?.includes(message.tabId)) {
              return;
            }
            record.captureState = "idle";
            record.errorMessage = null;
            schedulePersistTabRecords();
            scheduleOffscreenIdleCheck();
            sendTabState(message.tabId, record);
            scheduleTabsUpdate();
          })
        )
        .then(() => sendResponse({ ok: true }))
        .catch(() => sendResponse({ ok: false }));
      return true;
    }

    case "CONTENT_MEDIA_STATE": {
      const senderTabId = sender.tab?.id;
      const senderFrameId = typeof sender.frameId === "number" ? sender.frameId : 0;
      if (typeof senderTabId !== "number") {
        sendResponse({ ok: false });
        return false;
      }
      recordFrameMedia(senderTabId, senderFrameId, message.media);
      void ensureReady()
        .then(() =>
          enqueueTabOperation(senderTabId, async () => {
            const liveTab = await chrome.tabs.get(senderTabId).catch(() => null);
            if (!liveTab) return;

            const bestFrame = chooseBestKnownFrameId(senderTabId);
            if (bestFrame !== null && bestFrame !== senderFrameId && !message.media.hasMedia) {
              return;
            }

            const existing = tabRecords.get(senderTabId);
            if (!existing && !message.media.hasMedia && !liveTab.audible) {
              return;
            }
            const record = getOrCreateRecord(senderTabId, liveTab.mutedInfo?.muted === true);
            const structuralChanged = mergeMediaSnapshot(record, message.media);
            if (structuralChanged) {
              schedulePersistTabRecords();
            }
            scheduleTabsUpdate();
          })
        )
        .then(() => sendResponse({ ok: true }))
        .catch(() => sendResponse({ ok: false }));
      return true;
    }
  }
});

void ensureKeepaliveAlarm();
void connectWebSocket();
