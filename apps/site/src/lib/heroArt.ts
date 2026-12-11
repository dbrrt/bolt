type Pt = [number, number];
type Stops = [number, number][];

interface Brush {
  pts: Pt[];
  width: Stops;
  samples?: number;
  wobble?: number;
  caps?: [boolean, boolean];
}

interface Laid {
  center: Pt[];
  normals: Pt[];
  widths: number[];
}

const random = (seed: number) => () => {
  seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};

const dist = (a: Pt, b: Pt) => Math.hypot(b[0] - a[0], b[1] - a[1]);
const ease = (t: number) => t * t * (3 - 2 * t);

function curvePoint(p0: Pt, p1: Pt, p2: Pt, p3: Pt, u: number): Pt {
  const knot = (a: Pt, b: Pt) => Math.max(Math.sqrt(dist(a, b)), 1e-3);
  const t1 = knot(p0, p1);
  const t2 = t1 + knot(p1, p2);
  const t3 = t2 + knot(p2, p3);
  const t = t1 + (t2 - t1) * u;
  const mix = (a: Pt, b: Pt, ta: number, tb: number): Pt => [
    (a[0] * (tb - t) + b[0] * (t - ta)) / (tb - ta),
    (a[1] * (tb - t) + b[1] * (t - ta)) / (tb - ta),
  ];
  const a1 = mix(p0, p1, 0, t1);
  const a2 = mix(p1, p2, t1, t2);
  const a3 = mix(p2, p3, t2, t3);
  return mix(mix(a1, a2, 0, t2), mix(a2, a3, t1, t3), t1, t2);
}

/** Points spaced evenly along the centripetal Catmull-Rom curve through `pts`. */
function resample(pts: Pt[], count: number): Pt[] {
  const first = pts[0];
  const last = pts[pts.length - 1];
  const all: Pt[] = [
    [2 * first[0] - pts[1][0], 2 * first[1] - pts[1][1]],
    ...pts,
    [2 * last[0] - pts[pts.length - 2][0], 2 * last[1] - pts[pts.length - 2][1]],
  ];
  const dense: Pt[] = [];
  for (let i = 1; i < all.length - 2; i++) {
    for (let k = 0; k < 24; k++) dense.push(curvePoint(all[i - 1], all[i], all[i + 1], all[i + 2], k / 24));
  }
  dense.push(last);
  const run = [0];
  for (let i = 1; i < dense.length; i++) run.push(run[i - 1] + dist(dense[i - 1], dense[i]));
  const total = run[run.length - 1];
  const out: Pt[] = [];
  let j = 0;
  for (let i = 0; i < count; i++) {
    const want = (total * i) / (count - 1);
    while (j < run.length - 2 && run[j + 1] < want) j++;
    const span = run[j + 1] - run[j] || 1;
    const f = Math.min(1, Math.max(0, (want - run[j]) / span));
    out.push([dense[j][0] + (dense[j + 1][0] - dense[j][0]) * f, dense[j][1] + (dense[j + 1][1] - dense[j][1]) * f]);
  }
  return out;
}

function normalsOf(center: Pt[]): Pt[] {
  return center.map((_, i) => {
    const a = center[Math.max(0, i - 1)];
    const b = center[Math.min(center.length - 1, i + 1)];
    const len = dist(a, b) || 1;
    return [-(b[1] - a[1]) / len, (b[0] - a[0]) / len];
  });
}

function widthAt(stops: Stops, t: number): number {
  if (t <= stops[0][0]) return stops[0][1];
  for (let i = 1; i < stops.length; i++) {
    if (t <= stops[i][0]) {
      const [ta, wa] = stops[i - 1];
      const [tb, wb] = stops[i];
      return wa + (wb - wa) * ease((t - ta) / (tb - ta));
    }
  }
  return stops[stops.length - 1][1];
}

