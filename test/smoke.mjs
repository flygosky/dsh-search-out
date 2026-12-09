/**
 * dsh-search-out - smoke test (no DSH needed)
 *
 * Verifies the parts that do not depend on the harness:
 *   1. every .ps1 is normalized (UTF-8 BOM + CRLF)
 *   2. screen capture works and reports the rectangle it grabbed
 *   3. crop + Windows OCR produce text from a synthesized image
 *   4. ui.ps1 boots, reports ready, shows bubble / result / selector windows
 *   5. the selector round-trip returns absolute screen coordinates
 *
 * Usage: node test/smoke.mjs        (exit code 0 = all good)
 */
import { spawn } from 'node:child_process'
import { execFile } from 'node:child_process'
import { mkdirSync, writeFileSync, readFileSync, existsSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { tmpdir } from 'node:os'
import { normalizePs1 } from '../scripts/normalize-ps1.mjs'

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..')
const PS = 'powershell.exe'
const TIMEOUT = 20000

let failures = 0
function ok(name, detail = '') {
  console.log(`  PASS  ${name}${detail ? '  ' + detail : ''}`)
}
function fail(name, detail = '') {
  failures++
  console.log(`  FAIL  ${name}${detail ? '  ' + detail : ''}`)
}
function check(condition, name, detail = '') {
  if (condition) ok(name, detail)
  else fail(name, detail)
}

function runPs(script, args) {
  return new Promise((resolve, reject) => {
    execFile(PS, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', join(ROOT, 'assets', script), ...args], { timeout: 60000, windowsHide: true }, (error, stdout, stderr) => {
      if (error) reject(new Error(`${script} failed: ${error.message}\n${stderr}`))
      else resolve(String(stdout).trim())
    })
  })
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

async function main() {
  console.log('dsh-search-out smoke test')

  // ---------------------------------------------------------------- encoding
  const changed = normalizePs1(ROOT)
  check(changed.length === 0, 'ps1 files normalized (BOM + CRLF)', changed.length ? `normalized ${changed.length}` : '')

  const work = join(tmpdir(), `dsh-search-out-smoke-${Date.now().toString(36)}`)
  mkdirSync(work, { recursive: true })

  // ----------------------------------------------------------------- capture
  const shot = join(work, 'screen.png')
  let screen = null
  try {
    const out = await runPs('ps/capture.ps1', ['-Out', shot])
    const [x, y, w, h] = out.split(',').map(Number)
    screen = { x, y, w, h }
    check(existsSync(shot) && w > 0 && h > 0, 'screen capture', `rect=${out}`)
  } catch (error) {
    fail('screen capture', error.message.split('\n')[0])
  }

  // -------------------------------------------------------------- crop + OCR
  // synthesize an image with known text so the assertion does not depend on
  // whatever happens to be on screen
  const textPng = join(work, 'text.png')
  const mk = join(work, 'mk.ps1')
  writeFileSync(mk, '\uFEFF' + [
    'param([string]$Out)',
    'Add-Type -AssemblyName System.Drawing',
    '$bmp = New-Object System.Drawing.Bitmap 640, 180',
    '$g = [System.Drawing.Graphics]::FromImage($bmp)',
    '$g.Clear([System.Drawing.Color]::White)',
    '$f = New-Object System.Drawing.Font "Microsoft YaHei", 24',
    '$g.DrawString("Please translate this sentence", $f, [System.Drawing.Brushes]::Black, 16, 26)',
    '$g.DrawString("把这句话翻译成中文", $f, [System.Drawing.Brushes]::Black, 16, 96)',
    '$g.Dispose()',
    '$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)',
    '$bmp.Dispose()',
  ].join('\r\n'), 'utf8')
  await new Promise((resolve, reject) => {
    execFile(PS, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', mk, '-Out', textPng], { windowsHide: true }, (e) => (e ? reject(e) : resolve()))
  })

  const cropped = join(work, 'crop.png')
  try {
    const size = await runPs('ps/crop.ps1', ['-Src', textPng, '-X', '0', '-Y', '0', '-W', '640', '-H', '180', '-Out', cropped, '-Scale', '1'])
    check(size === '640,180', 'crop', size)
  } catch (error) {
    fail('crop', error.message.split('\n')[0])
  }

  try {
    const text = await runPs('ps/ocr.ps1', ['-Path', cropped])
    check(/translate this sentence/i.test(text) && /翻译/.test(text), 'OCR extracts both scripts', JSON.stringify(text.slice(0, 60)))
  } catch (error) {
    fail('OCR', error.message.split('\n')[0])
  }

  // ------------------------------------------------------------------- shell
  const cmdFile = join(work, 'cmds.jsonl')
  const evtFile = join(work, 'evts.jsonl')
  const logFile = join(work, 'ui.log')
  writeFileSync(cmdFile, '')
  writeFileSync(evtFile, '')

  const events = []
  let cursor = 0
  function drain() {
    if (!existsSync(evtFile)) return
    const text = readFileSync(evtFile, 'utf8')
    for (const line of text.slice(cursor).split('\n')) {
      const trimmed = line.trim()
      if (!trimmed) continue
      try { events.push(JSON.parse(trimmed)) } catch { }
    }
    cursor = text.length
  }
  async function waitFor(predicate, label, timeout = TIMEOUT) {
    const deadline = Date.now() + timeout
    while (Date.now() < deadline) {
      drain()
      const hit = events.find(predicate)
      if (hit) return hit
      await sleep(80)
    }
    throw new Error(`timeout waiting for ${label}`)
  }
  function send(command) {
    writeFileSync(cmdFile, readFileSync(cmdFile, 'utf8') + JSON.stringify(command) + '\n')
  }

  const child = spawn(PS, [
    '-NoProfile', '-ExecutionPolicy', 'Bypass',
    '-File', join(ROOT, 'assets', 'win', 'ui.ps1'),
    '-Sprite', join(ROOT, 'assets', 'pet', 'pet.png'),
    '-CmdFile', cmdFile,
    '-EvtFile', evtFile,
    '-Log', logFile,
    '-X', '300', '-Y', '300',
  ], { stdio: 'ignore', windowsHide: true })

  let exited = false
  child.on('exit', () => { exited = true })

  try {
    const boot = await waitFor((e) => e.evt === 'boot', 'boot event')
    check(!!boot.sprite && existsSync(boot.sprite), 'ui starts with the sprite loaded')
    const ready = await waitFor((e) => e.evt === 'ready', 'ready event')
    check(ready.size === 128, 'pet window reported size', `${ready.w ?? ready.x},${ready.y} ${ready.size}px`)

    send({ cmd: 'bubble', text: '框架自检：气泡显示正常', tone: 'info', timeoutMs: 0 })
    const bubble = await waitFor((e) => e.evt === 'window' && e.kind === 'bubble', 'bubble window')
    check(bubble.w > 100 && bubble.h >= 40, 'bubble window', `${bubble.x},${bubble.y} ${bubble.w}x${bubble.h}`)

    send({ cmd: 'state', state: 'alert' })
    send({ cmd: 'bubble', text: 'DSH 需要你授权', tone: 'alert' })
    const alertBubble = await waitFor((e) => e.evt === 'window' && e.kind === 'bubble' && e.tone === 'alert', 'alert bubble')
    check(alertBubble.w > 0, 'approval bubble', `${alertBubble.w}x${alertBubble.h}`)

    send({ cmd: 'result', title: '翻译结果', text: 'Hello.\n这是结果小窗。', meta: 'smoke' })
    const result = await waitFor((e) => e.evt === 'window' && e.kind === 'result', 'result window')
    check(result.w >= 380, 'result window', `${result.x},${result.y} ${result.w}x${result.h}`)

    if (screen) {
      send({ cmd: 'select', image: shot, screen, auto: { x: 40, y: 60, w: 300, h: 120, mode: 'translate' } })
      const selector = await waitFor((e) => e.evt === 'window' && e.kind === 'selector', 'selector window')
      check(selector.w === screen.w && selector.h === screen.h, 'selector covers the screen', `${selector.w}x${selector.h}`)
      const confirm = await waitFor((e) => e.evt === 'select-confirm', 'select-confirm event')
      check(
        confirm.rect && confirm.rect.x === screen.x + 40 && confirm.rect.y === screen.y + 60 && confirm.rect.w === 300 && confirm.rect.h === 120,
        'selector returns absolute screen rect',
        JSON.stringify(confirm.rect),
      )
      check(confirm.mode === 'translate', 'selector returns the chosen mode', confirm.mode)
    }

    const errors = events.filter((e) => e.evt === 'error')
    check(errors.length === 0, 'no error events', errors.map((e) => e.message).join(' | '))

    send({ cmd: 'quit' })
    for (let i = 0; i < 60 && !exited; i++) await sleep(100)
    check(exited, 'ui exits on quit')
  } catch (error) {
    fail('shell session', error.message)
    drain()
    console.log('  --- events seen ---')
    for (const e of events) console.log('  ' + JSON.stringify(e))
    console.log('  --- ui.log ---')
    if (existsSync(logFile)) for (const line of readFileSync(logFile, 'utf8').split('\n').slice(-12)) console.log('  ' + line)
  } finally {
    try { child.kill() } catch { }
  }

  console.log(failures === 0 ? '\nSMOKE OK' : `\nSMOKE FAILED (${failures} check(s))`)
  process.exit(failures === 0 ? 0 : 1)
}

main().catch((error) => {
  console.error('smoke crashed:', error)
  process.exit(1)
})