/**
 * Bridge to the desktop shell process (`assets/win/ui.ps1`).
 *
 * Transport: two append-only JSONL files in %TEMP%, polled a few dozen times a
 * second. This is deliberately not stdin/stdout: some sandboxes forbid piped
 * stdio for child processes, and a file channel also survives a UI restart
 * without losing the events that were already emitted.
 *
 * The shell owns the windows (pet, bubble, selector, prompt, result). This class
 * is the only place that knows the wire protocol.
 */
import { execFileSync, spawn } from 'node:child_process'
import { appendFileSync, closeSync, existsSync, fstatSync, mkdirSync, openSync, readFileSync, readSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { StringDecoder } from 'node:string_decoder'
import { POWERSHELL, asset } from './paths.js'
import { tempDir } from './tmp.js'

const POLL_MS = 70
const READY_TIMEOUT_MS = 15000
/** How long a region selection may stay open before the flow gives up. */
export const SELECT_TIMEOUT_MS = 3 * 60 * 1000
/** How long the question box may wait for the user. */
export const PROMPT_TIMEOUT_MS = 5 * 60 * 1000
/** Bounded event history: enough for a late-result rescan, never unbounded. */
const EVENT_RING = 512
/** Safety valve for a shell that writes bytes without ever ending the line. */
const MAX_PENDING_LINE = 256 * 1024

/**
 * Per-host lock files recording the shell process each host spawned.
 *
 * A reload (hot patch, plugin disable/enable) keeps the host pid but leaves the
 * old shell alive. Two live shells mean two pet windows, and the stale one
 * swallows the clicks while the live host listens to the other one - the pet
 * looks dead. Each host therefore owns `shell-<hostpid>.pid`:
 *
 *   - a reload sees its own file and kills its own leftover shell;
 *   - a sibling host (a test run, a second window) never touches it;
 *   - a file whose host is gone names an orphan, so the next host kills it too.
 */
const STATE_DIR = join(homedir(), '.dsh', 'search-out')
const LOCK_FILE = join(STATE_DIR, `shell-${process.pid}.pid`)

function readLockFile(file) {
  try {
    const raw = readFileSync(file, 'utf8').trim()
    if (raw.startsWith('{')) {
      const parsed = JSON.parse(raw)
      return { file, hostPid: Number(parsed.hostPid), shellPid: Number(parsed.shellPid) }
    }
    const shellPid = Number(raw) // legacy format: a bare shell pid
    return { file, hostPid: null, shellPid: Number.isInteger(shellPid) ? shellPid : null }
  } catch {
    return null
  }
}

/** Whether a process id still exists (tasklist is the dependency-free way on Windows). */
function processAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false
  try {
    const out = execFileSync('tasklist', ['/FI', `PID eq ${pid}`, '/NH'], { encoding: 'utf8', windowsHide: true })
    return out.includes(String(pid))
  } catch {
    return false
  }
}

function writeLock(shellPid) {
  try {
    mkdirSync(STATE_DIR, { recursive: true })
    writeFileSync(LOCK_FILE, JSON.stringify({ hostPid: process.pid, shellPid }))
  } catch { }
}

function clearLock() {
  try {
    rmSync(LOCK_FILE, { force: true })
  } catch { }
}

/** Every lock file this host should consider: its own plus any orphaned ones. */
function staleLocks() {
  const found = []
  let names = []
  try {
    names = readdirSync(STATE_DIR)
  } catch {
    return found
  }
  for (const name of names) {
    if (!name.startsWith('shell-') || !name.endsWith('.pid')) continue
    const lock = readLockFile(join(STATE_DIR, name))
    if (lock === null || lock.shellPid === null) continue
    const ownFile = lock.file === LOCK_FILE
    const hostGone = lock.hostPid === null || !processAlive(lock.hostPid)
    if (ownFile || hostGone) found.push(lock)
  }
  return found
}

/** Terminate a leftover shell from a previous host run (Windows-only, like the rest of this backend). */function killLeftover(pid) {
  if (!Number.isInteger(pid) || pid === process.pid) return false
  try {
    execFileSync('taskkill', ['/PID', String(pid), '/T', '/F'], { stdio: 'ignore' })
    return true
  } catch {
    return false
  }
}

