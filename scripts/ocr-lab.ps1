$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# resolve the package root from this script's own location (scripts/..), so the
# lab works from any checkout instead of one hardcoded machine path
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$ocr = Join-Path $root 'assets\ps\ocr.ps1'
$work = Join-Path $env:TEMP 'ocr-lab'
New-Item -ItemType Directory -Path $work -Force | Out-Null

function Run-Ocr([string]$path) {
  $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ocr -Path $path 2>&1
  return (($out | Out-String).Trim())
}

function Variant([string]$src, [string]$name, [scriptblock]$transform) {
  $bmp = [System.Drawing.Bitmap]::FromFile($src)
  try {
    $dst = & $transform $bmp
    $path = Join-Path $work ($name + '.png')
    $dst.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    $dst.Dispose()
    return $path
  } finally { $bmp.Dispose() }
}

function Mean-Luma([System.Drawing.Bitmap]$bmp) {
  $sum = 0.0; $n = 0
  for ($y = 0; $y -lt $bmp.Height; $y += 3) {
    for ($x = 0; $x -lt $bmp.Width; $x += 3) {
      $c = $bmp.GetPixel($x, $y)
      $sum += (0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B); $n++
    }
  }
  return [Math]::Round($sum / $n, 1)
}

# Sample real crops from the plugin's own scratch dirs (%TEMP%\dsh-search-out-<pid>).
# These are produced by normal use of the assistant; take the newest across all
# sessions so the lab has something to chew on without a hardcoded machine path.
$sources = @()
$scratch = Join-Path $env:TEMP 'dsh-search-out-*'
$sources = Get-ChildItem -Path $scratch -Filter 'selection-*.png' -Recurse -ErrorAction SilentlyContinue |
  Sort-Object LastWriteTime -Descending | Select-Object -First 2
if ($sources.Count -eq 0) {
  "No selection-*.png found under $scratch."
  "框选几次让插件产生裁剪图，或把任意 PNG 放进那个目录再跑本脚本。"
  exit 0
}

foreach ($src in $sources) {
  "=== $($src.Name) ==="
  $bmp = [System.Drawing.Bitmap]::FromFile($src.FullName)
  $luma = Mean-Luma $bmp
  "size: $($bmp.Width)x$($bmp.Height)  mean luma: $luma"
  $bmp.Dispose()

  $plain = Run-Ocr $src.FullName
  "plain        : [$plain]"

  $inv = Variant $src.FullName 'inverted' {
    param($b)
    $n = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    for ($y = 0; $y -lt $b.Height; $y++) {
      for ($x = 0; $x -lt $b.Width; $x++) {
        $c = $b.GetPixel($x, $y)
        $n.SetPixel($x, $y, [System.Drawing.Color]::FromArgb(255, (255 - $c.R), (255 - $c.G), (255 - $c.B)))
      }
    }
    return $n
  }
  "inverted     : [$(Run-Ocr $inv)]"

  $gray = Variant $src.FullName 'gray-threshold' {
    param($b)
    $n = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    for ($y = 0; $y -lt $b.Height; $y++) {
      for ($x = 0; $x -lt $b.Width; $x++) {
        $c = $b.GetPixel($x, $y)
        $l = 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B
        if ($l -gt 128) { $v = 255 } else { $v = 0 }
        $n.SetPixel($x, $y, [System.Drawing.Color]::FromArgb(255, $v, $v, $v))
      }
    }
    return $n
  }
  "gray 128     : [$(Run-Ocr $gray)]"
  ""
}