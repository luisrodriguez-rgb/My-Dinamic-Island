import type {
  ContentMediaSnapshot,
  ContentRequest,
  ContentResponse,
} from "./protocol";

const MAX_SHADOW_DEPTH = 4;
const PROGRESS_REPORT_INTERVAL_MS = 2000;

let hasVolumeOverride = false;
let desiredGain = 1.0;
let desiredMuted = false;
let lastProgressSentAt = 0;

function isContentRequest(message: unknown): message is ContentRequest {
  return (
    typeof message === "object" &&
    message !== null &&
    (message as { target?: unknown }).target === "content"
  );
}

function collectMediaElements(
  root: Document | ShadowRoot,
  depth = 0
): HTMLMediaElement[] {
  const found: HTMLMediaElement[] = [];
  const direct = root.querySelectorAll("video, audio");
  for (const node of direct) {
    if (node instanceof HTMLMediaElement) {
      found.push(node);
    }
  }
  if (depth >= MAX_SHADOW_DEPTH) {
    return found;
  }
  const elements = root.querySelectorAll("*");
  for (const el of elements) {
    if (el.shadowRoot) {
      found.push(...collectMediaElements(el.shadowRoot, depth + 1));
    }
  }
  return found;
}

function scoreElement(el: HTMLMediaElement): number {
  let score = 0;
  if (!el.paused && !el.ended) {
    score += 1000;
  }
  if (el.readyState >= 2) {
    score += 100;
  }
  if (el instanceof HTMLVideoElement) {
    const rect = el.getBoundingClientRect();
    if (rect.width > 10 && rect.height > 10) {
      score += 50;
    }
  }
  if (Number.isFinite(el.duration) && el.duration > 0) {
    score += 20;
  }
  if (el.currentTime > 0) {
    score += 10;
  }
  return score;
}

function pickPrimaryMediaElement(): HTMLMediaElement | null {
  const elements = collectMediaElements(document);
  if (elements.length === 0) {
    return null;
  }
  let best = elements[0];
  let bestScore = scoreElement(best);
  for (let i = 1; i < elements.length; i += 1) {
    const candidate = elements[i];
    const candidateScore = scoreElement(candidate);
    if (candidateScore > bestScore) {
      best = candidate;
      bestScore = candidateScore;
    }
  }
  return best;
}

function applyVolumeToElements(): void {
  if (!hasVolumeOverride) {
    return;
  }
  const clamped = Math.min(1.0, Math.max(0.0, desiredGain));
  const elements = collectMediaElements(document);
  for (const el of elements) {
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

function buildMediaSnapshot(): ContentMediaSnapshot {
  const primary = pickPrimaryMediaElement();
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

  const currentTime = Number.isFinite(primary.currentTime) ? primary.currentTime : null;
  const duration = Number.isFinite(primary.duration) && primary.duration > 0 ? primary.duration : null;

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

function notifyBackgroundMediaState(): void {
  const snapshot = buildMediaSnapshot();
  if (!snapshot.hasMedia) {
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
      const elements = collectMediaElements(document);
      for (const el of elements) {
        try {
          el.volume = clamped;
          el.muted = desiredMuted;
        } catch {
          // Ignore detached media elements.
        }
      }
      return { ok: true, media: buildMediaSnapshot() };
    }

    case "CONTENT_TOGGLE_PLAY_PAUSE": {
      const primary = pickPrimaryMediaElement();
      if (!primary) {
        return { ok: false, error: "No media element found in frame." };
      }
      if (primary.paused || primary.ended) {
        await primary.play();
      } else {
        primary.pause();
      }
      const snapshot = buildMediaSnapshot();
      notifyBackgroundMediaState();
      return { ok: true, media: snapshot };
    }

    case "CONTENT_SEEK_BY": {
      const primary = pickPrimaryMediaElement();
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
      const snapshot = buildMediaSnapshot();
      notifyBackgroundMediaState();
      return { ok: true, media: snapshot };
    }

    case "CONTENT_QUERY_MEDIA": {
      return { ok: true, media: buildMediaSnapshot() };
    }
  }
}

document.addEventListener(
  "play",
  () => {
    applyVolumeToElements();
    notifyBackgroundMediaState();
  },
  true
);

document.addEventListener(
  "loadedmetadata",
  () => {
    applyVolumeToElements();
    notifyBackgroundMediaState();
  },
  true
);

document.addEventListener(
  "pause",
  () => {
    notifyBackgroundMediaState();
  },
  true
);

document.addEventListener(
  "ended",
  () => {
    notifyBackgroundMediaState();
  },
  true
);

document.addEventListener(
  "timeupdate",
  () => {
    const now = Date.now();
    if (now - lastProgressSentAt < PROGRESS_REPORT_INTERVAL_MS) {
      return;
    }
    lastProgressSentAt = now;
    notifyBackgroundMediaState();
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
