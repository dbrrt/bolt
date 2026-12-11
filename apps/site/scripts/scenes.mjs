// What the brush art shows. Coordinates are art units, 1440 to the full width of the page.

const lilac = [
  [0, "#a39df2"],
  [0.5, "#b6adf6"],
  [1, "#c9b9f5"],
];
const gold = [
  [0, "#ffd76a"],
  [0.55, "#ffc441"],
  [1, "#fbab2d"],
];
const ember = [
  [0, "#fba63c"],
  [1, "#f27a2c"],
];

const lilacStrands = [
  { ink: lilac, opacity: 0.84, soft: 0.78, dry: 0.36, glow: 0.3, shade: 0.34, dark: "#6f66c9" },
  { shift: 0.27, share: 0.34, sway: 0.06, ink: "#8a84d6", opacity: 0.46, soft: 0.95, dry: 0.55 },
  { shift: -0.2, share: 0.42, sway: 0.08, ink: "#ffffff", opacity: 0.42, soft: 1, dry: 0.5 },
  { shift: 0.04, share: 0.24, sway: 0.16, span: [0.04, 0.58], ink: "#f2b9e4", opacity: 0.62, soft: 1, dry: 0.5 },
  { shift: -0.1, share: 0.2, sway: 0.14, span: [0.5, 1], ink: "#f2b9e4", opacity: 0.55, soft: 1, dry: 0.5 },
];
const goldStrands = [
  { ink: gold, opacity: 0.93, soft: 0.7, dry: 0.34, glow: 0.3, light: "#fff3cc", shade: 0.3, dark: "#ec8c26" },
  { shift: 0.24, share: 0.36, sway: 0.12, ink: ember, opacity: 0.66, soft: 0.95, dry: 0.5 },
  { shift: -0.18, share: 0.3, sway: 0.16, span: [0, 0.62], ink: "#fff1c4", opacity: 0.72, soft: 1, dry: 0.55 },
  { shift: -0.24, share: 0.26, sway: 0.14, span: [0.5, 1], ink: "#fff1c4", opacity: 0.7, soft: 1, dry: 0.55 },
];
const pearlStrands = [
  { ink: "#efedff", opacity: 0.85, soft: 0.85, dry: 0.5, shade: 0.4, dark: "#a39fdc" },
  { shift: -0.18, share: 0.4, sway: 0.08, ink: "#ffffff", opacity: 0.9, soft: 0.9, dry: 0.5 },
];
const coralStrands = [
  { ink: [[0, "#ffb65c"], [1, "#f58a4b"]], opacity: 0.85, soft: 0.85, dry: 0.5, glow: 0.3, light: "#ffe7c2", fadeOut: 0.2 },
  { shift: -0.2, share: 0.36, sway: 0.1, ink: "#ffe3c4", opacity: 0.7, soft: 1, dry: 0.6 },
];

// The hero keeps its top 230 units clear of the page content: the antelope and the crest of the
// brush live there. Lower down, strokes stay left of x = 300 or right of x = 1150.
export const hero = {
  box: [0, 0, 1440, 700],
  scale: 1.25,
  layers: [
    {
      id: "lilac",
      seed: 3,
      delay: 0,
      time: 950,
      pts: [[-43, 522], [-30, 532], [-11, 532], [9, 521], [21, 497], [19, 467], [-2, 440], [-38, 426], [-80, 433], [-116, 465], [-131, 516], [-116, 572], [-70, 616], [-2, 631], [69, 606], [121, 543], [133, 456], [96, 369], [14, 310], [40, 170], [96, 100], [146, 160], [160, 300], [190, 384], [236, 322], [270, 236], [340, 176], [470, 152], [610, 142], [750, 138], [880, 140], [1000, 150], [1100, 170], [1190, 210], [1270, 280], [1350, 370], [1470, 440], [1570, 474]],
      width: [[0, 0], [0.03, 22], [0.06, 36], [0.1, 50], [0.18, 92], [0.28, 108], [0.39, 96], [0.49, 74], [0.57, 84], [0.7, 72], [0.85, 76], [0.91, 104], [1, 70]],
      strands: lilacStrands,
    },
    {
      id: "pearl",
      seed: 5,
      delay: 0,
      time: 1000,
      pts: [[-100, 404], [30, 352], [130, 392], [226, 440], [290, 372], [332, 262], [420, 204], [540, 174], [680, 160], [820, 157], [960, 164], [1080, 182], [1180, 226], [1250, 300], [1320, 400], [1420, 470], [1540, 500]],
      width: [[0, 0], [0.1, 34], [0.5, 44], [0.85, 38], [1, 20]],
      strands: pearlStrands,
    },
    {
      id: "gold",
      seed: 7,
      delay: 0,
      time: 1000,
      pts: [[-130, 292], [-10, 336], [110, 332], [220, 284], [320, 240], [430, 206], [550, 186], [680, 178], [810, 175], [940, 180], [1050, 194], [1150, 222], [1240, 274], [1330, 356], [1440, 440], [1560, 500]],
      width: [[0, 0], [0.07, 56], [0.3, 80], [0.46, 56], [0.6, 52], [0.72, 54], [0.86, 80], [1, 50]],
      strands: goldStrands,
    },
    {
      id: "coral",
      seed: 9,
      delay: 520,
      time: 480,
      pts: [[560, 176], [700, 160], [840, 155], [960, 162], [1070, 182], [1160, 220], [1235, 286], [1300, 368], [1380, 440]],
      width: [[0, 0], [0.3, 32], [0.7, 28], [1, 0]],
      strands: coralStrands,
    },
  ],
};

