import { clampMediaSeconds, isControllableMediaDescriptor } from "./gainLogic";
import type {
  ContentMediaSnapshot,
  ContentRequest,
  ContentResponse,
} from "./protocol";

const MAX_SHADOW_DEPTH = 2;
const MAX_SHADOW_SCAN_NODES = 1500;
const PROGRESS_REPORT_INTERVAL_MS = 2000;

let hasVolumeOverride = false;
let desiredGain = 1.0;
let desiredMuted = false;
let everHadAudibleMedia = false;
let lastProgressSentAt = 0;
const trackedMedia = new Set<HTMLMediaElement>();

function isContentRequest(message: unknown): message is ContentRequest {
  return (
    typeof message === "object" &&
    message !== null &&
    (message as { target?: unknown }).target === "content"
  );
}

function trackMediaFromEvent(event: Event): HTMLMediaElement | null {
  const pathTarget = typeof event.composedPath === "function" ? event.composedPath()[0] : null;
  const candidate = pathTarget ?? event.target;
  if (candidate instanceof HTMLMediaElement) {
    trackedMedia.add(candidate);
    return candidate;
  }
  return null;
}

function collectShadowMediaBounded(root: Document | ShadowRoot): HTMLMediaElement[] {
  const found: HTMLMediaElement[] = [];
  const queue: Array<{ root: Document | ShadowRoot; depth: number }> = [{ root, depth: 0 }];
  let scannedNodes = 0;

  while (queue.length > 0 && scannedNodes < MAX_SHADOW_SCAN_NODES) {
    const current = queue.shift()!;
    for (const node of current.root.querySelectorAll("video, audio")) {
      if (node instanceof HTMLMediaElement) {
        found.push(node);
      }
    }
    if (current.depth >= MAX_SHADOW_DEPTH) {
      continue;
    }
    const walker = document.createTreeWalker(current.root, NodeFilter.SHOW_ELEMENT);
    let node = walker.nextNode();
    while (node && scannedNodes < MAX_SHADOW_SCAN_NODES) {
      scannedNodes += 1;
      if (node instanceof Element && node.tagName.includes("-") && node.shadowRoot) {
        queue.push({ root: node.shadowRoot, depth: current.depth + 1 });
      }
      node = walker.nextNode();
    }
  }
  return found;
}

function collectMediaElements(searchShadowIfEmpty = false): HTMLMediaElement[] {
  const dedup = new Set<HTMLMediaElement>();
  for (const el of trackedMedia) {
    if (!el.isConnected) {
      trackedMedia.delete(el);
    } else {
      dedup.add(el);
    }
  }
  for (const node of document.querySelectorAll("video, audio")) {
    if (node instanceof HTMLMediaElement) {
      trackedMedia.add(node);
      dedup.add(node);
    }
  }
  if (dedup.size === 0 && searchShadowIfEmpty) {
    for (const el of collectShadowMediaBounded(document)) {
      trackedMedia.add(el);
      dedup.add(el);
    }
  }
  return Array.from(dedup);
}

function hasMediaSessionTitle(): boolean {
  if (typeof navigator === "undefined") {
    return false;
  }
  const title = navigator.mediaSession?.metadata?.title;
  return typeof title === "string" && title.trim().length > 0;
}

function isControllableMediaElement(el: HTMLMediaElement, hasMediaSession: boolean): boolean {
  if (
    !isControllableMediaDescriptor({
      hasSrcObject: el.srcObject != null,
      duration: el.duration,
      paused: el.paused,
      hasMediaSession,
    })
  ) {
    return false;
  }
  if (hasVolumeOverride || everHadAudibleMedia) {
    return true;
  }
  if (!el.muted && el.volume > 0.001) {
    return true;
  }
  // Ignore silent muted autoplay background <video> loops (GIF-like banners).
  if (typeof navigator !== "undefined" && navigator.mediaSession?.playbackState === "playing") {
    return true;
  }
  return false;
}

function scoreElement(el: HTMLMediaElement): number {
  let score = 0;
  if (!el.paused && !el.ended) {
    score += 1000;
  }
  if (!el.muted && el.volume > 0.001) {
    score += 200;
  }
  if (el.readyState >= 2) {
    score += 100;
  }
  if (el instanceof HTMLVideoElement) {
    if (!el.hidden && el.videoWidth > 0 && el.videoHeight > 0) {
      score += 50;
    }
  } else if (!el.hidden) {
    score += 25;
  }
  if (Number.isFinite(el.duration) && el.duration > 0) {
    score += 20;
  }
  if (el.currentTime > 0) {
    score += 10;
  }
  return score;
}

