/**
 * OCR for the selected region.
 *
 * Backends, in order:
 *   1. `DSH_SEARCH_OUT_OCR_CMD` - any external OCR CLI (e.g. a PP-OCRv6 /
 *      RapidOCR wrapper). Receives the image path as its single argument and
 *      must print the text on stdout. This is the documented hook for people who
 *      want an offline model with better CJK accuracy than the system engine.
 *   2. Windows.Media.Ocr (ships with Windows 10 1809+). Zero download, no model
 *      to configure; needs the `zh-Hans` OCR language pack for Chinese.
 *
 * The script returns both plain text and line boxes so the host can tell
 * "nothing recognised" apart from "OCR unavailable".
 */
import { execFile } from 'node:child_process'
import { asset } from './paths.js'
import { runPowerShell } from './exec.js'

const EMPTY = { text: '', lines: [], engine: 'none' }

/**
 * @param {string} imagePath local PNG
 * @param {{logger?: object, signal?: AbortSignal}} [options]
 * @returns {Promise<{text: string, lines: Array<{text: string, x: number, y: number, w: number, h: number}>, engine: string}>}
 */
export async function recognize(imagePath, options = {}) {
  const custom = process.env.DSH_SEARCH_OUT_OCR_CMD
  if (custom && custom.trim() !== '') {
    const text = await runCustom(custom.trim(), imagePath)
    return { text: normalize(text), lines: [], engine: 'custom' }
  }

  try {
    const { stdout } = await runPowerShell(
      asset('ps', 'ocr.ps1'),
      ['-Path', imagePath, '-Json'],
      { timeoutMs: 90000, signal: options.signal },
    )
    const parsed = JSON.parse(stdout)
    return {
      text: normalize(parsed.text ?? ''),
      lines: Array.isArray(parsed.lines) ? parsed.lines : [],
      engine: parsed.engine ?? 'windows',
    }
  } catch (error) {
    options.logger?.warn('OCR failed: %s', error.message)
    return { ...EMPTY, error: error.message }
  }
}

function runCustom(command, imagePath) {
  // split so `"C:\Program Files\ocr.exe" --flag` also works
  const parts = command.match(/"[^"]+"|\S+/g)?.map((p) => p.replace(/^"|"$/g, '')) ?? []
  const bin = parts.shift()
  return new Promise((resolve, reject) => {
    execFile(bin, [...parts, imagePath], { timeout: 120000, windowsHide: true, encoding: 'utf8' }, (error, stdout) => {
      if (error) reject(error)
      else resolve(String(stdout ?? ''))
    })
  })
}

function normalize(text) {
  return String(text).replace(/\r\n/g, '\n').replace(/[ \t]+\n/g, '\n').trim()
}