/**
 * dsh-search-out - window protocol regression test
 *
 * Covers the two failure classes that used to be reproducible only by hand:
 *
 *   A. "框选之后没有翻译结果" - replacing an open window reported a cancel
 *      against the NEW request id, so the host settled the fresh request as
 *      cancelled and the confirm the user produced afterwards was answered by
 *      nobody. Also: `select-too-small` re-issued the whole request instead of
 *      letting the user redraw inside the same one.
 *   B. "输入几个字母就打不了字 / 打不出中文" - the 2s topmost watchdog toggled
 *      the pet's band with SetWindowPos minus SWP_NOACTIVATE and pulled the
 *      caret out of the question box, while the focus keeper answered by
 *      injecting a synthetic ALT tap every 250ms, which kills IME composition.
 *
 * Part A(host) and the ShellBridge half of A run without any window at all;
 * part B drives the real ui.ps1 and asks it what it sees.
 *
 * Usage: node test/protocol.mjs        (exit code 0 = all good)
 */
import { spawn, execFile } from 'node:child_process'
import { mkdirSync, writeFileSync, readFileSync, existsSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { tmpdir } from 'node:os'
import { ShellBridge } from '../lib/shell.js'
import { normalizePs1 } from '../scripts/normalize-ps1.mjs'

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..')
const PS = 'powershell.exe'
const TIMEOUT = 20000

let failures = 0
const ok = (name, detail = '') => console.log(`  PASS  ${name}${detail ? '  ' + detail : ''}`)
const fail = (name, detail = '') => {
  failures++
  console.log(`  FAIL  ${name}${detail ? '  ' + detail : ''}`)
}
const check = (condition, name, detail = '') => (condition ? ok(name, detail) : fail(name, detail))
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

function runPs(script, args) {
  return new Promise((resolve, reject) => {
    execFile(PS, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', join(ROOT, 'assets', script), ...args],
      { timeout: 60000, windowsHide: true },
      (error, stdout, stderr) => (error ? reject(new Error(`${script} failed: ${error.message}\n${stderr}`)) : resolve(String(stdout).trim())))
  })
}

// ------------------------------------------------------- host side, no window
async function bridgeTests(work) {
  console.log('\n-- ShellBridge request identity --')
  const bridge = new ShellBridge({ sprite: join(ROOT, 'assets', 'pet', 'pet.png'), keepWorkdir: work })
  const sent = []
  bridge.child = {} // `send` only checks that a child exists
  bridge.send = (command) => { sent.push(command); return true }

  // A too-small drag must not rebuild the request: the overlay stays open on the
  // same seq and the user simply redraws.
  {
    let hinted = 0
    const pending = bridge.select({ image: 'a.png', screen: { x: 0, y: 0, w: 100, h: 100 } }, { onTooSmall: () => { hinted += 1 } })
    const firstSeq = sent.find((c) => c.cmd === 'select')?.seq
    bridge.emit({ evt: 'select-too-small', seq: firstSeq, w: 3, h: 3 })
    bridge.emit({ evt: 'select-confirm', seq: firstSeq, mode: 'ask', rect: { x: 1, y: 2, w: 30, h: 40 } })
    const result = await pending
    check(result?.mode === 'ask' && result.rect.w === 30, 'too-small then confirm settles the same request', JSON.stringify(result))
    check(sent.filter((c) => c.cmd === 'select').length === 1, 'too-small does not re-issue the select command', `${sent.filter((c) => c.cmd === 'select').length} select cmd(s)`)
    check(hinted === 1, 'the caller is told the selection was too small', String(hinted))
  }

  // A cancel for another request must not settle this one.
  {
    const pending = bridge.select({ image: 'b.png', screen: { x: 0, y: 0, w: 100, h: 100 } })
    const seq = sent.filter((c) => c.cmd === 'select').at(-1).seq
    bridge.emit({ evt: 'select-cancel', seq: seq - 1 })   // a stale window closing
    bridge.emit({ evt: 'select-confirm', seq, mode: 'translate', rect: { x: 0, y: 0, w: 9, h: 9 } })
    const result = await pending
    check(result?.mode === 'translate', 'a stale cancel does not settle the live request', JSON.stringify(result))
  }

  // A submit that races its own close must still be reported, because the late
  // result may already be on the ring when the host starts looking for it.
  {
    const pending = bridge.prompt({ title: 't', placeholder: 'p' })
    const seq = sent.filter((c) => c.cmd === 'prompt').at(-1).seq
    bridge.emit({ evt: 'prompt-close', seq })
    bridge.emit({ evt: 'prompt-result', seq, text: '  这个按钮是做什么的？  ' })
    const answer = await pending
    check(answer === '这个按钮是做什么的？', 'a submit racing its own close is not lost', JSON.stringify(answer))
  }

  // A close with no result behind it is a cancel, and must not hang.
  {
    const started = Date.now()
    const pending = bridge.prompt({ title: 't' })
    const seq = sent.filter((c) => c.cmd === 'prompt').at(-1).seq
    bridge.emit({ evt: 'prompt-cancel', seq })
    const answer = await pending
    check(answer === null, 'a plain cancel returns null', JSON.stringify(answer))
    check(Date.now() - started < 1500, 'cancel does not burn the late-result window', `${Date.now() - started}ms`)
  }
}

// ------------------------------------------------------------ ui side, real
async function uiTests(work) {
  console.log('\n-- ui.ps1 window protocol --')
  const shot = join(work, 'shot.png')
  const out = await runPs('ps/capture.ps1', ['-Out', shot])
  const [x, y, w, h] = out.split(',').map(Number)
  const screen = { x, y, w, h }
  check(existsSync(shot), 'screen capture for the selector', out)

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
      await sleep(70)
    }
    throw new Error(`timeout waiting for ${label}`)
  }
  const send = (command) => writeFileSync(cmdFile, readFileSync(cmdFile, 'utf8') + JSON.stringify(command) + '\n')
  const since = (index, predicate) => events.slice(index).filter(predicate)

  const child = spawn(PS, [
    '-NoProfile', '-ExecutionPolicy', 'Bypass',
    '-File', join(ROOT, 'assets', 'win', 'ui.ps1'),
    '-Sprite', join(ROOT, 'assets', 'pet', 'pet.png'),
    '-CmdFile', cmdFile, '-EvtFile', evtFile, '-Log', logFile,
    '-X', '260', '-Y', '260',
  ], { stdio: 'ignore', windowsHide: true })

  try {
    await waitFor((e) => e.evt === 'ready', 'ready event')

    // -- A: replacing an open selector must not cancel the replacement -------
    send({ cmd: 'select', seq: 11, image: shot, screen })
    await waitFor((e) => e.evt === 'window' && e.kind === 'selector' && e.seq === 11, 'selector seq 11')
    const beforeReplace = events.length
    send({ cmd: 'select', seq: 12, image: shot, screen })
    await waitFor((e) => e.evt === 'window' && e.kind === 'selector' && e.seq === 12, 'selector seq 12')
    await sleep(400)
    drain()
    const strayCancels = since(beforeReplace, (e) => e.evt === 'select-cancel')
    check(strayCancels.length === 0, 'replacing the selector emits no cancel', JSON.stringify(strayCancels))

    send({ cmd: 'select-cancel', seq: 12 })
    const cancelled = await waitFor((e) => e.evt === 'select-cancel', 'select-cancel event')
    check(cancelled.seq === 12, 'select-cancel carries the request id', `seq=${cancelled.seq}`)
    check(since(beforeReplace, (e) => e.evt === 'select-cancel').length === 1, 'exactly one cancel is emitted', String(since(beforeReplace, (e) => e.evt === 'select-cancel').length))

    // -- B: the question box must be the IME-aware subclass -----------------
    send({ cmd: 'prompt', seq: 21, title: '对选中区域提问', placeholder: '例如：这段报错是什么意思？', value: '' })
    const promptWindow = await waitFor((e) => e.evt === 'window' && e.kind === 'prompt' && e.seq === 21, 'prompt seq 21')
    check(promptWindow.w >= 400, 'question box opened', `${promptWindow.w}x${promptWindow.h}`)

    send({ cmd: 'prompt-info' })
    const info = await waitFor((e) => e.evt === 'prompt-info', 'prompt-info event')
    check(info.open === true && info.seq === 21, 'prompt-info reports the open request', `seq=${info.seq} open=${info.open}`)
    check(info.boxType === 'DshSoPromptBox', 'question box is the IME-aware subclass', info.boxType)
    check(info.keeper === true, 'the caret keeper is running', `ticks=${info.ticks}`)

    // The reported bug: within two watchdog ticks the caret was gone. If the
    // shell owns the foreground, the box must hold the caret - that invariant is
    // what broke, and it is checked over more than one 2s watchdog period.
    await sleep(5200)
    send({ cmd: 'prompt-info' })
    const later = await waitFor((e) => e.evt === 'prompt-info' && e.ticks !== info.ticks, 'a later prompt-info')
    check(!later.foreground || later.focused, 'the caret survives the topmost watchdog', `foreground=${later.foreground} focused=${later.focused} ticks=${later.ticks}`)
    check(later.ticks >= 20, 'the keeper kept watching instead of giving up', `ticks=${later.ticks}`)

    // -- replacing the question box must not cancel the replacement ----------
    const beforePromptReplace = events.length
    send({ cmd: 'prompt', seq: 22, title: '对选中区域提问', placeholder: 'p', value: '' })
    await waitFor((e) => e.evt === 'window' && e.kind === 'prompt' && e.seq === 22, 'prompt seq 22')
    await sleep(400)
    drain()
    const strayClose = since(beforePromptReplace, (e) => e.evt === 'prompt-close' || e.evt === 'prompt-cancel')
    check(strayClose.length === 0, 'replacing the question box emits no close/cancel', JSON.stringify(strayClose))

    // -- text in, right seq out ---------------------------------------------
    send({ cmd: 'prompt-type', text: '中文输入 test 123' })
    send({ cmd: 'prompt-info' })
    const typed = await waitFor((e) => e.evt === 'prompt-info' && e.text === '中文输入 test 123', 'typed text is visible to the shell')
    check(typed.text === '中文输入 test 123', 'CJK text survives the JSONL channel', JSON.stringify(typed.text))

    const beforeSubmit = events.length
    send({ cmd: 'prompt-submit' })
    const result = await waitFor((e) => e.evt === 'prompt-result', 'prompt-result event')
    check(result.seq === 22, 'prompt-result carries the request id', `seq=${result.seq}`)
    check(result.text === '中文输入 test 123', 'prompt-result carries the text', JSON.stringify(result.text))
    check(since(beforeSubmit, (e) => e.evt === 'prompt-close').length === 0, 'a submit does not also report a close', String(since(beforeSubmit, (e) => e.evt === 'prompt-close').length))

    // -- a real cancel reports exactly one event -----------------------------
    send({ cmd: 'prompt', seq: 23, title: 't', placeholder: 'p', value: '' })
    await waitFor((e) => e.evt === 'window' && e.kind === 'prompt' && e.seq === 23, 'prompt seq 23')
    const beforeCancel = events.length
    send({ cmd: 'prompt-close' })
    const closed = await waitFor((e) => e.evt === 'prompt-close', 'prompt-close event')
    check(closed.seq === 23, 'prompt-close carries the request id', `seq=${closed.seq}`)
    check(since(beforeCancel, (e) => e.evt === 'prompt-close').length === 1, 'exactly one close is emitted', String(since(beforeCancel, (e) => e.evt === 'prompt-close').length))

    const errors = events.filter((e) => e.evt === 'error')
    check(errors.length === 0, 'no error events from the shell', JSON.stringify(errors.slice(0, 2)))
  } finally {
    try { send({ cmd: 'quit' }) } catch { }
    await sleep(600)
    try { child.kill() } catch { }
  }
}

async function main() {
  console.log('dsh-search-out protocol regression test')
  const changed = normalizePs1(ROOT)
  check(changed.length === 0, 'ps1 files normalized (BOM + CRLF)', changed.length ? `normalized ${changed.length}` : '')

  const work = join(tmpdir(), `dsh-search-out-protocol-${Date.now().toString(36)}`)
  mkdirSync(work, { recursive: true })
  // keep this run out of the user's real ~/.dsh/search-out/boot.log
  process.env.DSH_SEARCH_OUT_LOG = join(work, 'boot.log')

  await bridgeTests(join(work, 'bridge'))
  await uiTests(work)

  console.log(failures === 0 ? '\nPROTOCOL OK' : `\nPROTOCOL FAILED (${failures})`)
  process.exit(failures === 0 ? 0 : 1)
}

main().catch((error) => {
  console.error('protocol test crashed:', error)
  process.exit(1)
})
