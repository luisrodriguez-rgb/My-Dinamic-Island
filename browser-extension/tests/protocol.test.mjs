import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  clampGain,
  clampMediaSeconds,
  clampSeekDelta,
  computeEffectiveGain,
  detectBrowserName,
  isCapturableTabUrl,
  isControllableMediaDescriptor,
  isGestureRequiredError,
  isPublicHttpsUrl,
  mergeWireTabs,
  nextBackoffMs,
  parseServerMessage,
  sanitizeFaviconUrl,
  shouldTrackTab,
} from "../dist/gainLogic.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const distDir = path.resolve(__dirname, "../dist");

test("clampGain clamps values to [0.0, 2.0] and handles non-finite inputs", () => {
  assert.equal(clampGain(-0.5), 0.0);
  assert.equal(clampGain(0.0), 0.0);
  assert.equal(clampGain(0.65), 0.65);
  assert.equal(clampGain(1.0), 1.0);
  assert.equal(clampGain(1.85), 1.85);
  assert.equal(clampGain(2.0), 2.0);
  assert.equal(clampGain(3.7), 2.0);
  assert.equal(clampGain(Number.NaN), 1.0);
  assert.equal(clampGain(Number.POSITIVE_INFINITY), 1.0);
  assert.equal(clampGain(Number.NEGATIVE_INFINITY), 1.0);
});

test("computeEffectiveGain zeroes gain when muted", () => {
  assert.equal(computeEffectiveGain(1.6, true), 0.0);
  assert.equal(computeEffectiveGain(1.6, false), 1.6);
  assert.equal(computeEffectiveGain(4.0, false), 2.0);
});

test("nextBackoffMs returns 1s, 2s, 4s, 8s, 15s capped at 30s", () => {
  assert.equal(nextBackoffMs(-2), 1000);
  assert.equal(nextBackoffMs(Number.NaN), 1000);
  assert.equal(nextBackoffMs(0), 1000);
  assert.equal(nextBackoffMs(1), 2000);
  assert.equal(nextBackoffMs(2), 4000);
  assert.equal(nextBackoffMs(3), 8000);
  assert.equal(nextBackoffMs(4), 15000);
  assert.equal(nextBackoffMs(5), 30000);
  assert.equal(nextBackoffMs(12), 30000);
});

test("shouldTrackTab tracks audible tabs and active/pending/modified records", () => {
  assert.equal(shouldTrackTab({ audible: true }), true);
  assert.equal(shouldTrackTab({ audible: false }), false);
  assert.equal(
    shouldTrackTab(
      { audible: false },
      { gain: 1.0, muted: false, captureState: "idle", errorMessage: null }
    ),
    false
  );
  assert.equal(
    shouldTrackTab(
      { audible: false },
      { gain: 1.0, muted: false, captureState: "active", errorMessage: null }
    ),
    true
  );
  assert.equal(
    shouldTrackTab(
      { audible: false },
      { gain: 1.0, muted: false, captureState: "needsActivation", errorMessage: "Click popup" }
    ),
    true
  );
  assert.equal(
    shouldTrackTab(
      { audible: false },
      { gain: 1.0, muted: false, captureState: "error", errorMessage: "Blocked" }
    ),
    true
  );
  assert.equal(
    shouldTrackTab(
      { audible: false },
      { gain: 1.0, muted: true, captureState: "idle", errorMessage: null }
    ),
    true
  );
  assert.equal(
    shouldTrackTab(
      { audible: false },
      { gain: 1.35, muted: false, captureState: "idle", errorMessage: null }
    ),
    true
  );
  assert.equal(
    shouldTrackTab(
      { audible: false },
      { gain: 1.0, muted: false, captureState: "idle", errorMessage: null, hasMedia: true, pausedByUser: true }
    ),
    true
  );
  assert.equal(clampSeekDelta(-10), -10);
  assert.equal(clampSeekDelta(999), 300);
  assert.equal(clampSeekDelta(Number.NaN), 0);
});