/** A smooth path through `points`, written with relative cubic segments. */
function smooth(points: Pt[], closed: boolean, digits: number): string {
  const n = points.length;
  const at = (i: number) => (closed ? points[((i % n) + n) % n] : points[Math.max(0, Math.min(n - 1, i))]);
  const scale = 10 ** digits;
  const snap = (v: number) => Math.round(v * scale) / scale;
  let cx = snap(points[0][0]);
  let cy = snap(points[0][1]);
  let d = `M${cx} ${cy}`;
  const rel = (p: Pt) => `${snap(p[0] - cx)} ${snap(p[1] - cy)}`;
  for (let i = 0; i < (closed ? n : n - 1); i++) {
    const p0 = at(i - 1);
    const p1 = at(i);
    const p2 = at(i + 1);
    const p3 = at(i + 2);
    const chord = dist(p1, p2);
    const a = chord / (3 * Math.max(dist(p0, p1) + chord, 1e-6));
    const b = chord / (3 * Math.max(chord + dist(p2, p3), 1e-6));
    const c1: Pt = [p1[0] + (p2[0] - p0[0]) * a, p1[1] + (p2[1] - p0[1]) * a];
    const c2: Pt = [p2[0] - (p3[0] - p1[0]) * b, p2[1] - (p3[1] - p1[1]) * b];
    d += `c${rel(c1)} ${rel(c2)} ${rel(p2)}`;
    cx = snap(cx + snap(p2[0] - cx));
    cy = snap(cy + snap(p2[1] - cy));
  }
  return (closed ? `${d}z` : d).replace(/ -/g, "-");
}

function lay(brush: Brush, rand: () => number): Laid {
  const count = brush.samples ?? 24;
  const center = resample(brush.pts, count);
  const normals = normalsOf(center);
  const wobble = brush.wobble ?? 0;
  const phase = rand() * 6.28;
  const beat = 2 + rand() * 2;
  const widths = center.map((_, i) => {
    const t = i / (count - 1);
    const shake = 1 + wobble * (Math.sin(phase + t * beat * 6.28) * 0.6 + Math.sin(phase * 1.7 + t * beat * 15.1) * 0.4);
    return Math.max(0, widthAt(brush.width, t) * shake);
  });
  return { center, normals, widths };
}

function outline(laid: Laid, caps: [boolean, boolean], digits: number): string {
  const { center, normals, widths } = laid;
  const n = center.length;
  const side = (sign: number) => center.map((p, i): Pt => [p[0] + normals[i][0] * widths[i] * 0.5 * sign, p[1] + normals[i][1] * widths[i] * 0.5 * sign]);
  const left = side(1);
  const right = side(-1).reverse();
  const cap = (i: number, sign: number): Pt => [
    center[i][0] + normals[i][1] * sign * widths[i] * 0.5,
    center[i][1] - normals[i][0] * sign * widths[i] * 0.5,
  ];
  const ring: Pt[] = [...left];
  if (caps[1] && widths[n - 1] > 1) ring.push(cap(n - 1, 1));
  ring.push(...right);
  if (caps[0] && widths[0] > 1) ring.push(cap(0, -1));
  const clean = ring.filter((p, i) => dist(p, ring[(i + 1) % ring.length]) > 0.2);
  return smooth(clean, true, digits);
}

function stroke(brush: Brush, rand: () => number, digits = 1): string {
  return outline(lay(brush, rand), brush.caps ?? [false, false], digits);
}

/** A thinner stroke riding inside `laid`, `u` widths off its centre, between `from` and `to`. */
function streak(laid: Laid, u: number, from: number, to: number, weight: number, digits: number): string {
  const n = laid.center.length;
  const a = Math.round(from * (n - 1));
  const b = Math.round(to * (n - 1));
  const center: Pt[] = [];
  const widths: number[] = [];
  for (let i = a; i <= b; i++) {
    const t = (i - a) / (b - a);
    center.push([
      laid.center[i][0] + laid.normals[i][0] * laid.widths[i] * u,
      laid.center[i][1] + laid.normals[i][1] * laid.widths[i] * u,
    ]);
    widths.push(laid.widths[i] * weight * Math.sin(Math.PI * t) ** 0.6);
  }
  return outline({ center, normals: normalsOf(center), widths }, [false, false], digits);
}

