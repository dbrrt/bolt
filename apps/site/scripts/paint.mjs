// Paints the landing page brush art: `npm run paint`.
// Writes the textures to public/art and their layout to src/lib/art.json.
import { mkdir, writeFile } from "node:fs/promises";
import sharp from "sharp";
import { antelope, bands, hero } from "./scenes.mjs";

const artDir = new URL("../public/art/", import.meta.url);
const manifestFile = new URL("../src/lib/art.json", import.meta.url);

const dist = (a, b) => Math.hypot(b[0] - a[0], b[1] - a[1]);
const clamp = (v) => (v < 0 ? 0 : v > 1 ? 1 : v);
const step = (a, b, v) => {
  const t = clamp((v - a) / (b - a));
  return t * t * (3 - 2 * t);
};

function hash(x, y, seed) {
  let h = (Math.imul(x, 374761393) + Math.imul(y, 668265263) + Math.imul(seed, 1442695041)) | 0;
  h = Math.imul(h ^ (h >>> 13), 1274126177);
  return ((h ^ (h >>> 16)) >>> 0) / 4294967296;
}

function noise(x, y, seed) {
  const ix = Math.floor(x);
  const iy = Math.floor(y);
  const fx = x - ix;
  const fy = y - iy;
  const sx = fx * fx * (3 - 2 * fx);
  const sy = fy * fy * (3 - 2 * fy);
  const a = hash(ix, iy, seed);
  const b = hash(ix + 1, iy, seed);
  const c = hash(ix, iy + 1, seed);
  const d = hash(ix + 1, iy + 1, seed);
  return a + (b - a) * sx + (c - a) * sy + (a - b - c + d) * sx * sy;
}

function curvePoint(p0, p1, p2, p3, u) {
  const knot = (a, b) => Math.max(Math.sqrt(dist(a, b)), 1e-3);
  const t1 = knot(p0, p1);
  const t2 = t1 + knot(p1, p2);
  const t3 = t2 + knot(p2, p3);
  const t = t1 + (t2 - t1) * u;
  const mix = (a, b, ta, tb) => [
    (a[0] * (tb - t) + b[0] * (t - ta)) / (tb - ta),
    (a[1] * (tb - t) + b[1] * (t - ta)) / (tb - ta),
  ];
  const a1 = mix(p0, p1, 0, t1);
  const a2 = mix(p1, p2, t1, t2);
  const a3 = mix(p2, p3, t2, t3);
  return mix(mix(a1, a2, 0, t2), mix(a2, a3, t1, t3), t1, t2);
}

/** The centripetal Catmull-Rom curve through `pts`, as a fine polyline with its running length. */
function trace(pts) {
  const first = pts[0];
  const last = pts[pts.length - 1];
  const all = [
    [2 * first[0] - pts[1][0], 2 * first[1] - pts[1][1]],
    ...pts,
    [2 * last[0] - pts[pts.length - 2][0], 2 * last[1] - pts[pts.length - 2][1]],
  ];
  const line = [];
  for (let i = 1; i < all.length - 2; i++) {
    for (let k = 0; k < 32; k++) line.push(curvePoint(all[i - 1], all[i], all[i + 1], all[i + 2], k / 32));
  }
  line.push(last);
  const run = [0];
  for (let i = 1; i < line.length; i++) run.push(run[i - 1] + dist(line[i - 1], line[i]));
  return { line, run, length: run[run.length - 1] };
}

/** `count` points spaced evenly along the curve through `pts`. */
function resample(pts, count) {
  const { line, run, length } = trace(pts);
  const out = [];
  let j = 0;
  for (let i = 0; i < count; i++) {
    const want = (length * i) / (count - 1);
    while (j < run.length - 2 && run[j + 1] < want) j++;
    const f = clamp((want - run[j]) / (run[j + 1] - run[j] || 1));
    out.push([line[j][0] + (line[j + 1][0] - line[j][0]) * f, line[j][1] + (line[j + 1][1] - line[j][1]) * f]);
  }
  return out;
}

function normalsOf(center) {
  return center.map((_, i) => {
    const a = center[Math.max(0, i - 1)];
    const b = center[Math.min(center.length - 1, i + 1)];
    const len = dist(a, b) || 1;
    return [-(b[1] - a[1]) / len, (b[0] - a[0]) / len];
  });
}

