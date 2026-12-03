import { isPublicHttpsUrl } from "./gainLogic";
import type { OffscreenRequest, OffscreenResponse } from "./protocol";

interface TabAudioPipeline {
  context: AudioContext;
  source: MediaStreamAudioSourceNode;
  gainNode: GainNode;
  shaperNode: WaveShaperNode;
  stream: MediaStream;
}

const GAIN_RAMP_TIME_CONSTANT_SEC = 0.015;
const SOFT_CLIP_KNEE = 0.85;
const SOFT_CLIP_HEADROOM = 0.15;
const SOFT_CLIP_CURVE_SAMPLES = 4097;
const FAVICON_RENDER_SIZE = 48;
const MAX_FAVICON_FETCH_BYTES = 256 * 1024;
const MAX_FAVICON_DATA_URL_CHARS = 24_000;
const FAVICON_FETCH_TIMEOUT_MS = 3500;

const pipelines = new Map<number, TabAudioPipeline>();
let sharedAudioContext: AudioContext | null = null;
let pendingCaptureStarts = 0;
let cachedSoftClipCurve: Float32Array<ArrayBuffer> | null = null;
let sharedFaviconCanvas: HTMLCanvasElement | null = null;

function getSoftClipCurve(): Float32Array<ArrayBuffer> {
  if (cachedSoftClipCurve) {
    return cachedSoftClipCurve;
  }
  const buffer = new ArrayBuffer(SOFT_CLIP_CURVE_SAMPLES * Float32Array.BYTES_PER_ELEMENT);
  const curve = new Float32Array(buffer);
  const mid = (SOFT_CLIP_CURVE_SAMPLES - 1) / 2;
  // Map WaveShaper input domain [-2.0, 2.0] into smooth soft-clipped [-1.0, 1.0].
  for (let i = 0; i < SOFT_CLIP_CURVE_SAMPLES; i += 1) {
    const x = ((i - mid) / mid) * 2.0;
    const absX = Math.abs(x);
    if (absX <= SOFT_CLIP_KNEE) {
      curve[i] = x;
    } else {
      const shaped = SOFT_CLIP_KNEE + SOFT_CLIP_HEADROOM * Math.tanh((absX - SOFT_CLIP_KNEE) / SOFT_CLIP_HEADROOM);
      curve[i] = Math.sign(x) * Math.min(1.0, shaped);
    }
  }
  cachedSoftClipCurve = curve;
  return curve;
}

function getSharedAudioContext(): AudioContext {
  if (!sharedAudioContext || sharedAudioContext.state === "closed") {
    sharedAudioContext = new AudioContext({ latencyHint: "playback" });
  }
  return sharedAudioContext;
}

async function closeSharedAudioContextIfIdle(): Promise<void> {
  if (pipelines.size > 0 || pendingCaptureStarts > 0 || !sharedAudioContext) {
    return;
  }
  const ctx = sharedAudioContext;
  sharedAudioContext = null;
  try {
    if (ctx.state !== "closed") {
      await ctx.close();
    }
  } catch {
    // Ignore AudioContext close errors.
  }
}

function isOffscreenRequest(message: unknown): message is OffscreenRequest {
  return (
    typeof message === "object" &&
    message !== null &&
    (message as { target?: unknown }).target === "offscreen"
  );
}

function updateSoftClipState(pipeline: TabAudioPipeline, gain: number): void {
  // WaveShaperNode maps [-1.0, 1.0] input as [-2.0, 2.0] via curve; keep gain at gain * 0.5 continuously
  // so crossing 100% never swaps curves or causes +/-6 dB volume jumps.
  pipeline.gainNode.gain.setTargetAtTime(
    gain * 0.5,
    pipeline.context.currentTime,
    GAIN_RAMP_TIME_CONSTANT_SEC
  );
}

async function releaseTabPipeline(tabId: number): Promise<void> {
  const pipeline = pipelines.get(tabId);
  if (!pipeline) {
    return;
  }
  pipelines.delete(tabId);

  for (const track of pipeline.stream.getTracks()) {
    try {
      track.stop();
    } catch {
      // Ignore already-stopped media tracks.
    }
  }

  try {
    pipeline.source.disconnect();
    pipeline.gainNode.disconnect();
    pipeline.shaperNode.disconnect();
  } catch {
    // Ignore disconnect errors on torn-down audio graph.
  }

  await closeSharedAudioContextIfIdle();
}