interface RibbonSpec {
  id: string;
  tone: string;
  pts: Pt[];
  width: Stops;
  delay: number;
  duration: number;
  streaks: number;
  seed: number;
}

export interface Ribbon {
  id: string;
  tone: string;
  body: string;
  lights: string[];
  shades: string[];
  reveal: string;
  girth: number;
  delay: number;
  duration: number;
}

function ribbon(spec: RibbonSpec): Ribbon {
  const rand = random(spec.seed);
  const length = spec.pts.slice(1).reduce((sum, p, i) => sum + dist(spec.pts[i], p), 0);
  const laid = lay({ pts: spec.pts, width: spec.width, samples: Math.max(16, Math.round(length / 34)), wobble: 0.05 }, rand);
  const lights: string[] = [];
  const shades: string[] = [];
  for (let i = 0; i < spec.streaks; i++) {
    const from = rand() * 0.55;
    const to = Math.min(1, from + 0.25 + rand() * 0.5);
    const light = i % 2 === 0;
    const u = (light ? -1 : 1) * (0.08 + rand() * 0.3);
    (light ? lights : shades).push(streak(laid, u, from, to, 0.05 + rand() * 0.13, 0));
  }
  const girth = Math.max(...laid.widths);
  const n = laid.center.length;
  const head = laid.center[0];
  const tail = laid.center[n - 1];
  const lead: Pt = [head[0] + laid.normals[0][1] * girth, head[1] - laid.normals[0][0] * girth];
  const trail: Pt = [tail[0] - laid.normals[n - 1][1] * girth, tail[1] + laid.normals[n - 1][0] * girth];
  return {
    id: spec.id,
    tone: spec.tone,
    body: outline(laid, [false, false], 0),
    lights,
    shades,
    reveal: smooth([lead, ...laid.center, trail], false, 0),
    girth: Math.ceil(girth * 1.25 + 8),
    delay: spec.delay,
    duration: spec.duration,
  };
}

const ribbons: RibbonSpec[] = [
  {
    id: "deep",
    tone: "deep",
    pts: [[-120, 660], [-20, 610], [42, 470], [40, 300], [70, 150], [128, 96], [176, 160], [186, 300], [214, 372], [262, 300], [300, 190], [400, 104], [540, 72], [668, 92]],
    width: [[0, 0], [0.1, 62], [0.6, 74], [0.85, 46], [1, 0]],
    delay: 0,
    duration: 950,
    streaks: 7,
    seed: 11,
  },
  {
    id: "pale",
    tone: "pale",
    pts: [[-110, 520], [-10, 500], [70, 400], [96, 270], [150, 230], [200, 300], [250, 250], [300, 150], [420, 60], [560, 44], [690, 78]],
    width: [[0, 0], [0.12, 40], [0.55, 52], [0.85, 30], [1, 0]],
    delay: 0,
    duration: 950,
    streaks: 5,
    seed: 23,
  },
  {
    id: "mist",
    tone: "mist",
    pts: [[-90, 380], [20, 330], [120, 380], [220, 420], [280, 330], [330, 220], [440, 150], [560, 132], [680, 118]],
    width: [[0, 0], [0.15, 18], [0.6, 26], [1, 0]],
    delay: 0,
    duration: 1000,
    streaks: 2,
    seed: 37,
  },
  {
    id: "amber",
    tone: "amber",
    pts: [[-100, 250], [20, 300], [150, 290], [270, 220], [400, 150], [540, 112], [660, 106], [730, 112]],
    width: [[0, 0], [0.12, 30], [0.55, 50], [0.86, 34], [1, 8]],
    delay: 0,
    duration: 1000,
    streaks: 6,
    seed: 41,
  },
  {
    id: "flare",
    tone: "flare",
    pts: [[430, 196], [520, 150], [620, 132], [720, 136]],
    width: [[0, 0], [0.4, 22], [1, 0]],
    delay: 520,
    duration: 480,
    streaks: 2,
    seed: 53,
  },
];

