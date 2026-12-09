/**
 * Screen capture + region crop.
 *
 * The selector UI shows a *frozen* screenshot and lets the user drag a region on
 * it, so capture happens before any overlay is shown: no window can occlude the
 * pixels being selected, and screen->image coordinates map 1:1.
 */
import { existsSync, readdirSync, rmSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { asset } from './paths.js'
import { runPowerShell } from './exec.js'
import { tempDir, tempFile } from './tmp.js'

const KEEP_SHOTS = 6

/** Keep the scratch directory small: full-screen PNGs are large and only the newest matter. */
function pruneOldShots() {
  let names = []
  try {
    names = readdirSync(tempDir()).filter((name) => name.startsWith('screen-'))
  } catch {
    return
  }
  if (names.length <= KEEP_SHOTS) return
  const sorted = names
    .map((name) => ({ name, mtime: statSync(join(tempDir(), name)).mtimeMs }))
    .sort((a, b) => b.mtime - a.mtime)
  for (const entry of sorted.slice(KEEP_SHOTS)) {
    try {
      rmSync(join(tempDir(), entry.name), { force: true })
    } catch {
      // a shot still held open by the selector is fine; the next pass removes it
    }
  }
}

/**
 * Capture the whole virtual desktop (all monitors).
 * @returns {Promise<{path: string, rect: {x: number, y: number, w: number, h: number}}>}
 */
export async function captureScreen() {
  // unique name per capture: a selector that is still open keeps its PNG locked
  // until it is disposed, and reusing one file made every second capture fail
  // with a generic GDI+ error
  const path = tempFile(`screen-${Date.now().toString(36)}.png`)
  const { stdout } = await runPowerShell(asset('ps', 'capture.ps1'), ['-Out', path], { timeoutMs: 20000 })
  const [x, y, w, h] = stdout.split(',').map(Number)
  if (![x, y, w, h].every((n) => Number.isFinite(n)) || w <= 0 || h <= 0) {
    throw new Error(`capture returned an unusable rectangle: "${stdout}"`)
  }
  if (!existsSync(path)) throw new Error('capture produced no image file')
  pruneOldShots()
  return { path, rect: { x, y, w, h } }
}

/**
 * Choose an upscale factor for a selection.
 *
 * Windows OCR needs roughly 20+ px of glyph height. UI text is often 11-14 px on
 * a 100% display and even less once the screenshot is capped, so small
 * selections were recognised as garbage or not at all. Measured on real UI text:
 *
 *   9pt  (≈12px glyphs)  scale 1-2 → wrong, scale 3 → mostly right
 *   10.5pt (≈14px)       scale 1 → wrong,   scale 2-3 → correct
 *   12pt  (≈16px)        scale 1 → wrong,   scale 2 → correct
 *
 * So scale by area: tiny selections get 3x, small ones 2x, and anything already
 * large stays at 1x (upscaling a big image only costs time and adds no accuracy).
 * The cap keeps the result inside the attachment/store limits.
 */
const MAX_CROP_EDGE = 2400
const MAX_SCALE = 4
/** Screenshot path: enlarging a small crop is cheap, so allow more steps. */
const MAX_IMAGE_SCALE = 8
/**
 * Smallest long edge worth handing a model.
 *
 * Measured, not guessed - `scripts/ab-filter.mjs` renders 8/9/11pt UI text (what
 * a 100%-scaled desktop actually produces) and scores every scale x filter pair
 * with Windows OCR as the legibility probe. On a 221px-wide 9pt line the bicubic
 * curve peaks at 4x (78%) and is already flat by 2x (73%); on a 50px-wide 8pt
 * button 1x scores 0% and anything from 2x up scores 75%. A 768px long edge puts
 * the first case at its measured optimum (4x) and gets the second case off zero.
 *
 * 384 - one coarse vision tile - was the first guess and was too low: it gave a
 * 204px selection only 2x, and that is the size users actually report failing.
 */
const MIN_IMAGE_LONG_EDGE = 768

export function scaleForRect(rect) {
  const area = rect.w * rect.h
  let scale = 1
  if (area <= 240 * 160) scale = 3
  else if (area <= 500 * 320) scale = 2
  // never exceed the edge cap after scaling
  return clampScale(rect, scale)
}

/**
 * Scale for the screenshot path.
 *
 * Large crops pass through untouched: a model reads 900x400 perfectly and
 * upscaling it only multiplies image tokens and decode time. Small crops are the
 * opposite case - this is the exact spot where "send the pixels, skip OCR" used
 * to break, because the pixels were too few to survive the encoder.
 *
 * Only the LONG edge drives the decision. A wide one-line selection (959x114)
 * already has readable glyphs and must stay 1x; a short-edge floor would have
 * doubled it for nothing.
 */
export function scaleForImage(rect) {
  const longest = Math.max(rect.w, rect.h)
  if (longest >= MIN_IMAGE_LONG_EDGE) return 1
  const wanted = Math.ceil(MIN_IMAGE_LONG_EDGE / Math.max(1, longest))
  return clampScale(rect, wanted, MAX_IMAGE_SCALE)
}

/** Keep a requested scale inside the edge cap (and an optional step cap). */
export function clampScale(rect, scale, max = MAX_SCALE) {
  let value = Math.max(1, Math.min(max, Math.round(Number(scale) || 1)))
  const longest = Math.max(rect.w, rect.h)
  while (value > 1 && longest * value > MAX_CROP_EDGE) value -= 1
  return value
}

/**
 * Crop the selected region out of the frozen screenshot.
 *
 * The two channels differ in how far they enlarge, not in how they resample:
 *
 *   `upscale: false` (screenshot path) - `scaleForImage`: 1x once the long edge
 *       is readable, enlarged toward a 768px long edge when it is not.
 *   `upscale: true` (OCR path) - `scaleForRect`: area-based 1/2/3x, because
 *       Windows OCR needs ~20px of glyph height and nothing more.
 *
 * Both resample with bicubic (measured; see `scripts/ab-filter.mjs`).
 * `scale` and `filter` override either choice.
 *
 * @param {{path: string}} shot full-screen capture
 * @param {{x: number, y: number, w: number, h: number}} rect absolute screen rect
 * @param {{x: number, y: number}} origin top-left of the capture
 * @param {{upscale?: boolean, scale?: number, filter?: 'nearest'|'bicubic'}} [options]
 * @returns {Promise<{path: string, width: number, height: number, scale: number, filter: string}>}
 */
export async function cropSelection(shot, rect, origin, options = {}) {
  const explicit = Number.isFinite(options.scale)
  const forModel = options.upscale === false
  let scale
  if (forModel) {
    scale = explicit ? clampScale(rect, options.scale, MAX_IMAGE_SCALE) : scaleForImage(rect)
  } else {
    scale = explicit ? clampScale(rect, options.scale) : scaleForRect(rect)
  }
  // Bicubic for BOTH consumers. The header of assets/ps/crop.ps1 carries the
  // measurement: on realistic 8-11pt UI text, nearest-neighbour scores 46.8%
  // mean similarity against 71.8% for bicubic, because it turns 12px Latin
  // glyphs into blocks that the engine reads as CJK (`芒 引 禰 「`). The old
  // "nearest is better" note was measured on 24pt text and does not transfer.
  const filter = options.filter ?? 'bicubic'
  const path = tempFile(`selection-${Date.now().toString(36)}.png`)
  const { stdout } = await runPowerShell(
    asset('ps', 'crop.ps1'),
    [
      '-Src', shot.path,
      '-X', String(Math.max(0, rect.x - origin.x)),
      '-Y', String(Math.max(0, rect.y - origin.y)),
      '-W', String(rect.w),
      '-H', String(rect.h),
      '-Out', path,
      '-Scale', String(scale),
      '-Filter', filter,
    ],
    { timeoutMs: 20000 },
  )
  const [width, height] = stdout.split(',').map(Number)
  return { path, width, height, scale, filter }
}