/** Reads a `[[t, value], ...]` ramp, or a plain number, at `t`. */
function ramp(stops, t) {
  if (typeof stops === "number") return stops;
  if (t <= stops[0][0]) return stops[0][1];
  for (let i = 1; i < stops.length; i++) {
    if (t <= stops[i][0]) {
      const [ta, a] = stops[i - 1];
      const [tb, b] = stops[i];
      return a + (b - a) * step(0, 1, (t - ta) / (tb - ta));
    }
  }
  return stops[stops.length - 1][1];
}

const rgb = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255);

function inkAt(stops, t) {
  if (typeof stops === "string") return rgb(stops);
  if (t <= stops[0][0]) return rgb(stops[0][1]);
  for (let i = 1; i < stops.length; i++) {
    if (t <= stops[i][0]) {
      const a = rgb(stops[i - 1][1]);
      const b = rgb(stops[i][1]);
      const f = (t - stops[i - 1][0]) / (stops[i][0] - stops[i - 1][0]);
      return a.map((v, k) => v + (b[k] - v) * f);
    }
  }
  return rgb(stops[stops.length - 1][1]);
}

/** A smooth SVG path through `points`, written with relative cubic segments. */
function smooth(points) {
  const n = points.length;
  const at = (i) => points[Math.max(0, Math.min(n - 1, i))];
  let cx = Math.round(points[0][0]);
  let cy = Math.round(points[0][1]);
  let d = `M${cx} ${cy}`;
  const rel = (p) => `${Math.round(p[0] - cx)} ${Math.round(p[1] - cy)}`;
  for (let i = 0; i < n - 1; i++) {
    const p0 = at(i - 1);
    const p1 = at(i);
    const p2 = at(i + 1);
    const p3 = at(i + 2);
    const chord = dist(p1, p2);
    const a = chord / (3 * Math.max(dist(p0, p1) + chord, 1e-6));
    const b = chord / (3 * Math.max(chord + dist(p2, p3), 1e-6));
    d += `c${rel([p1[0] + (p2[0] - p0[0]) * a, p1[1] + (p2[1] - p0[1]) * a])} ${rel([p2[0] - (p3[0] - p1[0]) * b, p2[1] - (p3[1] - p1[1]) * b])} ${rel(p2)}`;
    cx += Math.round(p2[0] - cx);
    cy += Math.round(p2[1] - cy);
  }
  return d.replace(/ -/g, "-");
}

/**
 * A strand rides along a parent stroke: `shift` moves it sideways and `share` sets its width,
 * both as fractions of the parent width, so a bundle of strands flows as one brush.
 */
function strandsOf(stroke) {
  if (!stroke.strands) return [stroke];
  const count = Math.max(8, Math.round(trace(stroke.pts).length / 30));
  const center = resample(stroke.pts, count);
  const normals = normalsOf(center);
  return stroke.strands.map((strand, index) => {
    const seed = (stroke.seed ?? 1) * 31 + index;
    const [from, to] = strand.span ?? [0, 1];
    const a = Math.round(from * (count - 1));
    const b = Math.round(to * (count - 1));
    const pts = [];
    const width = [];
    for (let i = a; i <= b; i++) {
      const t = i / (count - 1);
      const local = (i - a) / (b - a);
      const full = ramp(stroke.width, t);
      const sway = (strand.sway ?? 0) * (noise(t * 7 + seed * 9.7, seed * 0.37, seed) - 0.5) * 2;
      const off = (ramp(strand.shift ?? 0, t) + sway) * full;
      const taper = strand.span ? Math.sin(Math.PI * local) ** 0.5 : 1;
      pts.push([center[i][0] + normals[i][0] * off, center[i][1] + normals[i][1] * off]);
      width.push([local, full * ramp(strand.share ?? 1, t) * taper]);
    }
    return { ...strand, pts, width, seed };
  });
}

function boundsOf(strokes, pad = 3) {
  let x0 = Infinity;
  let y0 = Infinity;
  let x1 = -Infinity;
  let y1 = -Infinity;
  for (const stroke of strokes) {
    const count = Math.max(8, Math.round(trace(stroke.pts).length / 6));
    resample(stroke.pts, count).forEach(([x, y], i) => {
      const half = ramp(stroke.width, i / (count - 1)) / 2 + pad;
      x0 = Math.min(x0, x - half);
      y0 = Math.min(y0, y - half);
      x1 = Math.max(x1, x + half);
      y1 = Math.max(y1, y + half);
    });
  }
  return [Math.floor(x0), Math.floor(y0), Math.ceil(x1), Math.ceil(y1)];
}

