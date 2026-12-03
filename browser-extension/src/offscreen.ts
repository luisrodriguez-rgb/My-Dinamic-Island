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

const pipelines = new Map<number, TabAudioPipeline>();

const softClipCurve: Float32Array<ArrayBuffer> = (() => {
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
  return curve;
})();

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

  try {
    if (pipeline.context.state !== "closed") {
      await pipeline.context.close();
    }
  } catch {
    // Ignore AudioContext close errors.
  }
}

async function applyGainToPipeline(pipeline: TabAudioPipeline, gain: number): Promise<void> {
  if (pipeline.context.state === "suspended") {
    await pipeline.context.resume();
  }
  updateSoftClipState(pipeline, gain);
}

async function captureAndSetGain(tabId: number, streamId: string, gain: number): Promise<void> {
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
    context = new AudioContext({ latencyHint: "interactive" });
    source = context.createMediaStreamSource(stream);
    gainNode = context.createGain();
    shaperNode = context.createWaveShaper();
    shaperNode.curve = softClipCurve;
    shaperNode.oversample = "2x";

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
    if (context && context.state !== "closed") {
      await context.close().catch(() => {});
    }
    throw error;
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