function pickPrimaryMediaElement(
  includeSilentFallback = false,
  precollected?: HTMLMediaElement[]
): HTMLMediaElement | null {
  const all = precollected ?? collectMediaElements(includeSilentFallback);
  if (all.length === 0) {
    return null;
  }
  const hasMediaSession = hasMediaSessionTitle();
  const nonCallElements: HTMLMediaElement[] = [];
  const candidates: HTMLMediaElement[] = [];
  for (const el of all) {
    const controllableDesc = isControllableMediaDescriptor({
      hasSrcObject: el.srcObject != null,
      duration: el.duration,
      paused: el.paused,
      hasMediaSession,
    });
    if (!controllableDesc) {
      continue;
    }
    nonCallElements.push(el);
    if (isControllableMediaElement(el, hasMediaSession)) {
      candidates.push(el);
    }
  }
  const pool = candidates.length > 0 ? candidates : (includeSilentFallback ? nonCallElements : []);
  if (pool.length === 0) {
    return null;
  }

  let best = pool[0];
  let bestScore = pool.length > 1 ? scoreElement(best) : 0;
  for (let i = 1; i < pool.length; i += 1) {
    const candidate = pool[i];
    const candidateScore = scoreElement(candidate);
    if (candidateScore > bestScore) {
      best = candidate;
      bestScore = candidateScore;
    }
  }
  return best;
}

function applyVolumeToElements(elements?: HTMLMediaElement[]): void {
  if (!hasVolumeOverride) {
    return;
  }
  const clamped = Math.min(1.0, Math.max(0.0, desiredGain));
  const list = elements ?? collectMediaElements(false);
  for (const el of list) {
    try {
      if (Math.abs(el.volume - clamped) > 0.001) {
        el.volume = clamped;
      }
      if (el.muted !== desiredMuted) {
        el.muted = desiredMuted;
      }
    } catch {
      // Ignore read-only/detached media elements.
    }
  }
}

function buildMediaSnapshot(
  includeSilentFallback = false,
  precollected?: HTMLMediaElement[],
  primaryOverride?: HTMLMediaElement | null
): ContentMediaSnapshot {
  const primary =
    primaryOverride !== undefined
      ? primaryOverride
      : pickPrimaryMediaElement(includeSilentFallback, precollected);
  const msMeta = typeof navigator !== "undefined" ? navigator.mediaSession?.metadata : null;
  const rawTitle = typeof msMeta?.title === "string" ? msMeta.title.trim() : "";
  const rawArtist = typeof msMeta?.artist === "string" ? msMeta.artist.trim() : "";
  const artwork = Array.isArray(msMeta?.artwork) && msMeta.artwork.length > 0
    ? msMeta.artwork[msMeta.artwork.length - 1]?.src ?? msMeta.artwork[0]?.src ?? null
    : null;

  if (!primary) {
    return {
      hasMedia: false,
      isPlaying: false,
      currentTime: null,
      duration: null,
      mediaTitle: rawTitle || null,
      mediaArtist: rawArtist || null,
      artworkUrl: typeof artwork === "string" ? artwork : null,
    };
  }

  if (!primary.muted && primary.volume > 0.001) {
    everHadAudibleMedia = true;
  }

  const currentTime = clampMediaSeconds(primary.currentTime);
  const duration = primary.duration > 0 ? clampMediaSeconds(primary.duration) : null;

  return {
    hasMedia: true,
    isPlaying: !primary.paused && !primary.ended,
    currentTime,
    duration,
    mediaTitle: rawTitle || null,
    mediaArtist: rawArtist || null,
    artworkUrl: typeof artwork === "string" ? artwork : null,
  };
}

function notifyBackgroundMediaState(force = false, snapshotOverride?: ContentMediaSnapshot): void {
  const snapshot = snapshotOverride ?? buildMediaSnapshot(false);
  if (!snapshot.hasMedia && !force) {
    return;
  }
  chrome.runtime
    .sendMessage({
      target: "background",
      action: "CONTENT_MEDIA_STATE",
      media: snapshot,
    })
    .catch(() => {});
}