test("mergeWireTabs merges metadata, state, fallbacks, and sorts deterministically", () => {
  const tabs = [
    {
      id: 20,
      windowId: 2,
      title: "   ",
      url: "https://music.example.com",
      audible: true,
      mutedInfo: { muted: true },
    },
    {
      id: 10,
      windowId: 1,
      title: "YouTube - Lo-Fi",
      url: "https://www.youtube.com/watch?v=abc",
      favIconUrl: "https://www.youtube.com/favicon.ico",
      audible: false,
      mutedInfo: { muted: false },
    },
    {
      id: 5,
      windowId: 1,
      title: "Silent Tab",
      url: "https://example.com",
      audible: false,
    },
    {
      id: undefined,
      windowId: 1,
      title: "Invalid",
      audible: true,
    },
  ];

  const states = new Map([
    [
      10,
      {
        gain: 2.5,
        muted: false,
        captureState: "active",
        errorMessage: null,
      },
    ],
  ]);

  const merged = mergeWireTabs(tabs, states, new Map([["https://www.youtube.com/favicon.ico", "data:image/png;base64,iVBOR="]]));
  assert.deepEqual(merged, [
    {
      tabId: 10,
      windowId: 1,
      title: "YouTube - Lo-Fi",
      url: "https://www.youtube.com/watch?v=abc",
      favIconUrl: "data:image/png;base64,iVBOR=",
      audible: false,
      gain: 2.0,
      muted: false,
      captureState: "active",
      errorMessage: null,
      isPlaying: null,
      hasMedia: null,
      currentTime: null,
      duration: null,
      mediaTitle: null,
      mediaArtist: null,
      artworkUrl: null,
    },
    {
      tabId: 20,
      windowId: 2,
      title: "https://music.example.com",
      url: "https://music.example.com",
      favIconUrl: null,
      audible: true,
      gain: 1.0,
      muted: true,
      captureState: "idle",
      errorMessage: null,
      isPlaying: true,
      hasMedia: null,
      currentTime: null,
      duration: null,
      mediaTitle: null,
      mediaArtist: null,
      artworkUrl: null,
    },
  ]);
});

test("parseServerMessage parses valid protocol frames and rejects malformed payloads", () => {
  assert.deepEqual(
    parseServerMessage(JSON.stringify({ type: "welcome", version: 1, serverName: "My-Sound" })),
    { type: "welcome", version: 1, serverName: "My-Sound" }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "setVolume", tabId: 123, gain: 0.4 })),
    { action: "setVolume", tabId: 123, gain: 0.4 }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "setVolume", tabId: 123, gain: 9.0 })),
    { action: "setVolume", tabId: 123, gain: 2.0 }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "setMute", tabId: 123, muted: true })),
    { action: "setMute", tabId: 123, muted: true }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "resetTab", tabId: 123 })),
    { action: "resetTab", tabId: 123 }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "togglePlayPause", tabId: 123 })),
    { action: "togglePlayPause", tabId: 123 }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "seekBy", tabId: 123, deltaSeconds: -10 })),
    { action: "seekBy", tabId: 123, deltaSeconds: -10 }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "focusTab", tabId: 123 })),
    { action: "focusTab", tabId: 123 }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "requestSync" })),
    { action: "requestSync" }
  );

  assert.deepEqual(
    parseServerMessage(JSON.stringify({ action: "ping", timestamp: 1700000000 })),
    { action: "ping", timestamp: 1700000000 }
  );

  assert.equal(parseServerMessage(""), null);
  assert.equal(parseServerMessage("not json"), null);
  assert.equal(parseServerMessage("[]"), null);
  assert.equal(parseServerMessage("null"), null);
  assert.equal(parseServerMessage(JSON.stringify({ action: "unknown" })), null);
  assert.equal(parseServerMessage(JSON.stringify({ action: "setVolume", tabId: 1.5, gain: 1 })), null);
  assert.equal(parseServerMessage(JSON.stringify({ action: "setVolume", tabId: 1, gain: "1.0" })), null);
  assert.equal(parseServerMessage(JSON.stringify({ action: "setMute", tabId: 1, muted: "yes" })), null);
});

