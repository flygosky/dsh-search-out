# dsh-search-out - crop a rectangle out of a full-screen capture
#
# Called by lib/capture.js:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File crop.ps1 -Src shot.png -X x -Y y -W w -H h -Out crop.png [-Scale 2]
#
# -X/-Y are relative to the source image (the selector reports screen
# coordinates; the host subtracts the captured origin before calling this).
# -Scale upscales small selections.
#
# -Filter: bicubic is the measured default for BOTH consumers. An older comment
# here claimed NearestNeighbor was better because bicubic "smears thin CJK
# strokes"; that was measured on 24pt rendered text, which is not what a screen
# region contains. Re-measured with scripts/ab-filter.mjs on realistic 8/9/11pt
# UI text (Windows OCR as the legibility probe, mean similarity over scales 2-8):
#
#     nearest 46.8%   vs   bicubic 71.8%
#     per scale   2x 60/72   3x 55/71   4x 56/74   6x 27/71   8x 36/71
#
# Nearest-neighbour turns 12px Latin glyphs into blocks that the engine reads as
# CJK (`芒 引 禰 「`). Keep `nearest` available for experiments, do not make it
# the default again without re-running that script.
# stdout: "w,h" of the written image.
#
# NOTE: PowerShell variables are case-insensitive, so a local must never reuse a
# parameter name with different casing ($src vs $Src breaks silently). Locals
# here are explicitly prefixed.

param(
  [Parameter(Mandatory = $true)][string]$Src,
  [Parameter(Mandatory = $true)][int]$X,
  [Parameter(Mandatory = $true)][int]$Y,
  [Parameter(Mandatory = $true)][int]$W,
  [Parameter(Mandatory = $true)][int]$H,
  [Parameter(Mandatory = $true)][string]$Out,
  [double]$Scale = 1,
  [ValidateSet('nearest', 'bicubic')][string]$Filter = 'bicubic'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Drawing

if ($W -le 0 -or $H -le 0) {
  [Console]::Error.WriteLine('crop: empty rectangle')
  exit 2
}

$sourcePath = (Resolve-Path -LiteralPath $Src).Path
$image = New-Object System.Drawing.Bitmap $sourcePath
try {
  $left = [Math]::Max(0, [Math]::Min($X, $image.Width - 1))
  $top = [Math]::Max(0, [Math]::Min($Y, $image.Height - 1))
  $cropW = [Math]::Min($W, $image.Width - $left)
  $cropH = [Math]::Min($H, $image.Height - $top)
  if ($cropW -le 0 -or $cropH -le 0) {
    [Console]::Error.WriteLine(('crop: rectangle outside the image ({0}x{1} requested {2},{3} {4}x{5})' -f $image.Width, $image.Height, $X, $Y, $W, $H))
    exit 2
  }

  $ratio = $Scale
  if ($ratio -lt 1) { $ratio = 1 }
  # 8, not 4: the screenshot path enlarges a tiny selection until its long edge
  # reaches one vision tile, and a 32x16 box needs more than 4 steps to get there.
  if ($ratio -gt 8) { $ratio = 8 }
  $outW = [int][Math]::Round($cropW * $ratio)
  $outH = [int][Math]::Round($cropH * $ratio)

  $target = New-Object System.Drawing.Bitmap $outW, $outH, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $graphics = [System.Drawing.Graphics]::FromImage($target)
  try {
    if ($ratio -gt 1 -and $Filter -eq 'nearest') {
      # Kept for experiments only - see the measurement in the header comment.
      $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
      $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    } else {
      $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
      $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    }
    $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::None
    $graphics.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighSpeed
    $fromRect = New-Object System.Drawing.Rectangle $left, $top, $cropW, $cropH
    $toRect = New-Object System.Drawing.Rectangle 0, 0, $outW, $outH
    $graphics.DrawImage($image, $toRect, $fromRect, [System.Drawing.GraphicsUnit]::Pixel)
  } finally {
    $graphics.Dispose()
  }

  $outDir = [System.IO.Path]::GetDirectoryName($Out)
  if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
  $target.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
  $target.Dispose()
  Write-Output ('{0},{1}' -f $outW, $outH)
} finally {
  $image.Dispose()
}