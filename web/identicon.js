// Deterministic SVG identicons for tag UIDs, so different cards are easy to
// tell apart at a glance. The same UID always yields the same icon.
//
// Designed to be scanned, not studied: a bold mirrored silhouette in one
// color on a dark tile, with a single accent band across one row. That gives
// three things to recognize at a glance (tile color, shape, band color and
// position) without per-cell speckle.
//
// Colors come from the Apollo palette by AdamCYounis
// (https://lospec.com/palette-list/apollo): a main ramp for the tile and
// silhouette, and a second, different ramp for the band. Six ramps give 30
// ordered pairs, and every icon stays within one cohesive palette.

const GRID = 5;
const HALF = Math.ceil(GRID / 2);

// Apollo's six chromatic ramps, darkest to lightest. (Its grey ramp is left
// out: grey icons read as "disabled" next to the removed-tag state.)
export const RAMPS = Object.freeze([
  ["#172038", "#253a5e", "#3c5e8b", "#4f8fba", "#73bed3", "#a4dddb"], // blue
  ["#19332d", "#25562e", "#468232", "#75a743", "#a8ca58", "#d0da91"], // green
  ["#4d2b32", "#7a4841", "#ad7757", "#c09473", "#d7b594", "#e7d5b3"], // tan
  ["#341c27", "#602c2c", "#884b2b", "#be772b", "#de9e41", "#e8c170"], // amber
  ["#241527", "#411d31", "#752438", "#a53030", "#cf573c", "#da863e"], // red
  ["#1e1d39", "#402751", "#7a367b", "#a23e8c", "#c65197", "#df84a5"], // magenta
]);

// Cell kinds and the (0-based) ramp step each one uses. The tile background
// is the main ramp's darkest step, 0.
const EMPTY = 0;
const BODY = 1;   // main ramp, step 4
const ACCENT = 2; // accent ramp, step 4

const MIN_BODY = 5; // of the 15 free cells, so no silhouette is a few dots

// 32-bit FNV-1a over the bytes, starting from `seed`.
function fnv1a(bytes, seed) {
  let h = seed >>> 0;
  for (const b of bytes) {
    h ^= b;
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  // Final avalanche so short inputs (4-byte UIDs) still spread every bit.
  h ^= h >>> 16;
  h = Math.imul(h, 0x85ebca6b) >>> 0;
  h ^= h >>> 13;
  h = Math.imul(h, 0xc2b2ae35) >>> 0;
  h ^= h >>> 16;
  return h >>> 0;
}

// Pure description of the icon: the main and accent ramp indices, the
// accent row, and a GRID*GRID array of EMPTY, BODY or ACCENT.
export function identiconModel(bytes) {
  const a = fnv1a(bytes, 0x811c9dc5);
  const b = fnv1a(bytes, 0x9e3779b9);
  const c = fnv1a(bytes, 0x7f4a7c15);
  const ramp = a % RAMPS.length;
  const accentRamp = (ramp + 1 + ((a >>> 8) % (RAMPS.length - 1))) % RAMPS.length;

  // Silhouette: one bit per free cell (about half filled), mirrored.
  let shape = b & 0x7fff;
  const count = (m) => m.toString(2).split("").filter((d) => d === "1").length;
  // Too sparse: add a center column, then a center cross, so the shape
  // always has a spine.
  if (count(shape) < MIN_BODY) shape |= 0b100_100_100_100_100;
  if (count(shape) < MIN_BODY) shape |= 0b000_000_111_000_000;

  const cells = new Array(GRID * GRID).fill(EMPTY);
  for (let y = 0; y < GRID; y++) {
    for (let x = 0; x < HALF; x++) {
      // Bit layout: three bits per row, the center column (x = 2) highest.
      if (!(shape & (1 << (y * HALF + (HALF - 1 - x))))) continue;
      cells[y * GRID + x] = BODY;
      cells[y * GRID + (GRID - 1 - x)] = BODY;
    }
  }

  // Accent band: the filled cells of one row take the accent color. Start
  // from a hashed row and move down to the first row that has any.
  let accentRow = c % GRID;
  for (let i = 0; i < GRID; i++) {
    const y = (accentRow + i) % GRID;
    if (cells.slice(y * GRID, y * GRID + GRID).some(Boolean)) {
      accentRow = y;
      break;
    }
  }
  for (let x = 0; x < GRID; x++) {
    if (cells[accentRow * GRID + x]) cells[accentRow * GRID + x] = ACCENT;
  }

  return { ramp, accentRamp, accentRow, cells };
}

// SVG markup for `bytes`. Contains only generated values (palette constants
// and numbers), never input text, so it is safe to assign to innerHTML.
export function identiconSvg(bytes, size = 48) {
  const { ramp, accentRamp, cells } = identiconModel(bytes);
  const main = RAMPS[ramp];
  const fill = { [BODY]: main[4], [ACCENT]: RAMPS[accentRamp][4] };
  const pad = 0.5;
  const view = GRID + pad * 2;
  const rects = [];
  cells.forEach((kind, i) => {
    if (kind === EMPTY) return;
    const x = (i % GRID) + pad;
    const y = Math.floor(i / GRID) + pad;
    rects.push(`<rect x="${x}" y="${y}" width="1.02" height="1.02" fill="${fill[kind]}"/>`);
  });
  return (
    `<svg xmlns="http://www.w3.org/2000/svg" width="${size}" height="${size}" ` +
    `viewBox="0 0 ${view} ${view}" aria-hidden="true">` +
    `<rect width="${view}" height="${view}" rx="1.2" fill="${main[0]}"/>` +
    rects.join("") +
    `</svg>`
  );
}
