/**
 * Package-relative paths.
 *
 * `lib/` sits exactly one level below the package root, so a single `../`
 * resolves the same way for the installed package and for a `link:` checkout.
 */
import { fileURLToPath } from 'node:url'
import { join } from 'node:path'

export const PACKAGE_ROOT = fileURLToPath(new URL('../', import.meta.url))

/** Absolute path of a bundled asset, e.g. `asset('win/ui.ps1')`. */
export function asset(...parts) {
  return join(PACKAGE_ROOT, 'assets', ...parts)
}

/** PowerShell host used for every helper script. */
export const POWERSHELL = 'powershell.exe'