test("detectBrowserName, isGestureRequiredError, and isCapturableTabUrl identify environments", () => {
  assert.equal(
    detectBrowserName(
      "Mozilla/5.0 AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0"
    ),
    "Edge"
  );
  assert.equal(
    detectBrowserName("Mozilla/5.0 Chrome/131.0.0.0 Safari/537.36", [{ brand: "Brave" }]),
    "Brave"
  );
  assert.equal(
    detectBrowserName("Mozilla/5.0 Chrome/131.0.0.0 Safari/537.36"),
    "Chrome"
  );

  assert.equal(
    isGestureRequiredError(
      new Error("Extension has not been invoked for the current page (see activeTab permission).")
    ),
    true
  );
  assert.equal(isGestureRequiredError(new Error("Cannot capture chrome:// page")), false);

  assert.equal(isCapturableTabUrl("https://www.youtube.com/watch?v=123"), true);
  assert.equal(isCapturableTabUrl("chrome://extensions"), false);
  assert.equal(isCapturableTabUrl("vivaldi://settings"), false);
  assert.equal(isCapturableTabUrl("file:///tmp/test.mp4"), false);
  assert.equal(isCapturableTabUrl("about:blank"), false);

  // sanitizeFaviconUrl & isPublicHttpsUrl block full IPv4/IPv6 private CIDRs & malformed payloads
  assert.equal(sanitizeFaviconUrl("https://www.youtube.com/favicon.ico"), "https://www.youtube.com/favicon.ico");
  assert.equal(isPublicHttpsUrl("https://fonts.gstatic.com/icon.png"), true);
  assert.equal(isPublicHttpsUrl("https://172.16.0.1/icon.png"), false);
  assert.equal(isPublicHttpsUrl("https://100.64.0.1/icon.png"), false);
  assert.equal(isPublicHttpsUrl("https://[::ffff:127.0.0.1]/icon.png"), false);
  assert.equal(isPublicHttpsUrl("https://[::ffff:7f00:1]/icon.png"), false);
  assert.equal(isPublicHttpsUrl("https://[fd00::1]/icon.png"), false);
  assert.equal(isPublicHttpsUrl("https://[fe80::1]/icon.png"), false);
  assert.equal(isPublicHttpsUrl("https://[ff02::1]/icon.png"), false);
  assert.equal(sanitizeFaviconUrl("http://127.0.0.1/icon.png"), null);
  assert.equal(sanitizeFaviconUrl("https://localhost/icon.png"), null);
  assert.equal(sanitizeFaviconUrl("data:image/svg+xml,<svg></svg>"), null);
  assert.equal(sanitizeFaviconUrl("data:image/png;base64," + "A".repeat(70000)), null);
  assert.equal(sanitizeFaviconUrl("data:image/png;base64,iVBORw0KGgo="), "data:image/png;base64,iVBORw0KGgo=");
  assert.equal(sanitizeFaviconUrl("DATA:IMAGE/PNG;BASE64,iVBORw0KGgo="), "DATA:IMAGE/PNG;BASE64,iVBORw0KGgo=");

  assert.equal(clampMediaSeconds(1e20), 31_536_000);
  assert.equal(clampMediaSeconds(-10), null);
  assert.equal(clampMediaSeconds(Number.NaN), null);

  assert.equal(
    isControllableMediaDescriptor({ hasSrcObject: true, duration: Number.NaN, paused: false, hasMediaSession: false }),
    false
  );
  assert.equal(
    isControllableMediaDescriptor({ hasSrcObject: false, duration: 1.8, paused: false, hasMediaSession: false }),
    false
  );
  assert.equal(
    isControllableMediaDescriptor({ hasSrcObject: false, duration: 240, paused: false, hasMediaSession: false }),
    true
  );
  assert.equal(
    isControllableMediaDescriptor({ hasSrcObject: false, duration: 3.0, paused: false, hasMediaSession: true }),
    true
  );
});