async function applyGainToPipeline(pipeline: TabAudioPipeline, gain: number): Promise<void> {
  if (pipeline.context.state === "suspended") {
    await pipeline.context.resume();
  }
  updateSoftClipState(pipeline, gain);
}

async function captureAndSetGain(tabId: number, streamId: string, gain: number): Promise<void> {
  pendingCaptureStarts += 1;
  try {
    await releaseTabPipeline(tabId);

    const constraints = {
      audio: {
        mandatory: {
          chromeMediaSource: "tab",
          chromeMediaSourceId: streamId,
        },
      },
      video: false,
    };

    const stream = await navigator.mediaDevices.getUserMedia(
      constraints as unknown as MediaStreamConstraints
    );

    let context: AudioContext | null = null;
    let source: MediaStreamAudioSourceNode | null = null;
    let gainNode: GainNode | null = null;
    let shaperNode: WaveShaperNode | null = null;

    try {
      context = getSharedAudioContext();
      source = context.createMediaStreamSource(stream);
      gainNode = context.createGain();
      shaperNode = context.createWaveShaper();
      shaperNode.curve = getSoftClipCurve();
      shaperNode.oversample = "none";

      // Configure initial gain synchronously before connecting destination so muted/attenuated tabs never burst.
      gainNode.gain.setValueAtTime(gain * 0.5, context.currentTime);

      source.connect(gainNode);
      gainNode.connect(shaperNode);
      shaperNode.connect(context.destination);

      if (context.state === "suspended") {
        await context.resume();
      }

      const pipeline: TabAudioPipeline = { context, source, gainNode, shaperNode, stream };
      pipelines.set(tabId, pipeline);

      for (const track of stream.getAudioTracks()) {
        track.addEventListener(
          "ended",
          () => {
            if (pipelines.get(tabId) !== pipeline) {
              return;
            }
            void releaseTabPipeline(tabId).then(() => {
              chrome.runtime
                .sendMessage({
                  target: "background",
                  action: "OFFSCREEN_TAB_ENDED",
                  tabId,
                })
                .catch(() => {});
            });
          },
          { once: true }
        );
      }
    } catch (error) {
      pipelines.delete(tabId);
      for (const track of stream.getTracks()) {
        try {
          track.stop();
        } catch {
          // Ignore cleanup failure.
        }
      }
      try {
        source?.disconnect();
        gainNode?.disconnect();
        shaperNode?.disconnect();
      } catch {
        // Ignore cleanup failure.
      }
      throw error;
    }
  } finally {
    pendingCaptureStarts = Math.max(0, pendingCaptureStarts - 1);
    if (pipelines.size === 0 && pendingCaptureStarts === 0) {
      await closeSharedAudioContextIfIdle();
    }
  }
}

async function handleOffscreenRequest(request: OffscreenRequest): Promise<OffscreenResponse> {
  switch (request.action) {
    case "CAPTURE_AND_SET_GAIN": {
      await captureAndSetGain(request.tabId, request.streamId, request.gain);
      return { ok: true };
    }

    case "SET_GAIN": {
      const pipeline = pipelines.get(request.tabId);
      if (!pipeline) {
        return { ok: false, error: `No active audio pipeline for tab ${request.tabId}.` };
      }
      await applyGainToPipeline(pipeline, request.gain);
      return { ok: true };
    }

    case "RELEASE_TAB": {
      await releaseTabPipeline(request.tabId);
      return { ok: true };
    }

    case "GET_CAPTURED_TABS": {
      return { ok: true, capturedTabIds: Array.from(pipelines.keys()) };
    }

    case "RENDER_FAVICON_DATA_URL": {
      const dataUrl = await renderFaviconAsPngDataUrl(request.url);
      return { ok: true, dataUrl };
    }
  }
}

async function decodeImageBitmapOrSvg(blob: Blob): Promise<ImageBitmap | HTMLImageElement> {
  try {
    return await createImageBitmap(blob);
  } catch {
    const objectUrl = URL.createObjectURL(blob);
    try {
      const img = new Image();
      img.decoding = "async";
      img.src = objectUrl;
      await img.decode();
      return img;
    } finally {
      URL.revokeObjectURL(objectUrl);
    }
  }
}

