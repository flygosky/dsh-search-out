# dsh-search-out — 桌宠位图生成器（新增）
#
# 用 System.Drawing 以确定性方式画出桌宠 sprite，避免引入第三方图片资源和授权问题。
# 产物：assets/pet/pet.png（256x256，透明背景，@2x 供 128px 显示）
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/gen-pet.ps1

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$out = Join-Path (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)) 'assets\pet\pet.png'
$dir = Split-Path -Parent $out
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

$W = 256
$bmp = New-Object System.Drawing.Bitmap $W, $W, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
$g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
$g.Clear([System.Drawing.Color]::Transparent)

function New-RoundedBrush($colorTop, $colorBottom, $rect) {
  $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush $rect, $colorTop, $colorBottom, 90.0
  return $brush
}

# --- 地面阴影 ---------------------------------------------------------------
$shadow = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(38, 20, 60, 70))
$g.FillEllipse($shadow, 52, 212, 152, 26)
$shadow.Dispose()

# --- 身体（渐变圆） ---------------------------------------------------------
$bodyRect = New-Object System.Drawing.Rectangle 40, 48, 176, 176
$bodyBrush = New-RoundedBrush ([System.Drawing.Color]::FromArgb(255, 104, 226, 206)) ([System.Drawing.Color]::FromArgb(255, 32, 122, 128)) $bodyRect
$g.FillEllipse($bodyBrush, $bodyRect)
$bodyBrush.Dispose()

# 高光
$hi = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(52, 255, 255, 255))
$g.FillEllipse($hi, 64, 66, 74, 54)
$hi.Dispose()

# 描边
$pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(70, 12, 48, 54)), 3
$g.DrawEllipse($pen, $bodyRect)
$pen.Dispose()

# --- 眼睛 -------------------------------------------------------------------
$eye = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 18, 40, 46))
$g.FillEllipse($eye, 92, 116, 24, 28)
$g.FillEllipse($eye, 148, 116, 24, 28)
$eye.Dispose()
$glint = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(235, 255, 255, 255))
$g.FillEllipse($glint, 98, 122, 8, 9)
$g.FillEllipse($glint, 154, 122, 8, 9)
$glint.Dispose()

# --- 腮红 -------------------------------------------------------------------
$blush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(90, 255, 128, 148))
$g.FillEllipse($blush, 76, 154, 26, 16)
$g.FillEllipse($blush, 162, 154, 26, 16)
$blush.Dispose()

# --- 笑口 -------------------------------------------------------------------
$mouthPen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(220, 18, 40, 46)), 4
$mouthPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
$mouthPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
$g.DrawArc($mouthPen, 112, 150, 40, 28, 20, 140)
$mouthPen.Dispose()

# --- 放大镜（右上方）--------------------------------------------------------
$ringShadow = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(40, 0, 0, 0)), 14
$ringShadow.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
$ringShadow.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
$g.DrawLine($ringShadow, 196, 106, 224, 134)
$g.DrawEllipse($ringShadow, 148, 34, 76, 76)
$ringShadow.Dispose()

$ring = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 247, 250, 252)), 12
$g.DrawLine($ring, 196, 106, 224, 134)
$g.DrawEllipse($ring, 148, 34, 76, 76)
$ring.Dispose()

$ringInner = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(120, 32, 122, 128)), 2
$g.DrawEllipse($ringInner, 154, 40, 64, 64)
$ringInner.Dispose()

$lens = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(46, 180, 240, 255))
$g.FillEllipse($lens, 154, 40, 64, 64)
$lens.Dispose()

$g.Dispose()
$bmp.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()

Write-Output "pet sprite written: $out"