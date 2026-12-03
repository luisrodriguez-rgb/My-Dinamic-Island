import {
  GAIN_MAX,
  GAIN_MIN,
  GAIN_UNITY,
  SEEK_MAX_ABS_SEC,
  type ServerMessage,
  type TabCaptureState,
  type WireTab,
} from "./protocol";

export interface TabAudioRecord {
  gain: number;
  muted: boolean;
  captureState: TabCaptureState;
  errorMessage: string | null;
  hasMedia?: boolean;
  isPlaying?: boolean;
  pausedByUser?: boolean;
  currentTime?: number | null;
  duration?: number | null;
  mediaTitle?: string | null;
  mediaArtist?: string | null;
  artworkUrl?: string | null;
}

export interface TabSnapshotInput {
  id?: number;
  windowId?: number;
  title?: string;
  url?: string;
  favIconUrl?: string;
  audible?: boolean;
  mutedInfo?: {
    muted?: boolean;
  };
}

const BACKOFF_SCHEDULE_MS = [1000, 2000, 4000, 8000, 15000] as const;
const GAIN_EPSILON = 0.0005;
const MAX_HTTPS_FAVICON_CHARS = 2048;
const MAX_DATA_FAVICON_CHARS = 65536;
const ALLOWED_DATA_IMAGE_PREFIXES = [
  "data:image/png;",
  "data:image/jpeg;",
  "data:image/jpg;",
  "data:image/webp;",
  "data:image/gif;",
  "data:image/x-icon;",
  "data:image/vnd.microsoft.icon;",
] as const;

/**
 * Sanitizes a tab favicon or artwork URL to prevent oversized WebSocket payloads and unsafe schemes/SSRF.
 */