/**
 * Sprays one stroke onto the canvas. Paint density falls off across the stroke and is turned
 * into grain by comparing it with per-pixel noise, so the edge breaks into specks rather than
 * blurring. Lanes of slow noise run along the stroke as bristle streaks.
 */
function spray(canvas, stroke) {
  const { x0, y0, width: W, height: H, scale, color, alpha } = canvas;
  const seed = stroke.seed ?? 1;
  const { length } = trace(stroke.pts);
  const n = Math.max(8, Math.ceil(length / 1.2) + 1);
  const center = resample(stroke.pts, n);
  const normals = normalsOf(center);
  const half = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    const t = i / (n - 1);
    half[i] = (ramp(stroke.width, t) / 2) * (1 + (stroke.wobble ?? 0.06) * (noise(t * (length / 90) + seed, seed * 1.3, seed + 3) - 0.5) * 2);
  }

  const cell = 10;
  const [bx0, by0, bx1, by1] = boundsOf([stroke], cell);
  const cols = Math.ceil((bx1 - bx0) / cell);
  const rows = Math.ceil((by1 - by0) / cell);
  const cells = new Array(cols * rows);
  for (let i = 0; i < n; i++) {
    if (half[i] < 0.05) continue;
    const reach = half[i] + 0.5;
    const ca = Math.max(0, Math.floor((center[i][0] - reach - bx0) / cell));
    const cb = Math.min(cols - 1, Math.floor((center[i][0] + reach - bx0) / cell));
    const ra = Math.max(0, Math.floor((center[i][1] - reach - by0) / cell));
    const rb = Math.min(rows - 1, Math.floor((center[i][1] + reach - by0) / cell));
    for (let r = ra; r <= rb; r++) for (let c = ca; c <= cb; c++) (cells[r * cols + c] ??= []).push(i);
  }

  const soft = stroke.soft ?? 0.6;
  const softMax = stroke.softMax ?? Infinity;
  const grain = stroke.grain ?? 0.92;
  const body = stroke.body ?? 0.95;
  const dry = stroke.dry ?? 0.35;
  const lanes = stroke.lanes ?? 7;
  const stretch = stroke.stretch ?? 260;
  const opacity = stroke.opacity ?? 1;
  const glow = stroke.glow ?? 0;
  const shade = stroke.shade ?? 0;
  const lightInk = rgb(stroke.light ?? "#ffffff");
  const darkInk = rgb(stroke.dark ?? "#2c2f6b");
  const fadeIn = stroke.fadeIn ?? 0.03;
  const fadeOut = stroke.fadeOut ?? 0;
  const axis = stroke.axis;
  const blur = 0.1 / scale;

  const px0 = Math.max(0, Math.floor((bx0 - x0) * scale));
  const px1 = Math.min(W, Math.ceil((bx1 - x0) * scale));
  const py0 = Math.max(0, Math.floor((by0 - y0) * scale));
  const py1 = Math.min(H, Math.ceil((by1 - y0) * scale));
  for (let py = py0; py < py1; py++) {
    const y = y0 + (py + 0.5) / scale;
    const row = Math.floor((y - by0) / cell);
    if (row < 0 || row >= rows) continue;
    for (let px = px0; px < px1; px++) {
      const x = x0 + (px + 0.5) / scale;
      const col = Math.floor((x - bx0) / cell);
      if (col < 0 || col >= cols) continue;
      const list = cells[row * cols + col];
      if (!list) continue;
      let u = 1;
      let hit = -1;
      for (let k = 0; k < list.length; k++) {
        const i = list[k];
        const dx = x - center[i][0];
        const dy = y - center[i][1];
        const v = Math.sqrt(dx * dx + dy * dy) / half[i];
        if (v < u) {
          u = v;
          hit = i;
        }
      }
      if (hit < 0) continue;
      const t = hit / (n - 1);
      const h = half[hit];
      const side = (x - center[hit][0]) * normals[hit][0] + (y - center[hit][1]) * normals[hit][1] < 0 ? -1 : 1;
      const across = u * side;
      const along = (t * length) / stretch;
      const fine = noise(across * lanes * 0.5 + seed * 7.1, along, seed);
      const broad = noise(across * 1.6 + seed * 3.3, along * 0.6 + 40, seed + 5);

      const feather = Math.min(soft, softMax / h);
      let density = body * (1 - step(1 - feather, 1, u));
      density *= 1 - dry * step(0.3, 0.85, fine) * (0.2 + 0.8 * u);
      density *= 0.86 + 0.14 * noise(x / 11, y / 11, seed + 13);
      density *= step(0, fadeIn, t);
      if (fadeOut) density *= 1 - step(1 - fadeOut, 1, t) * (0.35 + 0.65 * fine);
      if (density <= 0.004) continue;

      const speck = 0.5 * hash(px, py, seed) + 0.5 * noise(px / 2.3, py / 2.3, seed + 9);
      const cover = step(speck * grain - blur, speck * grain + blur, density) * opacity;
      if (cover <= 0.003) continue;

      const ink = inkAt(stroke.ink, axis ? clamp(((x - axis[0]) * (axis[2] - axis[0]) + (y - axis[1]) * (axis[3] - axis[1])) / ((axis[2] - axis[0]) ** 2 + (axis[3] - axis[1]) ** 2)) : t);
      const lit = glow * step(0.5, 0.95, broad) * (1 - u * u);
      const dim = shade * step(0.45, 0.95, 1 - broad) * (0.4 + 0.6 * u);
      const flick = 1 + 0.12 * (hash(px, py, seed + 21) - 0.5);
      const at = (py * W + px) * 3;
      const rest = 1 - cover;
      for (let k = 0; k < 3; k++) {
        let v = ink[k] + (lightInk[k] - ink[k]) * lit;
        v = (v + (darkInk[k] - v) * dim) * flick;
        color[at + k] = clamp(v) * cover + color[at + k] * rest;
      }
      alpha[py * W + px] = cover + alpha[py * W + px] * rest;
    }
  }
}

