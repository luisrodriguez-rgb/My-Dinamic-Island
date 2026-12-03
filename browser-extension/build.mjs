import { build } from "esbuild";
import { copyFileSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { deflateSync } from "node:zlib";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const distDir = path.join(__dirname, "dist");
const iconsDir = path.join(distDir, "icons");

const ICON_SIZES = [16, 32, 48, 128];

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n += 1) {
    let c = n;
    for (let k = 0; k < 8; k += 1) {
      c = (c & 1) !== 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buffer) {
  let crc = 0xffffffff;
  for (let i = 0; i < buffer.length; i += 1) {
    crc = CRC_TABLE[(crc ^ buffer[i]) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function makePngChunk(type, data) {
  const typeBytes = Buffer.from(type, "ascii");
  const lenBytes = Buffer.alloc(4);
  lenBytes.writeUInt32BE(data.length, 0);

  const crcInput = Buffer.concat([typeBytes, data]);
  const crcBytes = Buffer.alloc(4);
  crcBytes.writeUInt32BE(crc32(crcInput), 0);

  return Buffer.concat([lenBytes, typeBytes, data, crcBytes]);
}

function encodeRgbaPng(width, height, rgba) {
  const signature = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);

  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // color type RGBA
  ihdr[10] = 0; // compression
  ihdr[11] = 0; // filter
  ihdr[12] = 0; // interlace

  const stride = width * 4;
  const raw = Buffer.alloc(height * (1 + stride));
  for (let y = 0; y < height; y += 1) {
    const rowStart = y * (1 + stride);
    raw[rowStart] = 0; // filter type None
    rgba.copy(raw, rowStart + 1, y * stride, (y + 1) * stride);
  }

  const compressed = deflateSync(raw, { level: 9 });
  return Buffer.concat([
    signature,
    makePngChunk("IHDR", ihdr),
    makePngChunk("IDAT", compressed),
    makePngChunk("IEND", Buffer.alloc(0)),
  ]);
}

function pointInRoundedRect(nx, ny, minX, minY, maxX, maxY, radius) {
  if (nx < minX || nx > maxX || ny < minY || ny > maxY) {
    return false;
  }
  const cx = Math.max(minX + radius, Math.min(nx, maxX - radius));
  const cy = Math.max(minY + radius, Math.min(ny, maxY - radius));
  const dx = nx - cx;
  const dy = ny - cy;
  return dx * dx + dy * dy <= radius * radius;
}

/**
 * Renders an anti-aliased rounded emblem (#1D4ED8 -> #CC0000) with crisp white equalizer bars.
 */
function renderEmblemPng(size) {
  const rgba = Buffer.alloc(size * size * 4);
  const samples = 4;
  const invSamples2 = 1 / (samples * samples);

  const bars = [
    { minX: 0.25, maxX: 0.37, minY: 0.42, maxY: 0.74 },
    { minX: 0.44, maxX: 0.56, minY: 0.24, maxY: 0.74 },
    { minX: 0.63, maxX: 0.75, minY: 0.35, maxY: 0.74 },
  ];

  for (let py = 0; py < size; py += 1) {
    for (let px = 0; px < size; px += 1) {
      let rAcc = 0;
      let gAcc = 0;
      let bAcc = 0;
      let hits = 0;

      for (let sy = 0; sy < samples; sy += 1) {
        for (let sx = 0; sx < samples; sx += 1) {
          const nx = (px + (sx + 0.5) / samples) / size;
          const ny = (py + (sy + 0.5) / samples) / size;

          if (!pointInRoundedRect(nx, ny, 0.04, 0.04, 0.96, 0.96, 0.22)) {
            continue;
          }

          let isBar = false;
          for (const bar of bars) {
            if (pointInRoundedRect(nx, ny, bar.minX, bar.minY, bar.maxX, bar.maxY, 0.055)) {
              isBar = true;
              break;
            }
          }

          if (isBar) {
            rAcc += 255;
            gAcc += 255;
            bAcc += 255;
          } else {
            // Smooth diagonal blend from royal blue (#1D4ED8) to brand crimson (#CC0000)
            const t = Math.max(0, Math.min(1, nx * 0.65 + ny * 0.35));
            rAcc += 0x1d + (0xcc - 0x1d) * t;
            gAcc += 0x4e + (0x00 - 0x4e) * t;
            bAcc += 0xd8 + (0x00 - 0xd8) * t;
          }
          hits += 1;
        }
      }

      const offset = (py * size + px) * 4;
      if (hits > 0) {
        rgba[offset] = Math.min(255, Math.round(rAcc / hits));
        rgba[offset + 1] = Math.min(255, Math.round(gAcc / hits));
        rgba[offset + 2] = Math.min(255, Math.round(bAcc / hits));
        rgba[offset + 3] = Math.min(255, Math.round(hits * invSamples2 * 255));
      }
    }
  }

  return encodeRgbaPng(size, size, rgba);
}

async function runBuild() {
  rmSync(distDir, { recursive: true, force: true });
  mkdirSync(iconsDir, { recursive: true });

  await Promise.all([
    build({
      entryPoints: [path.join(__dirname, "src/background.ts")],
      outfile: path.join(distDir, "background.js"),
      bundle: true,
      format: "esm",
      platform: "browser",
      target: "chrome120",
      sourcemap: false,
      logLevel: "silent",
    }),
    build({
      entryPoints: [path.join(__dirname, "src/offscreen.ts")],
      outfile: path.join(distDir, "offscreen.js"),
      bundle: true,
      format: "iife",
      platform: "browser",
      target: "chrome120",
      sourcemap: false,
      logLevel: "silent",
    }),
    build({
      entryPoints: [path.join(__dirname, "src/popup.ts")],
      outfile: path.join(distDir, "popup.js"),
      bundle: true,
      format: "iife",
      platform: "browser",
      target: "chrome120",
      sourcemap: false,
      logLevel: "silent",
    }),
    build({
      entryPoints: [path.join(__dirname, "src/content.ts")],
      outfile: path.join(distDir, "content.js"),
      bundle: true,
      format: "iife",
      platform: "browser",
      target: "chrome120",
      sourcemap: false,
      logLevel: "silent",
    }),
    build({
      entryPoints: [path.join(__dirname, "src/gainLogic.ts")],
      outfile: path.join(distDir, "gainLogic.js"),
      bundle: true,
      format: "esm",
      platform: "neutral",
      target: "node20",
      sourcemap: false,
      logLevel: "silent",
    }),
  ]);

  copyFileSync(path.join(__dirname, "manifest.json"), path.join(distDir, "manifest.json"));
  copyFileSync(path.join(__dirname, "public/offscreen.html"), path.join(distDir, "offscreen.html"));
  copyFileSync(path.join(__dirname, "public/popup.html"), path.join(distDir, "popup.html"));

  for (const size of ICON_SIZES) {
    writeFileSync(path.join(iconsDir, `icon${size}.png`), renderEmblemPng(size));
  }
}

runBuild().catch((error) => {
  console.error("Build failed:", error);
  process.exitCode = 1;
});
