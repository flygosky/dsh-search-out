/**
 * A/B harness: which resampling filter actually keeps small UI text legible?
 *
 * Background: 0.2.3 switched the screenshot path from NearestNeighbor to
 * HighQualityBicubic on the *assumption* that a vision encoder prefers a smooth
 * resample. That was an extrapolation - the only measurement on file
 * (assets/ps/crop.ps1) says bicubic smears thin CJK strokes and measured WORSE
 * than no upscale at all, and it was taken for Windows OCR.
 *
 * This script produces a real measurement instead of another opinion. It renders
 * text at the sizes a 100%-scaled desktop actually uses (9pt ~12px, 11pt ~14px),
 * upscales each with both filters at every step the plugin can choose, runs the
 * real Windows OCR engine on the result, and scores it against ground truth.
 *
 * OCR legibility is a proxy, not a verdict on every vision model - but it is an
 * objective, repeatable measurement of exactly the property in question: do thin
 * strokes survive the resample. The vision-model half is settled by
 * `/searchout debug on`, which saves the crop that was actually sent.
 *
 * Usage: node scripts/ab-filter.mjs [--quick]
 */
import { execFile } from 'node:child_process'
import { mkdirSync, writeFileSync, rmSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { tmpdir } from 'node:os'

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..')
const PS = 'powershell.exe'
const QUICK = process.argv.includes('--quick')

const SCALES = QUICK ? [1, 3, 6] : [1, 2, 3, 4, 6, 8]
const FILTERS = ['nearest', 'bicubic']

// What a real 100%-scaled desktop gives you. Glyph height is the variable that
// decides everything: Windows OCR wants ~20px, vision encoders want a full tile.
const SAMPLES = QUICK
  ? [
      { id: 'menu-9pt', pt: 9, text: 'Save changes and restart the service', cjk: '保存更改并重启服务' },
    ]
  : [
      { id: 'menu-9pt', pt: 9, text: 'Save changes and restart the service', cjk: '保存更改并重启服务' },
      { id: 'label-11pt', pt: 11, text: 'Connection refused (ECONNREFUSED)', cjk: '连接被拒绝，请检查端口' },
      { id: 'button-8pt', pt: 8, text: 'Cancel', cjk: '取消' },
    ]

function run(script, args) {
  return new Promise((resolve, reject) => {
    execFile(PS, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', join(ROOT, 'assets', script), ...args],
      { timeout: 90000, windowsHide: true, maxBuffer: 8 * 1024 * 1024 },
      (error, stdout, stderr) => (error ? reject(new Error(`${script}: ${error.message} ${stderr}`)) : resolve(String(stdout).trim())))
  })
}

/** Normalized Levenshtein similarity, 0..1. Case/whitespace insensitive. */
function similarity(a, b) {
  const s = String(a).toLowerCase().replace(/\s+/g, '')
  const t = String(b).toLowerCase().replace(/\s+/g, '')
  if (s === t) return 1
  if (s === '' || t === '') return 0
  const prev = new Array(t.length + 1)
  const cur = new Array(t.length + 1)
  for (let j = 0; j <= t.length; j++) prev[j] = j
  for (let i = 1; i <= s.length; i++) {
    cur[0] = i
    for (let j = 1; j <= t.length; j++) {
      cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (s[i - 1] === t[j - 1] ? 0 : 1))
    }
    for (let j = 0; j <= t.length; j++) prev[j] = cur[j]
  }
  return 1 - prev[t.length] / Math.max(s.length, t.length)
}

/** Render one sample as a native-resolution screen region (light UI background). */
function renderScript(sample, outVar) {
  // Width is sized so the text fits at the sample's point size, then we crop
  // exactly what a user would have dragged: one tight line of UI text.
  return [
    `param([string]$Out)`,
    `Add-Type -AssemblyName System.Drawing`,
    `$bmp = New-Object System.Drawing.Bitmap 520, 60`,
    `$g = [System.Drawing.Graphics]::FromImage($bmp)`,
    `$g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit`,
    `$g.Clear([System.Drawing.Color]::FromArgb(255, 245, 246, 248))`,
    `$latin = New-Object System.Drawing.Font 'Segoe UI', ${sample.pt}`,
    `$cjk = New-Object System.Drawing.Font 'Microsoft YaHei UI', ${sample.pt}`,
    `$brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 30, 34, 40))`,
    `$g.DrawString('${sample.text}', $latin, $brush, 6, 6)`,
    `$g.DrawString('${sample.cjk}', $cjk, $brush, 6, ${6 + sample.pt + 12})`,
    `$g.Dispose(); $bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()`,
  ].join('\r\n')
}