export class ShellBridge {
  /**
   * @param {{sprite: string, x?: number, y?: number, size?: number, logger?: object, keepWorkdir?: string}} options
   */
  constructor(options) {
    this.options = options
    this.logger = options.logger
    this.child = null
    this.ready = false
    this.exitCode = null
    this.stopped = false
    this.listeners = new Set()
    this.waiters = new Set()
    this.pending = new Map() // request kind -> {resolve, reject, timer}
    /** Absolute event counter; `recent` entries carry it so waits can rescan. */
    this.eventSeq = 0
    /** Bounded ring of the newest events: {abs, event}. */
    this.recent = []
    /** Byte offset into the event file, plus the tail that is not a full line yet. */
    this.offset = 0
    this.decoder = new StringDecoder('utf8')
    this.buffered = ''
    this.pollTimer = null
    this.selectSeq = 0
    // unique per instance: a stale shell must never read this instance's commands
    const dir = options.keepWorkdir ?? join(tempDir(), 'shell-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 7))
    mkdirSync(dir, { recursive: true })
    this.cmdFile = join(dir, 'ui-cmds.jsonl')
    this.evtFile = join(dir, 'ui-events.jsonl')
    this.logFile = join(dir, 'ui.log')
  }

  /** Start the shell and resolve once it reported `ready`. */
  async start() {
    for (const stale of staleLocks()) {
      if (killLeftover(stale.shellPid)) {
        this.logger?.info('terminated a leftover desktop shell (pid %s)', stale.shellPid)
      }
      try {
        rmSync(stale.file, { force: true })
      } catch { }
    }
    writeFileSync(this.cmdFile, '')
    writeFileSync(this.evtFile, '')
    this.offset = 0
    this.buffered = ''
    this.decoder = new StringDecoder('utf8')

    const args = [
      '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
      '-File', asset('win', 'ui.ps1'),
      '-Sprite', this.options.sprite,
      '-CmdFile', this.cmdFile,
      '-EvtFile', this.evtFile,
      '-Log', this.logFile,
      '-X', String(this.options.x ?? 1200),
      '-Y', String(this.options.y ?? 700),
      '-PetSize', String(this.options.size ?? 128),
    ]
    this.child = spawn(POWERSHELL, args, { stdio: 'ignore', windowsHide: true })
    if (this.child.pid !== undefined) writeLock(this.child.pid)
    this.child.on('exit', (code) => {
      this.exitCode = code ?? -1
      if (this.stopped) return
      this.ready = false
      this.emit({ evt: 'shell-exit', code })
      const error = new Error(`desktop shell exited (code ${code ?? 'unknown'})`)
      this.failPending(error)
      // A dead shell can never answer a selection or a question: release every
      // waiter now instead of letting the flow sit on its own multi-minute timer.
      this.failWaiters(error)
    })
    this.child.on('error', (error) => {
      this.failPending(error)
      this.failWaiters(error)
    })

    this.pollTimer = setInterval(() => this.drain(), POLL_MS)
    this.pollTimer.unref?.()

    const started = Date.now()
    while (!this.ready) {
      if (Date.now() - started > READY_TIMEOUT_MS) {
        throw new Error(`desktop shell did not become ready in ${READY_TIMEOUT_MS}ms (see ${this.logFile})`)
      }
      await new Promise((resolve) => setTimeout(resolve, 100))
    }
    return this
  }

  /** True once the pet window exists and accepts commands. */
  get isReady() {
    return this.ready
  }

  on(listener) {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }

  emit(event) {
    const abs = (this.eventSeq += 1)
    this.recent.push({ abs, event })
    if (this.recent.length > EVENT_RING) this.recent.shift()
    for (const listener of this.listeners) {
      try {
        listener(event, abs)
      } catch (error) {
        this.logger?.warn('shell event listener threw: %s', error.message)
      }
    }
  }

  /**
   * Read whatever the shell appended since the last poll.
   *
   * Byte-offset read, not `readFileSync` of the whole file: the event log only
   * ever grows (one `window` line per bubble repaint), and re-reading it from
   * zero ~14 times a second turned a long session into an O(n²) stall that felt
   * like the pet ignoring clicks. The StringDecoder holds back a trailing
   * multi-byte character so a chunk boundary can never split one.
   */
  drain() {
    if (!existsSync(this.evtFile)) return
    let fd = null
    try {
      fd = openSync(this.evtFile, 'r')
      const size = fstatSync(fd).size
      if (size < this.offset) {
        // truncated or replaced underneath us: start over instead of skipping
        this.offset = 0
        this.buffered = ''
        this.decoder = new StringDecoder('utf8')
      }
      if (size <= this.offset) return
      const length = size - this.offset
      const buffer = Buffer.allocUnsafe(length)
      const read = readSync(fd, buffer, 0, length, this.offset)
      if (read <= 0) return
      this.offset += read
      this.buffered += this.decoder.write(buffer.subarray(0, read))
      const cut = this.buffered.lastIndexOf('\n')
      if (cut < 0) {
        if (this.buffered.length > MAX_PENDING_LINE) this.buffered = ''
        return
      }
      const complete = this.buffered.slice(0, cut)
      this.buffered = this.buffered.slice(cut + 1)
      if (this.buffered.length > MAX_PENDING_LINE) this.buffered = ''
      for (const line of complete.split('\n')) {
        const trimmed = line.trim()
        if (!trimmed) continue
        let event
        try {
          event = JSON.parse(trimmed)
        } catch {
          continue
        }
        this.handle(event)
      }
    } catch {
      // a torn read is retried on the next tick; the offset only advances on success
    } finally {
      if (fd !== null) {
        try {
          closeSync(fd)
        } catch { }
      }
    }
  }

  handle(event) {
    if (event.evt === 'ready') this.ready = true
    if (event.evt === 'boot' && this.logger) this.logger.debug('shell boot (pid %s)', event.pid)
    if (event.evt === 'error') this.logger?.warn('shell error: %s', event.message)
    this.emit(event)
  }

  send(command) {
    if (!this.child) return false
    try {
      appendFileSync(this.cmdFile, JSON.stringify(command) + '\n', 'utf8')
      return true
    } catch (error) {
      this.logger?.warn('shell command failed (%s): %s', command.cmd, error.message)
      return false
    }
  }

  failPending(error) {
    for (const [, entry] of this.pending) {
      clearTimeout(entry.timer)
      entry.reject(error)
    }
    this.pending.clear()
  }

  /** Release every outstanding `waitFor` (shell gone, bridge stopped). */
  failWaiters(error) {
    for (const waiter of [...this.waiters]) {
      waiter.fail(error)
    }
    this.waiters.clear()
  }

  /**
   * Wait for one event matching `predicate`, with a timeout.
   *
   * `predicate` receives `(event, abs)` where `abs` is the absolute event
   * counter; `fromSeq` selects which events count. The default is "only events
   * emitted after this call", because searching the whole history once let a
   * `prompt-result` left over from an earlier run satisfy a new request, so the
   * model answered the previous question before the user typed anything. Callers
   * that must not lose an event emitted in the same drain batch pass the `abs`
   * of the event they just handled.
   */
  waitFor(predicate, timeoutMs, label, fromSeq = this.eventSeq + 1) {
    return new Promise((resolve, reject) => {
      for (const entry of this.recent) {
        if (entry.abs < fromSeq) continue
        if (predicate(entry.event, entry.abs)) {
          resolve(entry.event)
          return
        }
      }
      const waiter = {
        fail: (error) => {
          cleanup()
          reject(error)
        },
      }
      const off = this.on((event, abs) => {
        if (abs < fromSeq) return
        if (!predicate(event, abs)) return
        cleanup()
        resolve(event)
      })
      const timer = setTimeout(() => {
        cleanup()
        reject(new Error(`timed out waiting for ${label}`))
      }, timeoutMs)
      const cleanup = () => {
        clearTimeout(timer)
        off()
        this.waiters.delete(waiter)
      }
      this.waiters.add(waiter)
    })
  }

  // ------------------------------------------------------------------ bubble
  bubble(text, { tone = 'info', timeoutMs = 0 } = {}) {
    this.send({ cmd: 'bubble', text, tone, timeoutMs })
  }

  clearBubble() {
    this.send({ cmd: 'bubble-clear' })
  }

  /** Bubble click reporting on/off; the host decides what a click means. */
  bubbleClickable(enabled) {
    this.send({ cmd: 'bubble-onclick', enabled })
  }

  setState(state) {
    this.send({ cmd: 'state', state })
  }

  // ------------------------------------------------------------------ result
  showResult({ title, text, meta = '' }) {
    this.send({ cmd: 'result', title, text, meta })
  }

  closeResult() {
    this.send({ cmd: 'result-close' })
  }

  // ------------------------------------------------------------------ select
  /**
   * Show the frozen screenshot and let the user pick a region.
   *
   * The whole request lives under ONE seq. A too-small drag is reported by the
   * shell without closing the overlay, so the caller simply keeps waiting: the
   * user redraws and the confirm still carries the seq this promise listens for.
   * The previous implementation answered a too-small event by calling `select()`
   * again, which sent a fresh `select` command; the shell then tore the open
   * overlay down, its FormClosed reported `select-cancel` against the NEW seq,
   * and the request the user was actually working on was cancelled behind their
   * back - the confirm they produced next was answered by nobody, i.e. "框选之后
   * 永远等不到翻译结果".
   *
   * @param {{image: string, screen: {x: number, y: number, w: number, h: number}, auto?: object}} request
   * @param {{timeoutMs?: number, onTooSmall?: (event: object) => void}} [options]
   * @returns {Promise<{mode: 'translate'|'ask', rect: {x: number, y: number, w: number, h: number}}|null>}
   */
  async select(request, options = {}) {
    // Tag every request: a second click must not let two flows share one event
    // stream (the first cancel used to settle both, orphaning the real confirm).
    const seq = (this.selectSeq += 1)
    this.send({ cmd: 'select', seq, image: request.image, screen: request.screen, auto: request.auto })
    const timeoutMs = options.timeoutMs ?? SELECT_TIMEOUT_MS
    const deadline = Date.now() + timeoutMs
    // Rescan from the event we just handled, so a confirm written in the same
    // drain batch as a too-small is never skipped.
    let fromSeq = this.eventSeq
    let lastAbs = fromSeq
    const matches = (event, abs) => {
      if (event.seq !== seq) return false
      if (event.evt !== 'select-confirm' && event.evt !== 'select-cancel' && event.evt !== 'select-too-small') return false
      lastAbs = abs
      return true
    }
    for (;;) {
      const remaining = deadline - Date.now()
      if (remaining <= 0) {
        this.cancelSelect(seq)
        throw new Error('timed out waiting for region selection')
      }
      let event
      try {
        event = await this.waitFor(matches, remaining, 'region selection', fromSeq + 1)
      } catch (error) {
        // never leave the host waiting on a window that is gone
        this.cancelSelect(seq)
        throw error
      }
      fromSeq = lastAbs
      if (event.evt === 'select-too-small') {
        this.tooSmall = { w: event.w, h: event.h }
        try {
          options.onTooSmall?.(event)
        } catch { }
        continue
      }
      if (event.evt === 'select-cancel') return null
      return { mode: event.mode === 'ask' ? 'ask' : 'translate', rect: event.rect }
    }
  }

  cancelSelect(seq = this.selectSeq) {
    this.send({ cmd: 'select-cancel', seq })
  }

  // ------------------------------------------------------------------ prompt
  /**
   * Ask the user a short question in a small window.
   * @returns {Promise<string|null>} the trimmed text, or null when cancelled
   */
  async prompt({ title, placeholder, value = '' } = {}) {
    const seq = (this.promptSeq = (this.promptSeq ?? 0) + 1)
    // seq match is essential: an unmatched event from an earlier run used to be
    // returned immediately, so the model answered the previous question
    const mine = (event) => event.seq === seq
    // Remember where this request starts. The late-result rescan below must look
    // at everything since then, not only at what arrives from now on: a submit
    // and its close can land in the same drain batch, in either order.
    const startSeq = this.eventSeq
    const settled = this.waitFor(
      (event) => mine(event) && (event.evt === 'prompt-result' || event.evt === 'prompt-cancel' || event.evt === 'prompt-close'),
      PROMPT_TIMEOUT_MS,
      'question input',
      startSeq + 1,
    )
    this.send({ cmd: 'prompt', seq, title, placeholder, value })
    let event
    try {
      event = await settled
    } catch (error) {
      this.closePrompt()
      throw error
    }
    if (event.evt === 'prompt-result') {
      const text = String(event.text ?? '').trim()
      return text === '' ? null : text
    }
    // A submit can race its own close; wait briefly for the matching result.
    try {
      const late = await this.waitFor((e) => e.evt === 'prompt-result' && mine(e), 600, 'late prompt result', startSeq + 1)
      const text = String(late.text ?? '').trim()
      return text === '' ? null : text
    } catch {
      return null
    }
  }

  closePrompt() {
    this.send({ cmd: 'prompt-close' })
  }

  /** Dismiss every modal surface (used by recovery paths). */
  dismiss() {
    this.cancelSelect()
    this.closePrompt()
    this.closeResult()
    this.clearBubble()
  }

  // ------------------------------------------------------------------- input
  moveTo(x, y) {
    this.send({ cmd: 'pet-move', x, y })
  }

  /** Stop the shell: graceful `quit`, then a hard kill after 2s. */
  async stop() {
    if (this.stopped) return
    this.stopped = true
    if (this.pollTimer) clearInterval(this.pollTimer)
    const stopped = new Error('desktop shell stopped')
    this.failPending(stopped)
    this.failWaiters(stopped)
    if (!this.child) return
    this.send({ cmd: 'quit' })
    try { this.child.stdin?.end() } catch { }
    const child = this.child
    const exited = new Promise((resolve) => child.once('exit', resolve))
    const timer = new Promise((resolve) => setTimeout(resolve, 2000))
    await Promise.race([exited, timer])
    if (child.exitCode === null) {
      try { child.kill() } catch { }
    }
    clearLock()
    this.child = null
  }
}