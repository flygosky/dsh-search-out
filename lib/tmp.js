/**
 * Scratch space for screenshots.
 *
 * These files are written to the OS temp directory, never to the workspace:
 * Windows OCR reaches files through the WinRT `StorageFile` broker process,
 * which cannot read paths inside the DSH workspace ACL and fails with
 * 0x80070005 (ACCESS_DENIED). %TEMP% always works.
 */
import { mkdirSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { tmpdir } from 'node:os'

let runDir = null

export function tempDir() {
  if (runDir === null) {
    runDir = join(tmpdir(), `dsh-search-out-${process.pid}`)
    mkdirSync(runDir, { recursive: true })
  }
  return runDir
}

/** A fresh, unique file path inside the scratch directory. */
export function tempFile(name) {
  return join(tempDir(), name)
}

export function cleanupTempDir() {
  if (runDir === null) return
  try {
    rmSync(runDir, { recursive: true, force: true })
  } catch {
    // a locked screenshot is harmless; the OS cleans %TEMP% eventually
  }
  runDir = null
}