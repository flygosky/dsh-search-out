// Verify the upscale decision for representative selection sizes.
//
// Two independent decisions live here:
//   scaleForRect  - the OCR path; Windows OCR needs ~20px of glyph height
//   scaleForImage - the screenshot path; a vision encoder needs roughly one
//                   tile (384px) of long edge before text survives resampling
import { scaleForRect, scaleForImage } from '../lib/capture.js'

const cases = [
  [121, 149, 'tiny label'],
  [200, 40, 'single line'],
  [240, 60, 'one line + margin'],
  [381, 84, 'toolbar row'],
  [395, 121, 'two lines'],
  [424, 104, 'two lines wide'],
  [640, 360, 'small panel'],
  [900, 510, 'panel'],
  [2560, 1600, 'whole screen'],
]

let bad = 0
console.log('OCR path (scaleForRect)')
for (const [w, h, label] of cases) {
  const scale = scaleForRect({ w, h })
  const area = w * h
  const expected = area <= 240 * 160 ? 3 : area <= 500 * 320 ? 2 : 1
  const ok = scale === expected
  if (!ok) bad++
  console.log(`  ${String(w).padStart(4)}x${String(h).padStart(4)}  area=${String(area).padStart(7)}  scale=${scale}  ${ok ? 'ok' : 'MISMATCH expected ' + expected}  (${label})`)
}

// The screenshot path must leave a readable selection alone and enlarge a small
// one. Regression lock for "框选区域较小就无法识别图片": the image path used to
// force scale 1, so a 64x20 drag reached the model as a 738-byte thumbnail that
// the encoder flattened into a single patch.
//
// Expectations are the measured optimum from `node scripts/ab-filter.mjs`, not a
// guess: on a 221px-wide 9pt line the bicubic curve peaks at 4x (78%), and a
// 768px long-edge floor lands exactly there. The earlier 384px guess gave that
// selection only 2x, which is the size users reported as unreadable.
const imageCases = [
  [900, 400, 1, 'large panel stays 1x'],
  [959, 114, 1, 'wide one-line selection stays 1x (short edge must not force a scale)'],
  [800, 200, 1, 'long edge above the floor'],
  [768, 60, 1, 'exactly at the floor'],
  [580, 73, 2, 'just under the floor'],
  [400, 120, 2, 'two lines'],
  [351, 313, 3, 'small panel'],
  [240, 60, 4, 'one line of UI text'],
  [204, 97, 4, 'the size users reported as unreadable'],
  [120, 28, 7, 'short label'],
  [64, 20, 8, 'tiny label hits the step cap'],
  [32, 16, 8, 'icon-sized hits the step cap'],
  [8, 8, 8, 'smallest selectable box'],
]
console.log('\nScreenshot path (scaleForImage)')
for (const [w, h, expected, label] of imageCases) {
  const scale = scaleForImage({ w, h })
  const longEdge = Math.max(w, h) * scale
  const ok = scale === expected
  if (!ok) bad++
  console.log(`  ${String(w).padStart(4)}x${String(h).padStart(4)}  scale=${scale}  -> long edge ${String(longEdge).padStart(4)}  ${ok ? 'ok' : 'MISMATCH expected ' + expected}  (${label})`)
}

// Nothing may be *enlarged* past the edge cap (a full-screen selection at 1x is
// already wider than the cap and must pass through untouched), and a selection
// already at or above the legibility floor must never be enlarged at all.
console.log('\nInvariants')
for (const [w, h] of cases.concat(imageCases.map(([iw, ih]) => [iw, ih]))) {
  const s = scaleForImage({ w, h })
  if (s > 1 && Math.max(w, h) * s > 2400) { bad++; console.log(`  CAP VIOLATION ${w}x${h} scale=${s}`) }
  if (Math.max(w, h) >= 768 && s !== 1) { bad++; console.log(`  READABLE SELECTION ENLARGED ${w}x${h} scale=${s}`) }
  if (Math.max(w, h) < 768 && s < 2) { bad++; console.log(`  SMALL SELECTION NOT ENLARGED ${w}x${h} scale=${s}`) }
}
console.log(bad === 0 ? '  ok' : `  ${bad} violation(s)`)

console.log(bad === 0 ? '\nSCALE OK' : `\n${bad} mismatch(es)`)
process.exit(bad === 0 ? 0 : 1)