const coat = { ink: [[0, "#f9a826"], [0.5, "#f47d20"], [1, "#e2491f"]], axis: [-150, 20, 140, -60], soft: 0.5, softMax: 2.4, grain: 0.85, body: 1, dry: 0.12, stretch: 90, wobble: 0.02 };
const farCoat = { ...coat, ink: [[0, "#d9731a"], [1, "#b8401a"]] };

/** A value that eases through `keys`, one per quarter of the stride, and loops. */
function stride(keys, phase) {
  const f = (((phase % 1) + 1) % 1) * keys.length;
  const i = Math.floor(f);
  const u = f - i;
  const at = (k) => keys[(i + k + keys.length) % keys.length];
  const [a, b, c, d] = [at(-1), at(0), at(1), at(2)];
  return 0.5 * (2 * b + (c - a) * u + (2 * a - 5 * b + 4 * c - d) * u * u + (3 * b - a - 3 * c + d) * u * u * u);
}

/** Joints of a leg hanging from `root`: each bone has a length and a heading (0 forward, 90 down). */
function leg(root, bones, phase) {
  const pts = [root];
  for (const [length, headings] of bones) {
    const turn = (stride(headings, phase) * Math.PI) / 180;
    const [x, y] = pts[pts.length - 1];
    pts.push([x + Math.cos(turn) * length, y + Math.sin(turn) * length]);
  }
  return pts;
}

// Stride quarters: stretched in flight, fore feet landing, gathered, hind feet pushing off.
const hindBones = [
  [36, [150, 118, 62, 108]],
  [26, [178, 190, 128, 150]],
  [28, [166, 150, 62, 118]],
  [16, [160, 170, 40, 150]],
];
const foreBones = [
  [42, [30, 82, 118, 28]],
  [36, [-8, 92, 178, 104]],
  [15, [-20, 60, 205, 130]],
];
const hindWidth = [[0, 30], [0.34, 13.5], [0.58, 8], [0.85, 5.8], [1, 6.5]];
const foreWidth = [[0, 19], [0.4, 9.5], [0.78, 6], [1, 6]];

/** The antelope's brush strokes at one moment of its stride, far side first. */
function pose(phase) {
  const arch = stride([0, -2, -7, -2], phase);
  const tuck = stride([0, 2, 7, 2], phase);
  const nod = [stride([4, 2, -4, 0], phase), stride([5, 6, -6, -2], phase)];
  const pitch = (stride([0, 5, 1, -6], phase) * Math.PI) / 180;
  const bob = stride([-3, 2, 4, 0], phase);
  const head = ([x, y]) => [x + nod[0], y + nod[1]];
  const lag = phase - 0.09;
  const parts = [
    { ...farCoat, seed: 31, pts: [[98, -75], [97, -102], [87, -126], [83, -146], [92, -162]].map(head), width: [[0, 6.5], [0.5, 4.6], [1, 1.4]] },
    { ...farCoat, seed: 32, pts: leg([50, 12], foreBones, lag), width: foreWidth.map(([t, w]) => [t, w * 0.9]) },
    { ...farCoat, seed: 33, pts: leg([-47 + tuck, 8], hindBones, lag), width: hindWidth.map(([t, w]) => [t, w * 0.9]) },
    { ...coat, seed: 34, pts: [[-70 + tuck, 0], [-58 + tuck, -12], [-64 + tuck, -26 + stride([0, 6, 12, 3], phase)], [-80 + tuck, -30 + stride([0, 10, 20, 5], phase)]], width: [[0, 8], [0.5, 6], [1, 1.5]] },
    { ...coat, seed: 35, pts: [[-68 + tuck, 5], [-36 + tuck / 2, -3 + arch], [2, -3 + arch], [40, 3 + arch / 2], [64, 9]], width: [[0, 30], [0.16, 49], [0.52, 36], [0.84, 55], [1, 36]], glow: 0.5, light: "#ffd98a", shade: 0.35, dark: "#c4501a", lanes: 5 },
    { ...coat, seed: 36, pts: [[44, 0], [62 + nod[0] / 3, -26 + nod[1] / 3], [78 + nod[0] * 0.7, -47 + nod[1] * 0.7], head([90, -62])], width: [[0, 40], [0.5, 25], [1, 18]] },
    { ...coat, seed: 37, pts: [[82, -67], [102, -66], [122, -58], [137, -48]].map(head), width: [[0, 15], [0.3, 21], [0.75, 13], [1, 9]] },
    { ...coat, seed: 38, pts: [[90, -74], [80, -84], [68, -94]].map(head), width: [[0, 3], [0.45, 10], [1, 0.8]] },
    { ...coat, seed: 39, pts: [[94, -76], [89, -102], [72, -125], [64, -146], [71, -164]].map(head), width: [[0, 7], [0.5, 5], [1, 1.4]] },
    { ...coat, seed: 40, pts: leg([52, 14], foreBones, phase), width: foreWidth },
    { ...coat, seed: 41, pts: leg([-50 + tuck, 4], hindBones, phase), width: hindWidth },
    { seed: 42, pts: [[-46 + tuck, 15], [-10, 11 + arch], [26, 17 + arch / 2], [50, 26]], width: [[0, 0], [0.4, 11], [1, 0]], ink: "#ffe0ad", opacity: 0.6, soft: 1, grain: 0.9, dry: 0.3, stretch: 60 },
  ];
  const cos = Math.cos(pitch);
  const sin = Math.sin(pitch);
  return parts.map((part) => ({ ...part, pts: part.pts.map(([x, y]) => [x * cos - y * sin, x * sin + y * cos + bob]) }));
}

