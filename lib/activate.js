/**
 * Bring the DSH window to the foreground.
 *
 * The pet is an independent top-level window, so raising DSH means asking the
 * window manager: enumerate top-level windows, match one by title, restore it
 * and take the foreground (with an AttachThreadInput fallback for the
 * foreground-lock rule Windows applies to background processes).
 *
 * When no window matches (DSH running headless, or only in a browser) the
 * helper opens the Web UI URL instead - the one documented fallback.
 */
import { asset } from './paths.js'
import { runPowerShell } from './exec.js'

/**
 * @param {{match?: string, url?: string, logger?: object}} [options]
 * @returns {Promise<{ok: boolean, hwnd?: number, title?: string, reason?: string, openedUrl?: boolean}>}
 */
export async function focusDshWindow(options = {}) {
  const args = []
  if (options.match) args.push('-Match', options.match)
  if (options.url) args.push('-Url', options.url)
  try {
    const { stdout } = await runPowerShell(asset('ps', 'activate.ps1'), args, { timeoutMs: 15000 })
    const line = stdout.split('\n').map((l) => l.trim()).filter(Boolean).pop()
    if (!line) return { ok: false, reason: 'no-output' }
    return JSON.parse(line)
  } catch (error) {
    options.logger?.warn('focus DSH window failed: %s', error.message)
    return { ok: false, reason: error.message }
  }
}