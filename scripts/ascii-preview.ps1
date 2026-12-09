$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$args0 = $args
$src = $args0[0]
$cols = if ($args0.Count -gt 1) { [int]$args0[1] } else { 72 }

$bmp = [System.Drawing.Bitmap]::FromFile($src)
"image: $($bmp.Width)x$($bmp.Height)"

# brightness map: downsample by max (keeps thin light strokes visible)
$rows = [Math]::Max(8, [int]($cols * $bmp.Height / $bmp.Width / 2.1))
$chars = ' .:-=+*#%@'
$bright = 0
$total = 0
for ($r = 0; $r -lt $rows; $r++) {
  $line = ''
  for ($c = 0; $c -lt $cols; $c++) {
    $x0 = [int]($c * $bmp.Width / $cols)
    $x1 = [Math]::Min($bmp.Width - 1, [int](($c + 1) * $bmp.Width / $cols))
    $y0 = [int]($r * $bmp.Height / $rows)
    $y1 = [Math]::Min($bmp.Height - 1, [int](($r + 1) * $bmp.Height / $rows))
    $max = 0.0
    for ($y = $y0; $y -le $y1; $y += 2) {
      for ($x = $x0; $x -le $x1; $x += 2) {
        $p = $bmp.GetPixel($x, $y)
        $l = 0.299 * $p.R + 0.587 * $p.G + 0.114 * $p.B
        if ($l -gt $max) { $max = $l }
      }
    }
    $idx = [int]([Math]::Min(9, [Math]::Floor($max / 25.6)))
    $line += $chars[$idx]
  }
  $line
}

# how much of the image is "bright enough to be text"
for ($y = 0; $y -lt $bmp.Height; $y += 2) {
  for ($x = 0; $x -lt $bmp.Width; $x += 2) {
    $p = $bmp.GetPixel($x, $y)
    $l = 0.299 * $p.R + 0.587 * $p.G + 0.114 * $p.B
    $total++
    if ($l -gt 150) { $bright++ }
  }
}
"bright(>150) share: $([Math]::Round(100.0 * $bright / $total, 2))%"
$bmp.Dispose()