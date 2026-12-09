/**
 * File log.
 *
 * The harness logger only reaches the app's own log sink, which is not readable
 * while debugging a desktop shell that never appeared. This writes the same
 * milestones to `~/.dsh/search-out/boot.log` (best effort, never throws) so a
 * user can attach one file when reporting "the pet never showed up".
 */
import { appendFileSync, mkdirSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'

const DIR = join(homedir(), '.dsh', 'search-out')
const DEFAULT_FILE = join(DIR, 'boot.log')

let resolved = null
let limitWarned = false

/**
 * Where the file log goes.
 *
 * Resolved on first use, and overridable with `DSH_SEARCH_OUT_LOG`: the test
 * suite used to write into the user's real `~/.dsh/search-out/boot.log`, so a
 * bug report arrived with hundreds of `fake/fake-1` lines from `test:plugin`
 * mixed into the real session.
 */
export function logFilePath() {
  if (resolved === null) {
    const override = String(process.env.DSH_SEARCH_OUT_LOG ?? '').trim()
    resolved = override === '' ? DEFAULT_FILE : override
  }
  return resolved
}

export function fileLog(message) {
  try {
    const file = logFilePath()
    if (file === DEFAULT_FILE) mkdirSync(DIR, { recursive: true })
    else mkdirSync(dirname(file), { recursive: true })
    const stamp = new Date().toISOString().slice(11, 23)
    let line = `${stamp} [${process.pid}] ${message}\n`
    if (line.length > 2000) line = line.slice(0, 2000) + '…\n'
    appendFileSync(file, line, 'utf8')
  } catch {
    if (!limitWarned) {
      limitWarned = true
    }
  }
}

/** Path of the log file (for README / error messages). */
export const LOG_FILE = DEFAULT_FILE