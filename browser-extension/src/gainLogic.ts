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

export const MAX_MEDIA_SECONDS = 31_536_000; // 365 days

const BACKOFF_SCHEDULE_MS = [1000, 2000, 4000, 8000, 15000, 30000] as const;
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

function isNumericOrHexToken(token: string): boolean {
  if (token.length === 0) return false;
  const lower = token.toLowerCase();
  if (lower.startsWith("0x")) {
    return /^0x[0-9a-f]+$/.test(lower);
  }
  return /^[0-9]+$/.test(lower);
}

function isDisallowedIPv4Uint32(ip: number): boolean {
  const u = ip >>> 0;
  // 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8
  if ((u & 0xff000000) >>> 0 === 0x00000000) return true;
  if ((u & 0xff000000) >>> 0 === 0x0a000000) return true;
  if ((u & 0xffc00000) >>> 0 === 0x64400000) return true;
  if ((u & 0xff000000) >>> 0 === 0x7f000000) return true;
  // 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.168.0.0/16
  if ((u & 0xffff0000) >>> 0 === 0xa9fe0000) return true;
  if ((u & 0xfff00000) >>> 0 === 0xac100000) return true;
  if ((u & 0xffffff00) >>> 0 === 0xc0000000) return true;
  if ((u & 0xffffff00) >>> 0 === 0xc0000200) return true;
  if ((u & 0xffff0000) >>> 0 === 0xc0a80000) return true;
  // 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24
  if ((u & 0xfffe0000) >>> 0 === 0xc6120000) return true;
  if ((u & 0xffffff00) >>> 0 === 0xc6336400) return true;
  if ((u & 0xffffff00) >>> 0 === 0xcb007100) return true;
  // 224.0.0.0/4+ (multicast, reserved, broadcast)
  if (u >= 0xe0000000) return true;
  return false;
}

function parseStrictDecimalIPv4(host: string): number | null {
  const parts = host.split(".");
  if (parts.length !== 4) return null;
  let value = 0;
  for (const part of parts) {
    if (!/^(0|[1-9][0-9]{0,2})$/.test(part)) {
      return null;
    }
    const octet = Number(part);
    if (octet < 0 || octet > 255) {
      return null;
    }
    value = ((value << 8) | octet) >>> 0;
  }
  return value >>> 0;
}

function parseIPv6Groups(rawHost: string): number[] | null {
  if (!rawHost.includes(":")) return null;
  const zoneIdx = rawHost.indexOf("%");
  const clean = zoneIdx >= 0 ? rawHost.slice(0, zoneIdx) : rawHost;
  const doubleColonParts = clean.split("::");
  if (doubleColonParts.length > 2) return null;

  const parseSegment = (segment: string): number[] | null => {
    if (segment === "") return [];
    const tokens = segment.split(":");
    const out: number[] = [];
    for (let i = 0; i < tokens.length; i += 1) {
      const token = tokens[i];
      if (token.includes(".")) {
        if (i !== tokens.length - 1) return null;
        const ipv4 = parseStrictDecimalIPv4(token);
        if (ipv4 === null) return null;
        out.push((ipv4 >>> 16) & 0xffff, ipv4 & 0xffff);
      } else {
        if (!/^[0-9a-f]{1,4}$/i.test(token)) return null;
        out.push(Number.parseInt(token, 16));
      }
    }
    return out;
  };

  const head = parseSegment(doubleColonParts[0]);
  if (head === null) return null;

  if (doubleColonParts.length === 1) {
    return head.length === 8 ? head : null;
  }

  const tail = parseSegment(doubleColonParts[1]);
  if (tail === null) return null;
  const missing = 8 - (head.length + tail.length);
  if (missing < 1) return null;
  return [...head, ...new Array<number>(missing).fill(0), ...tail];
}

function isDisallowedIPv6(groups: number[]): boolean {
  // :: and ::1
  const firstSevenZero =
    groups[0] === 0 &&
    groups[1] === 0 &&
    groups[2] === 0 &&
    groups[3] === 0 &&
    groups[4] === 0 &&
    groups[5] === 0 &&
    groups[6] === 0;
  if (firstSevenZero && (groups[7] === 0 || groups[7] === 1)) {
    return true;
  }
  // ULA fc00::/7
  if ((groups[0] & 0xfe00) === 0xfc00) {
    return true;
  }
  // Link-local fe80::/10
  if ((groups[0] & 0xffc0) === 0xfe80) {
    return true;
  }
  // Multicast ff00::/8
  if ((groups[0] & 0xff00) === 0xff00) {
    return true;
  }
  // IPv4-mapped ::ffff:0:0/96 or IPv4-compatible ::/96
  const firstFiveZero =
    groups[0] === 0 &&
    groups[1] === 0 &&
    groups[2] === 0 &&
    groups[3] === 0 &&
    groups[4] === 0;
  if (firstFiveZero && (groups[5] === 0xffff || groups[5] === 0x0000)) {
    const embeddedIPv4 = (((groups[6] & 0xffff) << 16) | (groups[7] & 0xffff)) >>> 0;
    return isDisallowedIPv4Uint32(embeddedIPv4);
  }
  return false;
}

