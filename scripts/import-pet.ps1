# dsh-search-out - derive the pet sprite from a user-supplied picture
#
# The pet window draws a square sprite into a small layered window, so the input
# must be: square, transparent around the character, and sized to the window.
#
# Steps: trim the white margin, crop a square around the subject, scale to 256px,
# then replace near-white pixels with transparency. Output is always
# assets/pet/pet.png (the file lib/ paths reference).
#
# usage:
#   powershell -File scripts/import-pet.ps1 -Source "C:\path\to\image.png"
#   powershell -File scripts/import-pet.ps1 -Source img.png -Zoom 0.9 -FocusY 0.42
#
#   -Zoom    how much of the square the subject fills (1 = fills the frame)
#   -FocusY  vertical centre of interest inside the trimmed image (0 = top, 1 = bottom)
#   -FocusX  horizontal centre of interest
param(
  [Parameter(Mandatory = $true)][string]$Source,
  [double]$Zoom = 0.93,
  [double]$FocusX = 0.5,
  [double]$FocusY = 0.33,
  [double]$WhiteCut = 0.94,
  [int]$Size = 256
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

if (-not (Test-Path -LiteralPath $Source)) {
  [Console]::Error.WriteLine("import-pet: source not found: $Source")
  exit 2
}

$out = Join-Path (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)) 'assets\pet\pet.png'
$img = New-Object System.Drawing.Bitmap $Source
$w = $img.Width
$h = $img.Height

# --- 1. find the subject: ignore pixels that are essentially white ------------
# Sampled every 3px; good enough for a bounding box and much faster than a full scan.
$minX = $w; $minY = $h; $maxX = -1; $maxY = -1
$cut = [int](255 * $WhiteCut)
for ($y = 0; $y -lt $h; $y += 3) {
  for ($x = 0; $x -lt $w; $x += 3) {
    $p = $img.GetPixel($x, $y)
    if ($p.A -lt 16) { continue }
    if ($p.R -ge $cut -and $p.G -ge $cut -and $p.B -ge $cut) { continue }
    if ($x -lt $minX) { $minX = $x }
    if ($y -lt $minY) { $minY = $y }
    if ($x -gt $maxX) { $maxX = $x }
    if ($y -gt $maxY) { $maxY = $y }
  }
}
if ($maxX -lt 0) {
  # nothing but white: use the whole image
  $minX = 0; $minY = 0; $maxX = $w - 1; $maxY = $h - 1
}
$subW = $maxX - $minX + 1
$subH = $maxY - $minY + 1
Write-Output ("subject box: {0},{1} {2}x{3} (from {4}x{5})" -f $minX, $minY, $subW, $subH, $w, $h)

# --- 2. square crop around the focus point -----------------------------------
# Sides are taken from the smaller dimension so the character is never clipped
# horizontally when a tall image is trimmed.
$side = [Math]::Max($subW, $subH)
if ($side -lt 1) { $side = 1 }
$side = [int]($side / [Math]::Max(0.1, $Zoom))
if ($side -gt [Math]::Min($w, $h)) { $side = [Math]::Min($w, $h) }

$centerX = $minX + [int]($subW * $FocusX)
$centerY = $minY + [int]($subH * $FocusY)
$left = $centerX - [int]($side / 2)
$top = $centerY - [int]($side / 2)
if ($left -lt 0) { $left = 0 }
if ($top -lt 0) { $top = 0 }
if (($left + $side) -gt $w) { $left = $w - $side }
if (($top + $side) -gt $h) { $top = $h - $side }
if ($left -lt 0) { $left = 0 }
if ($top -lt 0) { $top = 0 }
Write-Output ("square crop: {0},{1} {2}x{2} -> {3}px" -f $left, $top, $side, $Size)

# --- 3. scale and clear the background --------------------------------------
$target = New-Object System.Drawing.Bitmap $Size, $Size, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$g = [System.Drawing.Graphics]::FromImage($target)
$g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
$g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
$srcRect = New-Object System.Drawing.Rectangle $left, $top, $side, $side
$dstRect = New-Object System.Drawing.Rectangle 0, 0, $Size, $Size
$g.DrawImage($img, $dstRect, $srcRect, [System.Drawing.GraphicsUnit]::Pixel)
$g.Dispose()
$img.Dispose()

# White -> transparent.
#
# Via LockBits, not SetPixel: SetPixel leaves the bitmap locked against Save()
# ("A generic error occurred in GDI+") and is far slower for 65k pixels.
$rect = New-Object System.Drawing.Rectangle 0, 0, $Size, $Size
$data = $target.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadWrite, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
try {
  $bytes = New-Object byte[] ($data.Stride * $Size)
  [System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $bytes, 0, $bytes.Length)
  for ($y = 0; $y -lt $Size; $y++) {
    $row = $y * $data.Stride
    for ($x = 0; $x -lt $Size; $x++) {
      $i = $row + $x * 4          # BGRA byte order
      $b = $bytes[$i]; $g2 = $bytes[$i + 1]; $r = $bytes[$i + 2]; $a = $bytes[$i + 3]
      if ($a -lt 16) { continue }
      $luma = ($r + $g2 + $b) / 3.0
      if ($r -ge $cut -and $g2 -ge $cut -and $b -ge $cut) {
        $bytes[$i + 3] = 0
      } elseif ($luma -gt 236) {
        # Narrow ramp (236..255) instead of 200..255: only near-white pixels get
        # partial alpha, so the sprite keeps a crisp edge instead of a pale halo.
        $alpha = [int](255 * (255 - $luma) / 19)
        if ($alpha -lt 0) { $alpha = 0 }
        if ($alpha -gt 255) { $alpha = 255 }
        $bytes[$i + 3] = [byte]$alpha
      }
    }
  }
  [System.Runtime.InteropServices.Marshal]::Copy($bytes, 0, $data.Scan0, $bytes.Length)
} finally {
  $target.UnlockBits($data)
}

$outDir = Split-Path -Parent $out
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
$target.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
$target.Dispose()

# report how much is opaque, so a fully-blank import is obvious
$check = New-Object System.Drawing.Bitmap $out
$opaque = 0
for ($y = 0; $y -lt $check.Height; $y += 4) {
  for ($x = 0; $x -lt $check.Width; $x += 4) {
    if ($check.GetPixel($x, $y).A -gt 40) { $opaque++ }
  }
}
$check.Dispose()
$sampled = [Math]::Ceiling($Size / 4) * [Math]::Ceiling($Size / 4)
Write-Output ("written: {0}" -f $out)
Write-Output ("opaque coverage: {0:P1}" -f ($opaque / $sampled))