async function handleContentRequest(request: ContentRequest): Promise<ContentResponse> {
  switch (request.action) {
    case "CONTENT_SET_VOLUME": {
      const clamped = Number.isFinite(request.gain)
        ? Math.min(1.0, Math.max(0.0, request.gain))
        : 1.0;
      desiredGain = clamped;
      desiredMuted = Boolean(request.muted);
      hasVolumeOverride = Math.abs(clamped - 1.0) > 0.0005 || desiredMuted;
      const elements = collectMediaElements(true);
      let appliedCount = 0;
      for (const el of elements) {
        try {
          el.volume = clamped;
          el.muted = desiredMuted;
          appliedCount += 1;
        } catch {
          // Ignore detached media elements.
        }
      }
      return {
        ok: true,
        media: buildMediaSnapshot(false, elements),
        hasVolumeTarget: appliedCount > 0,
      };
    }

    case "CONTENT_TOGGLE_PLAY_PAUSE": {
      const elements = collectMediaElements(true);
      const primary = pickPrimaryMediaElement(true, elements);
      if (!primary) {
        return { ok: false, error: "No media element found in frame." };
      }
      if (primary.paused || primary.ended) {
        await primary.play();
      } else {
        primary.pause();
      }
      const snapshot = buildMediaSnapshot(true, elements, primary);
      notifyBackgroundMediaState(true, snapshot);
      return { ok: true, media: snapshot };
    }

    case "CONTENT_SEEK_BY": {
      const elements = collectMediaElements(true);
      const primary = pickPrimaryMediaElement(true, elements);
      if (!primary) {
        return { ok: false, error: "No media element found in frame." };
      }
      const delta = Number.isFinite(request.deltaSeconds) ? request.deltaSeconds : 0;
      const current = Number.isFinite(primary.currentTime) ? primary.currentTime : 0;
      let target = Math.max(0, current + delta);
      if (Number.isFinite(primary.duration) && primary.duration > 0) {
        target = Math.min(primary.duration, target);
      }
      primary.currentTime = target;
      const snapshot = buildMediaSnapshot(true, elements, primary);
      notifyBackgroundMediaState(true, snapshot);
      return { ok: true, media: snapshot };
    }

    case "CONTENT_QUERY_MEDIA": {
      const elements = collectMediaElements(true);
      return { ok: true, media: buildMediaSnapshot(false, elements) };
    }
  }
}

document.addEventListener(
  "play",
  (event) => {
    const target = trackMediaFromEvent(event);
    const elements = collectMediaElements(false);
    applyVolumeToElements(elements);
    notifyBackgroundMediaState(false, buildMediaSnapshot(false, elements, target ?? undefined));
  },
  true
);

document.addEventListener(
  "loadedmetadata",
  (event) => {
    const target = trackMediaFromEvent(event);
    const elements = collectMediaElements(false);
    applyVolumeToElements(elements);
    notifyBackgroundMediaState(false, buildMediaSnapshot(false, elements, target ?? undefined));
  },
  true
);

document.addEventListener(
  "pause",
  (event) => {
    const target = trackMediaFromEvent(event);
    const elements = collectMediaElements(false);
    notifyBackgroundMediaState(false, buildMediaSnapshot(false, elements, target ?? undefined));
  },
  true
);

document.addEventListener(
  "ended",
  (event) => {
    const target = trackMediaFromEvent(event);
    const elements = collectMediaElements(false);
    notifyBackgroundMediaState(false, buildMediaSnapshot(false, elements, target ?? undefined));
  },
  true
);

document.addEventListener(
  "timeupdate",
  (event) => {
    const now = Date.now();
    if (now - lastProgressSentAt < PROGRESS_REPORT_INTERVAL_MS) {
      return;
    }
    const target = trackMediaFromEvent(event);
    const elements = collectMediaElements(false);
    const primary = pickPrimaryMediaElement(false, elements) ?? target;
    if (!primary || primary.paused || (!hasVolumeOverride && (primary.muted || primary.volume <= 0.001))) {
      return;
    }
    lastProgressSentAt = now;
    notifyBackgroundMediaState(false, buildMediaSnapshot(false, elements, primary));
  },
  true
);

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (sender.id !== chrome.runtime.id || !isContentRequest(message)) {
    return false;
  }

  void handleContentRequest(message)
    .then((response) => sendResponse(response))
    .catch((error: unknown) => {
      sendResponse({
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      } satisfies ContentResponse);
    });

  return true;
});