export const antelope = {
  scale: 2.2,
  frames: 10,
  time: 720,
  place: { x: 800, y: 116, turn: -8, scale: 0.62 },
  pose,
};

// Band coordinates are measured from the bottom edge of the section the band hangs from.
// A band crosses the page in the gap between two sections and swings away in the side gutters.
export const bands = {
  install: {
    box: [0, -290, 1440, 610],
    scale: 1,
    layers: [
      {
        id: "lilac",
        seed: 13,
        delay: 0,
        time: 1300,
        pts: [[1530, -260], [1420, -200], [1340, -110], [1250, -36], [1120, 6], [960, 18], [760, 20], [560, 24], [380, 38], [220, 66], [90, 110], [-20, 170], [-120, 230]],
        width: [[0, 46], [0.25, 92], [0.5, 70], [0.68, 70], [0.86, 100], [1, 60]],
        strands: lilacStrands,
      },
      {
        id: "gold",
        seed: 15,
        delay: 140,
        time: 1300,
        pts: [[1530, -200], [1430, -150], [1350, -70], [1260, -14], [1120, 22], [960, 36], [760, 40], [560, 40], [380, 50], [230, 80], [100, 130], [-10, 200], [-120, 270]],
        width: [[0, 20], [0.3, 40], [0.7, 34], [1, 22]],
        strands: goldStrands,
      },
    ],
  },
  bench: {
    box: [0, -260, 1440, 590],
    scale: 1,
    layers: [
      {
        id: "gold",
        seed: 17,
        delay: 0,
        time: 1300,
        pts: [[-120, -230], [-20, -170], [70, -96], [170, -40], [320, -10], [520, 0], [720, -6], [920, -12], [1100, 0], [1240, 34], [1340, 96], [1420, 176], [1540, 250]],
        width: [[0, 50], [0.2, 84], [0.4, 64], [0.62, 62], [0.86, 90], [1, 56]],
        strands: goldStrands,
      },
      {
        id: "pearl",
        seed: 19,
        delay: 140,
        time: 1300,
        pts: [[-120, -170], [0, -130], [100, -70], [220, -36], [400, -24], [600, -22], [800, -26], [980, -18], [1120, 6], [1230, 50], [1320, 120], [1400, 210], [1520, 290]],
        width: [[0, 22], [0.3, 42], [0.7, 36], [1, 24]],
        strands: [
          { ink: lilac, opacity: 0.8, soft: 0.85, dry: 0.45, glow: 0.3 },
          { shift: -0.18, share: 0.4, sway: 0.1, ink: "#ffffff", opacity: 0.6, soft: 1, dry: 0.5 },
        ],
      },
    ],
  },
  contract: {
    box: [0, -370, 1440, 420],
    scale: 1,
    layers: [
      {
        id: "lilac",
        seed: 21,
        delay: 0,
        time: 1300,
        pts: [[1540, -340], [1450, -280], [1360, -190], [1280, -100], [1150, -50], [960, -34], [760, -36], [560, -40], [380, -36], [200, -26], [60, -10], [-100, 6]],
        width: [[0, 42], [0.2, 84], [0.42, 62], [0.8, 58], [1, 44]],
        strands: lilacStrands,
      },
      {
        id: "coral",
        seed: 23,
        delay: 140,
        time: 1300,
        pts: [[1540, -270], [1460, -220], [1380, -140], [1290, -70], [1150, -28], [960, -16], [760, -20], [560, -28], [380, -24], [200, -14], [40, 0], [-100, 14]],
        width: [[0, 16], [0.3, 32], [0.7, 28], [1, 16]],
        strands: coralStrands,
      },
    ],
  },
};