async function readBoundedResponseBytes(
  response: Response,
  maxBytes: number,
  controller: AbortController
): Promise<Uint8Array<ArrayBuffer> | null> {
  const lengthHeader = response.headers.get("content-length");
  if (lengthHeader) {
    const declared = Number.parseInt(lengthHeader, 10);
    if (Number.isFinite(declared) && declared > maxBytes) {
      controller.abort();
      return null;
    }
  }

  if (!response.body) {
    const buffer = await response.arrayBuffer();
    if (buffer.byteLength === 0 || buffer.byteLength > maxBytes) {
      return null;
    }
    return new Uint8Array(buffer);
  }

  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;

  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) {
        break;
      }
      if (!value || value.byteLength === 0) {
        continue;
      }
      total += value.byteLength;
      if (total > maxBytes) {
        controller.abort();
        await reader.cancel().catch(() => {});
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }

  if (total === 0) {
    return null;
  }

  const combinedBuffer = new ArrayBuffer(total);
  const combined = new Uint8Array(combinedBuffer);
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return combined;
}

async function renderFaviconAsPngDataUrl(rawUrl: string): Promise<string | null> {
  if (typeof rawUrl !== "string" || !isPublicHttpsUrl(rawUrl)) {
    return null;
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FAVICON_FETCH_TIMEOUT_MS);

  try {
    const response = await fetch(rawUrl, {
      method: "GET",
      redirect: "error",
      credentials: "omit",
      signal: controller.signal,
    });
    if (!response.ok || (response.url && !isPublicHttpsUrl(response.url))) {
      return null;
    }

    const contentType = response.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase() ?? "";
    if (contentType && !contentType.startsWith("image/")) {
      return null;
    }

    const bytes = await readBoundedResponseBytes(response, MAX_FAVICON_FETCH_BYTES, controller);
    if (!bytes) {
      return null;
    }

    const blob = new Blob([bytes], contentType ? { type: contentType } : undefined);
    const drawable = await decodeImageBitmapOrSvg(blob);
    try {
      const srcWidth = drawable instanceof HTMLImageElement ? drawable.naturalWidth : drawable.width;
      const srcHeight = drawable instanceof HTMLImageElement ? drawable.naturalHeight : drawable.height;
      if (srcWidth <= 0 || srcHeight <= 0) {
        return null;
      }

      if (!sharedFaviconCanvas) {
        sharedFaviconCanvas = document.createElement("canvas");
        sharedFaviconCanvas.width = FAVICON_RENDER_SIZE;
        sharedFaviconCanvas.height = FAVICON_RENDER_SIZE;
      }
      const canvas = sharedFaviconCanvas;
      const ctx = canvas.getContext("2d");
      if (!ctx) {
        return null;
      }
      ctx.clearRect(0, 0, FAVICON_RENDER_SIZE, FAVICON_RENDER_SIZE);

      // Center-crop non-square artwork (e.g. 16:9 YouTube thumbnails) into a crisp square.
      const cropSide = Math.min(srcWidth, srcHeight);
      const sx = Math.floor((srcWidth - cropSide) / 2);
      const sy = Math.floor((srcHeight - cropSide) / 2);
      ctx.drawImage(
        drawable,
        sx,
        sy,
        cropSide,
        cropSide,
        0,
        0,
        FAVICON_RENDER_SIZE,
        FAVICON_RENDER_SIZE
      );
      const dataUrl = canvas.toDataURL("image/png");
      return dataUrl.length <= MAX_FAVICON_DATA_URL_CHARS ? dataUrl : null;
    } finally {
      if ("close" in drawable && typeof drawable.close === "function") {
        drawable.close();
      } else if (drawable instanceof HTMLImageElement) {
        drawable.src = "";
      }
    }
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (sender.id !== chrome.runtime.id || !isOffscreenRequest(message)) {
    return false;
  }

  void handleOffscreenRequest(message)
    .then((response) => sendResponse(response))
    .catch((error: unknown) => {
      const msg = error instanceof Error ? error.message : String(error);
      sendResponse({ ok: false, error: msg } satisfies OffscreenResponse);
    });

  return true;
});