export function sanitizeFaviconUrl(raw?: string | null): string | null {
  if (typeof raw !== "string") {
    return null;
  }
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    return null;
  }
  const lower = trimmed.toLowerCase();
  if (lower.startsWith("data:")) {
    if (trimmed.length > MAX_DATA_FAVICON_CHARS) {
      return null;
    }
    return ALLOWED_DATA_IMAGE_PREFIXES.some((prefix) => lower.startsWith(prefix)) ? trimmed : null;
  }
  if (!lower.startsWith("https://") || trimmed.length > MAX_HTTPS_FAVICON_CHARS) {
    return null;
  }
  try {
    const parsed = new URL(trimmed);
    const host = parsed.hostname.toLowerCase().replace(/\.$/, "");
    if (
      parsed.protocol !== "https:" ||
      host.length === 0 ||
      host === "localhost" ||
      host.endsWith(".local") ||
      host.endsWith(".localhost")
    ) {
      return null;
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

/**
 * Clamps gain to [0.0, 2.0], falling back to unity (1.0) for non-finite inputs.
 */
export function clampGain(value: number): number {
  if (!Number.isFinite(value)) {
    return GAIN_UNITY;
  }
  return Math.min(GAIN_MAX, Math.max(GAIN_MIN, value));
}

/**
 * Clamps seek deltas in seconds to [-300, 300], returning 0 for non-finite values.
 */
export function clampSeekDelta(value: number): number {
  if (!Number.isFinite(value)) {
    return 0;
  }
  return Math.min(SEEK_MAX_ABS_SEC, Math.max(-SEEK_MAX_ABS_SEC, value));
}

/**
 * Computes effective linear gain passed to Web Audio GainNode.
 */
export function computeEffectiveGain(gain: number, muted: boolean): number {
  return muted ? GAIN_MIN : clampGain(gain);
}

/**
 * Exponential reconnect backoff sequence: 1s, 2s, 4s, 8s, capped at 15s.
 */
export function nextBackoffMs(attempt: number): number {
  if (!Number.isFinite(attempt) || attempt <= 0) {
    return BACKOFF_SCHEDULE_MS[0];
  }
  const index = Math.min(BACKOFF_SCHEDULE_MS.length - 1, Math.floor(attempt));
  return BACKOFF_SCHEDULE_MS[index];
}

/**
 * Tracks tabs that are currently audible, hold active/pending/modified audio state, or host active/paused media.
 */
export function shouldTrackTab(
  tab: { audible?: boolean },
  state?: TabAudioRecord
): boolean {
  if (tab.audible === true) {
    return true;
  }
  if (!state) {
    return false;
  }
  return (
    state.captureState !== "idle" ||
    state.muted ||
    state.hasMedia === true ||
    state.pausedByUser === true ||
    Math.abs(clampGain(state.gain) - GAIN_UNITY) > GAIN_EPSILON
  );
}

/**
 * Merges browser tab metadata with local capture/gain/media state into sorted WireTab snapshots.
 */
export function mergeWireTabs(
  tabs: readonly TabSnapshotInput[],
  stateByTabId: ReadonlyMap<number, TabAudioRecord>,
  renderedFavicons?: ReadonlyMap<string, string>
): WireTab[] {
  const result: WireTab[] = [];

  for (const tab of tabs) {
    if (typeof tab.id !== "number" || !Number.isInteger(tab.id) || tab.id < 0) {
      continue;
    }
    const state = stateByTabId.get(tab.id);
    if (!shouldTrackTab(tab, state)) {
      continue;
    }

    const title =
      typeof tab.title === "string" && tab.title.trim().length > 0
        ? tab.title
        : tab.url ?? `Tab ${tab.id}`;

    const rawFavicon = typeof tab.favIconUrl === "string" ? tab.favIconUrl.trim() : "";
    const cachedFavicon = rawFavicon ? renderedFavicons?.get(rawFavicon) : undefined;
    const favIconUrl = sanitizeFaviconUrl(cachedFavicon ?? tab.favIconUrl);

    const rawArtwork = typeof state?.artworkUrl === "string" ? state.artworkUrl.trim() : "";
    const cachedArtwork = rawArtwork ? renderedFavicons?.get(rawArtwork) : undefined;
    const artworkUrl = sanitizeFaviconUrl(cachedArtwork ?? state?.artworkUrl);

    result.push({
      tabId: tab.id,
      windowId: typeof tab.windowId === "number" ? tab.windowId : null,
      title,
      url: typeof tab.url === "string" ? tab.url : null,
      favIconUrl,
      audible: tab.audible === true,
      gain: clampGain(state?.gain ?? GAIN_UNITY),
      muted: state?.muted ?? tab.mutedInfo?.muted === true,
      captureState: state?.captureState ?? "idle",
      errorMessage: state?.errorMessage ?? null,
      isPlaying: state?.isPlaying ?? (tab.audible === true ? true : null),
      hasMedia: state?.hasMedia ?? (tab.audible === true ? true : null),
      currentTime: typeof state?.currentTime === "number" ? state.currentTime : null,
      duration: typeof state?.duration === "number" ? state.duration : null,
      mediaTitle: state?.mediaTitle ?? null,
      mediaArtist: state?.mediaArtist ?? null,
      artworkUrl,
    });
  }

  result.sort((a, b) => (a.windowId ?? 0) - (b.windowId ?? 0) || a.tabId - b.tabId);
  return result;
}

/**
 * Parses and validates an incoming WebSocket JSON frame from the macOS app.
 */
export function parseServerMessage(raw: string): ServerMessage | null {
  if (typeof raw !== "string" || raw.length === 0) {
    return null;
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }

  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    return null;
  }

  const obj = parsed as Record<string, unknown>;
  const discriminator =
    typeof obj.action === "string"
      ? obj.action
      : typeof obj.type === "string"
        ? obj.type
        : null;

  switch (discriminator) {
    case "welcome": {
      if (
        typeof obj.version === "number" &&
        Number.isInteger(obj.version) &&
        typeof obj.serverName === "string"
      ) {
        return {
          type: "welcome",
          version: obj.version,
          serverName: obj.serverName,
        };
      }
      return null;
    }

    case "setVolume": {
      if (
        typeof obj.tabId === "number" &&
        Number.isInteger(obj.tabId) &&
        typeof obj.gain === "number" &&
        Number.isFinite(obj.gain)
      ) {
        return {
          action: "setVolume",
          tabId: obj.tabId,
          gain: clampGain(obj.gain),
        };
      }
      return null;
    }

    case "setMute": {
      if (
        typeof obj.tabId === "number" &&
        Number.isInteger(obj.tabId) &&
        typeof obj.muted === "boolean"
      ) {
        return {
          action: "setMute",
          tabId: obj.tabId,
          muted: obj.muted,
        };
      }
      return null;
    }

    case "resetTab": {
      if (typeof obj.tabId === "number" && Number.isInteger(obj.tabId)) {
        return {
          action: "resetTab",
          tabId: obj.tabId,
        };
      }
      return null;
    }

    case "togglePlayPause": {
      if (typeof obj.tabId === "number" && Number.isInteger(obj.tabId)) {
        return {
          action: "togglePlayPause",
          tabId: obj.tabId,
        };
      }
      return null;
    }

    case "seekBy": {
      if (
        typeof obj.tabId === "number" &&
        Number.isInteger(obj.tabId) &&
        typeof obj.deltaSeconds === "number" &&
        Number.isFinite(obj.deltaSeconds)
      ) {
        return {
          action: "seekBy",
          tabId: obj.tabId,
          deltaSeconds: clampSeekDelta(obj.deltaSeconds),
        };
      }
      return null;
    }

    case "focusTab": {
      if (typeof obj.tabId === "number" && Number.isInteger(obj.tabId)) {
        return {
          action: "focusTab",
          tabId: obj.tabId,
        };
      }
      return null;
    }

    case "requestSync": {
      return { action: "requestSync" };
    }

    case "ping": {
      if (typeof obj.timestamp === "number" && Number.isFinite(obj.timestamp)) {
        return {
          action: "ping",
          timestamp: Math.trunc(obj.timestamp),
        };
      }
      return null;
    }

    default:
      return null;
  }
}

/**
 * Infers the Chromium browser product name from User-Agent / brand hints.
 */
export function detectBrowserName(
  userAgent: string,
  brands?: ReadonlyArray<{ brand: string }>
): string {
  if (brands) {
    for (const entry of brands) {
      const lower = entry.brand.toLowerCase();
      if (lower.includes("brave")) return "Brave";
      if (lower.includes("arc")) return "Arc";
      if (lower.includes("edge")) return "Edge";
      if (lower.includes("opera")) return "Opera";
      if (lower.includes("vivaldi")) return "Vivaldi";
    }
  }

  if (userAgent.includes("Edg/")) return "Edge";
  if (userAgent.includes("Brave")) return "Brave";
  if (userAgent.includes("Arc")) return "Arc";
  if (userAgent.includes("Vivaldi")) return "Vivaldi";
  if (userAgent.includes("OPR/")) return "Opera";
  if (userAgent.includes("Chrome/")) return "Chrome";
  return "Chromium";
}

/**
 * Checks whether a tabCapture error requires user gesture invocation via popup.
 */
export function isGestureRequiredError(error: unknown): boolean {
  const message =
    error instanceof Error
      ? error.message
      : typeof error === "string"
        ? error
        : String(error);
  const lower = message.toLowerCase();
  return (
    lower.includes("extension has not been invoked") ||
    lower.includes("user gesture") ||
    lower.includes("activetab")
  );
}

/**
 * Checks whether a URL is eligible for MV3 tabCapture (excludes internal browser schemes).
 */
export function isCapturableTabUrl(url?: string | null): boolean {
  if (!url) {
    return true;
  }
  const lower = url.toLowerCase();
  return !(
    lower.startsWith("chrome://") ||
    lower.startsWith("chrome-extension://") ||
    lower.startsWith("edge://") ||
    lower.startsWith("brave://") ||
    lower.startsWith("arc://") ||
    lower.startsWith("devtools://") ||
    lower.startsWith("about:")
  );
}