const work = join(tmpdir(), `dsh-ab-filter-${Date.now().toString(36)}`)
mkdirSync(work, { recursive: true })

console.log('resampling A/B: small UI text, real Windows OCR as the legibility probe')
console.log(`scales=${SCALES.join(',')} filters=${FILTERS.join(',')} samples=${SAMPLES.length}\n`)

const results = []

for (const sample of SAMPLES) {
  const native = join(work, `${sample.id}-native.png`)
  const mk = join(work, `${sample.id}-mk.ps1`)
  writeFileSync(mk, '\uFEFF' + renderScript(sample), 'utf8')
  await new Promise((resolve, reject) => {
    execFile(PS, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', mk, '-Out', native], { windowsHide: true }, (e) => (e ? reject(e) : resolve()))
  })

  // The region a user would drag: tight around both lines.
  const rectH = sample.pt * 2 + 22
  const rectW = Math.min(500, sample.text.length * (sample.pt * 0.62) + 20)
  const truth = sample.text + sample.cjk

  console.log(`── ${sample.id}  (${sample.pt}pt, native region ${Math.round(rectW)}x${rectH})`)
  console.log('   scale  filter     out        OCR similarity  recognized')

  for (const scale of SCALES) {
    for (const filter of FILTERS) {
      if (scale === 1 && filter === FILTERS[1]) continue // 1x has no resampling choice
      const out = join(work, `${sample.id}-${scale}x-${filter}.png`)
      let dims = '?'
      try {
        dims = await run('ps/crop.ps1', [
          '-Src', native, '-X', '0', '-Y', '0',
          '-W', String(Math.round(rectW)), '-H', String(rectH),
          '-Out', out, '-Scale', String(scale), '-Filter', filter,
        ])
      } catch (error) {
        console.log(`   ${String(scale).padEnd(6)} ${filter.padEnd(10)} ERROR ${error.message.split('\n')[0]}`)
        continue
      }
      let text = ''
      try {
        text = await run('ps/ocr.ps1', ['-Path', out])
      } catch (error) {
        text = ''
      }
      const score = similarity(text, truth)
      results.push({ sample: sample.id, scale, filter, score, dims })
      const flat = text.replace(/\s+/g, ' ').slice(0, 44)
      console.log(`   ${String(scale + 'x').padEnd(6)} ${filter.padEnd(10)} ${dims.padEnd(10)} ${(score * 100).toFixed(0).padStart(3)}%           ${flat}`)
    }
  }
  console.log('')
}

// ------------------------------------------------------------------- verdict
console.log('── verdict (mean OCR similarity per filter, across all scales > 1)')
for (const filter of FILTERS) {
  const rows = results.filter((r) => r.filter === filter && r.scale > 1)
  if (rows.length === 0) continue
  const mean = rows.reduce((total, r) => total + r.score, 0) / rows.length
  console.log(`   ${filter.padEnd(10)} n=${rows.length}  mean=${(mean * 100).toFixed(1)}%`)
}
console.log('\n── per scale (nearest vs bicubic)')
for (const scale of SCALES.filter((s) => s > 1)) {
  const cell = FILTERS.map((filter) => {
    const rows = results.filter((r) => r.filter === filter && r.scale === scale)
    if (rows.length === 0) return `${filter}=n/a`
    const mean = rows.reduce((total, r) => total + r.score, 0) / rows.length
    return `${filter}=${(mean * 100).toFixed(0)}%`
  })
  console.log(`   ${String(scale).padStart(2)}x  ${cell.join('   ')}`)
}

try { rmSync(work, { recursive: true, force: true }) } catch { }