/** Paints `strokes` into one RGBA image covering their bounds, `scale` pixels per art unit. */
function paint(strokes, scale, frame, exact = false) {
  const flat = strokes.flatMap(strandsOf);
  let [x0, y0, x1, y1] = exact ? frame : boundsOf(flat);
  if (frame && !exact) {
    x0 = Math.max(x0, frame[0]);
    y0 = Math.max(y0, frame[1]);
    x1 = Math.min(x1, frame[2]);
    y1 = Math.min(y1, frame[3]);
  }
  const width = Math.ceil((x1 - x0) * scale);
  const height = Math.ceil((y1 - y0) * scale);
  const canvas = { x0, y0, width, height, scale, color: new Float32Array(width * height * 3), alpha: new Float32Array(width * height) };
  for (const stroke of flat) spray(canvas, stroke);
  const data = Buffer.alloc(width * height * 4);
  for (let i = 0; i < width * height; i++) {
    const a = canvas.alpha[i];
    if (a <= 0) continue;
    data[i * 4] = Math.round((canvas.color[i * 3] / a) * 255);
    data[i * 4 + 1] = Math.round((canvas.color[i * 3 + 1] / a) * 255);
    data[i * 4 + 2] = Math.round((canvas.color[i * 3 + 2] / a) * 255);
    data[i * 4 + 3] = Math.round(a * 255);
  }
  return { data, width, height, box: { x: x0, y: y0, width: x1 - x0, height: y1 - y0 } };
}

async function save(image, name, quality = 70) {
  const file = `${name}.webp`;
  const info = await sharp(image.data, { raw: { width: image.width, height: image.height, channels: 4 } })
    .webp({ quality, alphaQuality: 82, effort: 6, smartSubsample: true })
    .toFile(new URL(file, artDir).pathname);
  console.log(`${file}  ${image.width}x${image.height}  ${(info.size / 1024).toFixed(1)} KB`);
  return file;
}

