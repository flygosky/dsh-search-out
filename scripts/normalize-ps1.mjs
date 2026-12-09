/**
 * Normalize every shipped .ps1 to UTF-8 **with BOM** and CRLF line endings.
 *
 * Windows PowerShell 5.1 (the shell Windows 10/11 ships) reads a BOM-less file
 * as ANSI and, with non-ASCII text in comments, mis-parses enough that a
 * script's `param()` block no longer binds positional arguments. The same file
 * parses fine in PowerShell 7, so this is easy to miss in development.
 *
 * Runs from `npm run normalize` and from `prepack`; `test/smoke.mjs` also calls
 * it so a test run can never pass on a stale encoding.
 */
import { readFileSync, writeFileSync } from 'node:fs'
import { readdirSync, statSync } from 'node:fs'
import { join, extname } from 'node:path'

const ROOTS = ['assets', 'scripts']

function walk(dir, out = []) {
  let entries = []
  try {
    entries = readdirSync(dir)
  } catch {
    return out
  }
  for (const name of entries) {
    const full = join(dir, name)
    const stat = statSync(full)
    if (stat.isDirectory()) walk(full, out)
    else if (extname(name).toLowerCase() === '.ps1') out.push(full)
  }
  return out
}

export function normalizePs1(root) {
  const changed = []
  for (const dir of ROOTS) {
    for (const file of walk(join(root, dir))) {
      const original = readFileSync(file, 'utf8')
      const body = original.replace(/^\uFEFF/, '')
      const normalized = body.split(/\r?\n/).join('\r\n')
      const withBom = '\uFEFF' + normalized
      if (withBom !== original) {
        writeFileSync(file, withBom, 'utf8')
        changed.push(file)
      }
    }
  }
  return changed
}

if (import.meta.url === `file://${process.argv[1].replace(/\\/g, '/')}` || process.argv[1]?.endsWith('normalize-ps1.mjs')) {
  const root = new URL('..', import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, '$1')
  const changed = normalizePs1(decodeURIComponent(root))
  console.log(changed.length === 0 ? 'ps1 already normalized' : `normalized ${changed.length} file(s)`)
}