/**
 * Verifies a URL uses HTTPS with a public, non-local, non-private host or IP literal.
 */
export function isPublicHttpsUrl(rawUrl: string): boolean {
  if (typeof rawUrl !== "string") return false;
  const trimmed = rawUrl.trim();
  if (trimmed.length === 0 || trimmed.length > MAX_HTTPS_FAVICON_CHARS) {
    return false;
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return false;
  }
  if (parsed.protocol !== "https:" || parsed.username !== "" || parsed.password !== "") {
    return false;
  }
  let host = parsed.hostname.toLowerCase().replace(/\.+$/, "");
  if (host.length === 0) return false;

  if (host.startsWith("[") && host.endsWith("]")) {
    host = host.slice(1, -1);
  }

  if (host === "localhost" || host.endsWith(".local") || host.endsWith(".localhost")) {
    return false;
  }

  const ipv6Groups = parseIPv6Groups(host);
  if (ipv6Groups !== null) {
    return !isDisallowedIPv6(ipv6Groups);
  }
  if (host.includes(":")) {
    return false;
  }

  const ipv4 = parseStrictDecimalIPv4(host);
  if (ipv4 !== null) {
    return !isDisallowedIPv4Uint32(ipv4);
  }

  const labels = host.split(".");
  if (labels.length <= 1) {
    return false;
  }
  if (isNumericOrHexToken(labels[labels.length - 1]) || labels.every(isNumericOrHexToken)) {
    return false;
  }
  return true;
}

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
  const headLower = trimmed.slice(0, 40).toLowerCase();
  if (headLower.startsWith("data:")) {
    if (trimmed.length > MAX_DATA_FAVICON_CHARS) {
      return null;
    }
    return ALLOWED_DATA_IMAGE_PREFIXES.some((prefix) => headLower.startsWith(prefix)) ? trimmed : null;
  }
  if (!headLower.startsWith("https://") || !isPublicHttpsUrl(trimmed)) {
    return null;
  }
  try {
    return new URL(trimmed).toString();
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
 * Clamps media timestamps/durations to [0, 31_536_000], returning null for negative or non-finite inputs.
 */
export function clampMediaSeconds(value?: number | null): number | null {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) {
    return null;
  }
  return Math.min(MAX_MEDIA_SECONDS, value);
}

/**
 * Computes effective linear gain passed to Web Audio GainNode.
 */
export function computeEffectiveGain(gain: number, muted: boolean): number {
  return muted ? GAIN_MIN : clampGain(gain);
}

/**
 * Exponential reconnect backoff sequence: 1s, 2s, 4s, 8s, 15s, capped at 30s.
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
    const favIconUrl = cachedFavicon ?? sanitizeFaviconUrl(tab.favIconUrl);

    const rawArtwork = typeof state?.artworkUrl === "string" ? state.artworkUrl.trim() : "";
    const cachedArtwork = rawArtwork ? renderedFavicons?.get(rawArtwork) : undefined;
    const artworkUrl = cachedArtwork ?? sanitizeFaviconUrl(state?.artworkUrl);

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
      hasMedia: state?.hasMedia ?? null,
      currentTime: clampMediaSeconds(state?.currentTime),
      duration: clampMediaSeconds(state?.duration),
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

export interface MediaElementDescriptor {
  hasSrcObject: boolean;
  duration: number;
  paused: boolean;
  hasMediaSession: boolean;
}

/**
 * Determines whether an HTMLMediaElement represents controllable media (video/music/podcast)
 * rather than a live WebRTC call stream (e.g. Google Meet) or a short notification chime.
 */
export function isControllableMediaDescriptor(desc: MediaElementDescriptor): boolean {
  if (desc.hasSrcObject) {
    return false;
  }
  if (
    Number.isFinite(desc.duration) &&
    desc.duration > 0 &&
    desc.duration < 5.0 &&
    !desc.hasMediaSession
  ) {
    return false;
  }
  return true;
}

/**
 * Checks whether a URL is eligible for MV3 tabCapture / script injection (excludes internal schemes).
 */
export function isCapturableTabUrl(url?: string | null): boolean {
  if (!url) {
    return true;
  }
  const lower = url.toLowerCase();
  return !(
    lower.startsWith("chrome://") ||
    lower.startsWith("chrome-extension://") ||
    lower.startsWith("chrome-untrusted://") ||
    lower.startsWith("chrome-search://") ||
    lower.startsWith("edge://") ||
    lower.startsWith("brave://") ||
    lower.startsWith("arc://") ||
    lower.startsWith("vivaldi://") ||
    lower.startsWith("opera://") ||
    lower.startsWith("devtools://") ||
    lower.startsWith("about:") ||
    lower.startsWith("file://") ||
    lower.startsWith("view-source:")
  );
}