/** The path a reveal mask follows, and how wide its stroke must be to uncover the whole brush. */
function revealOf(stroke) {
  const { length } = trace(stroke.pts);
  const count = Math.max(8, Math.round(length / 36));
  const center = resample(stroke.pts, count);
  const normals = normalsOf(center);
  let girth = 0;
  for (let i = 0; i < count; i++) {
    const t = i / (count - 1);
    const full = ramp(stroke.width, t);
    for (const strand of stroke.strands ?? [{}]) {
      girth = Math.max(girth, 2 * (Math.abs(ramp(strand.shift ?? 0, t)) + ramp(strand.share ?? 1, t) / 2) * full);
    }
  }
  girth = Math.ceil(girth + 6);
  const lead = [center[0][0] + normals[0][1] * girth, center[0][1] - normals[0][0] * girth];
  const last = count - 1;
  const tail = [center[last][0] - normals[last][1] * girth, center[last][1] + normals[last][0] * girth];
  return { path: smooth([lead, ...center, tail]), girth };
}

function place(part, { x, y, turn, scale }) {
  const cos = Math.cos((turn * Math.PI) / 180) * scale;
  const sin = Math.sin((turn * Math.PI) / 180) * scale;
  return {
    ...part,
    pts: part.pts.map(([px, py]) => [x + px * cos - py * sin, y + px * sin + py * cos]),
    width: part.width.map(([t, w]) => [t, w * scale]),
    softMax: (part.softMax ?? Infinity) * scale,
    stretch: (part.stretch ?? 260) * scale,
    axis: part.axis && [x + part.axis[0] * cos - part.axis[1] * sin, y + part.axis[0] * sin + part.axis[1] * cos, x + part.axis[2] * cos - part.axis[3] * sin, y + part.axis[2] * sin + part.axis[3] * cos],
  };
}

async function grainTile(size) {
  const data = Buffer.alloc(size * size * 4);
  for (let i = 0; i < size * size; i++) {
    const v = hash(i % size, Math.floor(i / size), 77);
    const w = hash(i % size, Math.floor(i / size), 78);
    const tone = v < 0.5 ? 0 : 255;
    data[i * 4] = data[i * 4 + 1] = data[i * 4 + 2] = tone;
    data[i * 4 + 3] = Math.round(w * w * 7) * 36;
  }
  const info = await sharp(data, { raw: { width: size, height: size, channels: 4 } })
    .png({ palette: true, colours: 16, effort: 10 })
    .toFile(new URL("grain.png", artDir).pathname);
  console.log(`grain.png  ${size}x${size}  ${(info.size / 1024).toFixed(1)} KB`);
}

/** Paints each layer of a scene and returns what the page needs to place and reveal it. */
async function render(name, scene) {
  const [x, y, width, height] = scene.box;
  const layers = [];
  for (const layer of scene.layers) {
    const image = paint([layer], scene.scale, [x - 8, y - 8, x + width + 8, y + height + 8]);
    const reveal = revealOf(layer);
    layers.push({
      id: layer.id,
      src: await save(image, `${name}-${layer.id}`),
      ...image.box,
      reveal: reveal.path,
      girth: reveal.girth,
      delay: layer.delay,
      time: layer.time,
    });
  }
  return { box: scene.box, layers };
}

/** Paints every frame of the antelope's stride into one strip, left to right. */
async function renderStride() {
  const poses = Array.from({ length: antelope.frames }, (_, i) => antelope.pose(i / antelope.frames).map((part) => place(part, antelope.place)));
  const box = poses.map((parts) => boundsOf(parts)).reduce((a, b) => [Math.min(a[0], b[0]), Math.min(a[1], b[1]), Math.max(a[2], b[2]), Math.max(a[3], b[3])]);
  const frames = poses.map((parts) => paint(parts, antelope.scale, box, true));
  const { width, height } = frames[0];
  const strip = Buffer.alloc(width * frames.length * height * 4);
  frames.forEach((frame, i) => {
    for (let y = 0; y < height; y++) frame.data.copy(strip, (y * width * frames.length + i * width) * 4, y * width * 4, (y + 1) * width * 4);
  });
  const src = await save({ data: strip, width: width * frames.length, height }, "hero-antelope", 80);
  return { src, ...frames[0].box, frames: frames.length, time: antelope.time };
}

await mkdir(artDir, { recursive: true });
const manifest = { hero: await render("hero", hero), bands: {} };
manifest.hero.antelope = await renderStride();
for (const [name, band] of Object.entries(bands)) manifest.bands[name] = await render(`band-${name}`, band);
await grainTile(128);
await writeFile(manifestFile, `${JSON.stringify(manifest, null, 2)}\n`);