interface Limb extends Brush {
  far?: boolean;
}

const antelopeParts: Limb[] = [
  { far: true, pts: [[98, -75], [97, -104], [86, -130], [82, -154], [92, -174]], width: [[0, 6.5], [0.5, 4.5], [1, 1.2]], samples: 14 },
  { far: true, pts: [[50, 12], [70, 36], [90, 46], [78, 62], [70, 70]], width: [[0, 17], [0.4, 8.5], [0.8, 5.5], [1, 5]], samples: 14, caps: [false, true] },
  { far: true, pts: [[-50, 8], [-78, 30], [-100, 40], [-126, 46], [-140, 46]], width: [[0, 26], [0.4, 11], [0.75, 6], [1, 5]], samples: 14, caps: [false, true] },
  { pts: [[-70, 0], [-58, -12], [-64, -26], [-80, -30]], width: [[0, 8], [0.5, 6], [1, 1.5]], samples: 10 },
  { pts: [[-70, 6], [-40, -2], [0, -3], [38, 2], [66, 10]], width: [[0, 30], [0.16, 50], [0.5, 39], [0.82, 54], [1, 36]], samples: 22, caps: [true, true], wobble: 0.015 },
  { pts: [[44, 0], [62, -26], [80, -48], [94, -62]], width: [[0, 40], [0.5, 25], [1, 18]], samples: 12, caps: [false, true] },
  { pts: [[86, -70], [104, -66], [122, -58], [136, -48]], width: [[0, 16], [0.3, 21], [0.75, 13], [1, 9]], samples: 12, caps: [true, true] },
  { pts: [[90, -74], [80, -84], [68, -94]], width: [[0, 3], [0.45, 10], [1, 0.5]], samples: 9 },
  { pts: [[94, -76], [88, -104], [70, -128], [62, -152], [70, -174]], width: [[0, 7], [0.5, 5], [1, 1.2]], samples: 14 },
  { pts: [[52, 14], [76, 32], [100, 36], [124, 30], [140, 24]], width: [[0, 19], [0.35, 9.5], [0.75, 6], [1, 5.5]], samples: 14, caps: [false, true] },
  { pts: [[-52, 6], [-80, 20], [-106, 28], [-134, 26], [-150, 22]], width: [[0, 30], [0.4, 12.5], [0.75, 6.5], [1, 5.5]], samples: 14, caps: [false, true] },
];

function antelope() {
  const rand = random(7);
  const near: string[] = [];
  const far: string[] = [];
  let torso: Laid | undefined;
  for (const part of antelopeParts) {
    const laid = lay(part, rand);
    if (part.width.some(([, w]) => w > 45)) torso = laid;
    (part.far ? far : near).push(outline(laid, part.caps ?? [false, false], 1));
  }
  const lights: string[] = [];
  const shades: string[] = [];
  if (torso) {
    lights.push(streak(torso, -0.26, 0.08, 0.9, 0.16, 1), streak(torso, -0.08, 0.3, 0.98, 0.07, 1));
    shades.push(streak(torso, 0.3, 0.1, 0.8, 0.13, 1));
  }
  return { near: near.join(""), far: far.join(""), lights, shades };
}

const inks: Record<string, [number, number, number, number]> = {
  deep: [0, 620, 640, 60],
  pale: [0, 500, 680, 60],
  mist: [0, 380, 680, 120],
  amber: [0, 300, 730, 110],
  flare: [430, 190, 720, 136],
  antelope: [-150, 20, 140, -60],
};

export const heroArt = {
  width: 1440,
  height: 700,
  inks,
  ribbons: ribbons.map(ribbon),
  antelope: antelope(),
  place: { x: 800, y: 108, turn: -8, scale: 1 },
};
