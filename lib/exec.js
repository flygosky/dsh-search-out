/**
 * Run a bundled PowerShell helper and collect its stdout.
 *
 * Only node built-ins are used: a `link:`-installed DSH plugin cannot resolve
 * `@deepseek-ai/*` packages (Node realpaths the plugin outside the profile), so
 * this package deliberately carries no third-party dependency.
 */
import { execFile } from 'node:child_process'
import { POWERSHELL } from './paths.js'

/**
 * @param {string} script absolute path of the .ps1 file
 * @param {string[]} args additional arguments
 * @param {{timeoutMs?: number, signal?: AbortSignal}} [options]
 * @returns {Promise<{stdout: string, stderr: string}>}
 */
export function runPowerShell(script, args = [], options = {}) {
  const timeoutMs = options.timeoutMs ?? 60000
  return new Promise((resolve, reject) => {
    const child = execFile(
      POWERSHELL,
      ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', script, ...args],
      { timeout: timeoutMs, windowsHide: true, maxBuffer: 8 * 1024 * 1024, encoding: 'utf8', signal: options.signal },
      (error, stdout, stderr) => {
        if (error) {
          const detail = String(stderr || '').trim() || error.message
          const failure = new Error(`${script.split(/[\\/]/).pop()} failed: ${detail}`)
          failure.stdout = String(stdout || '')
          failure.stderr = String(stderr || '')
          reject(failure)
          return
        }
        resolve({ stdout: String(stdout || '').trim(), stderr: String(stderr || '').trim() })
      },
    )
    child.stdin?.end()
  })
}