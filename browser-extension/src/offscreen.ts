import type { OffscreenRequest, OffscreenResponse } from "./protocol";

interface TabAudioPipeline {
  context: AudioContext;
  source: MediaStreamAudioSourceNode;
  gainNode: GainNode;
  stream: MediaStream;
}

const GAIN_RAMP_TIME_CONSTANT_SEC = 0.015;
const pipelines = new Map<number, TabAudioPipeline>();

function isOffscreenRequest(message: unknown): message is OffscreenRequest {
  return (
    typeof message === "object" &&
    message !== null &&
    (message as { target?: unknown }).target === "offscreen"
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
  pipeline.gainNode.gain.setTargetAtTime(
    gain,
    pipeline.context.currentTime,
    GAIN_RAMP_TIME_CONSTANT_SEC
  );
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

  const context = new AudioContext({ latencyHint: "interactive" });
  const source = context.createMediaStreamSource(stream);
  const gainNode = context.createGain();
  // Set initial gain synchronously before connecting destination so muted/attenuated tabs never burst at 100%.
  gainNode.gain.setValueAtTime(gain, context.currentTime);

  source.connect(gainNode);
  gainNode.connect(context.destination);

  const pipeline: TabAudioPipeline = { context, source, gainNode, stream };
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

  if (pipeline.context.state === "suspended") {
    await pipeline.context.resume();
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