test("build artifacts include manifest, bundles, html pages, and valid RGBA PNG icons", () => {
  const manifest = JSON.parse(readFileSync(path.join(distDir, "manifest.json"), "utf8"));
  assert.equal(manifest.manifest_version, 3);
  assert.equal(manifest.background.service_worker, "background.js");

  for (const filename of [
    "background.js",
    "content.js",
    "offscreen.js",
    "popup.js",
    "offscreen.html",
    "popup.html",
  ]) {
    const content = readFileSync(path.join(distDir, filename), "utf8");
    assert.ok(content.length > 0, `${filename} should be non-empty`);
  }

  const popupHtml = readFileSync(path.join(distDir, "popup.html"), "utf8");
  assert.ok(popupHtml.includes("Activar Boost"));
  assert.ok(popupHtml.includes("ws://127.0.0.1:48921"));

  const bgJs = readFileSync(path.join(distDir, "background.js"), "utf8");
  assert.ok(bgJs.includes("chrome.runtime.id"), "background.js must validate sender.id");

  const offscreenJs = readFileSync(path.join(distDir, "offscreen.js"), "utf8");
  assert.ok(offscreenJs.includes("chrome.runtime.id"), "offscreen.js must validate sender.id");
  assert.ok(
    offscreenJs.includes("setValueAtTime"),
    "offscreen.js must set initial GainNode value synchronously before connecting destination"
  );

  for (const size of [16, 32, 48, 128]) {
    const png = readFileSync(path.join(distDir, "icons", `icon${size}.png`));
    assert.deepEqual(
      png.subarray(0, 8),
      Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
      `icon${size}.png must start with PNG signature`
    );
    assert.equal(png.subarray(12, 16).toString("ascii"), "IHDR");
    assert.equal(png.readUInt32BE(16), size);
    assert.equal(png.readUInt32BE(20), size);
    assert.equal(png[24], 8);
    assert.equal(png[25], 6);
  }
});

test("mergeWireTabs handles 50-tab stress batch (35 active + 15 silent) quickly and deterministically", () => {
  const tabs = [];
  const states = new Map();
  const favicons = new Map();

  for (let i = 1; i <= 50; i += 1) {
    const id = 500 - i; // intentionally reverse ID order to exercise sorting
    const audible = i <= 30;
    tabs.push({
      id,
      windowId: (i % 3) + 1,
      title: `Stream ${i}`,
      url: `https://example.com/watch?v=${i}`,
      favIconUrl: `https://example.com/favicon-${i}.ico`,
      audible,
      mutedInfo: { muted: i % 5 === 0 },
    });
    if (i <= 35) {
      states.set(id, {
        gain: i % 2 === 0 ? 1.4 : 0.8,
        muted: false,
        captureState: audible ? "active" : "idle",
        errorMessage: null,
        hasMedia: true,
        isPlaying: audible,
        currentTime: i * 10,
        duration: 600,
      });
    }
    favicons.set(`https://example.com/favicon-${i}.ico`, "data:image/png;base64,iVBOR=");
  }

  const startMs = performance.now();
  const merged = mergeWireTabs(tabs, states, favicons);
  const elapsedMs = performance.now() - startMs;

  assert.equal(merged.length, 35);
  assert.ok(elapsedMs < 50, `Expected <50ms for 50-tab merge, got ${elapsedMs.toFixed(2)}ms`);

  for (let i = 1; i < merged.length; i += 1) {
    const prev = merged[i - 1];
    const curr = merged[i];
    assert.ok(
      prev.windowId < curr.windowId || (prev.windowId === curr.windowId && prev.tabId < curr.tabId),
      "Merged tabs must be sorted deterministically by (windowId, tabId)"
    );
  }
});
