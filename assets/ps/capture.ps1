# dsh-search-out - screen capture (Windows / .NET System.Drawing)
#
# Called by lib/capture.js:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File capture.ps1 -Out FILE.png [-X x -Y y -W w -H h] [-Primary]
#
# Without -W/-H the whole virtual desktop is captured (all monitors).
# -Primary restricts the area to the primary display.
# Coordinates are PHYSICAL pixels (the process switches to per-monitor DPI
# awareness before reading geometry), so they match what the selector reports.
#
# stdout: "x,y,w,h" of the rectangle actually captured.

param(
  [Parameter(Mandatory = $true)][string]$Out,
  [int]$X = 0,
  [int]$Y = 0,
  [int]$W = 0,
  [int]$H = 0,
  [switch]$Primary
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

$dpi = @'
using System;
using System.Runtime.InteropServices;
public static class DshSoCaptureDpi {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    public static void Enable() {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch { }
        try { SetProcessDPIAware(); } catch { }
    }
}
'@
try { Add-Type -TypeDefinition $dpi -ErrorAction Stop } catch { }
try { [DshSoCaptureDpi]::Enable() } catch { }

if ($W -le 0 -or $H -le 0) {
  if ($Primary) { $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds }
  else { $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen }
  $X = $bounds.X
  $Y = $bounds.Y
  $W = $bounds.Width
  $H = $bounds.Height
}

if ($W -le 0 -or $H -le 0) {
  [Console]::Error.WriteLine('capture: empty rectangle')
  exit 2
}

$bmp = New-Object System.Drawing.Bitmap $W, $H, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$gfx = [System.Drawing.Graphics]::FromImage($bmp)
try {
  $gfx.CopyFromScreen($X, $Y, 0, 0, (New-Object System.Drawing.Size $W, $H), ([System.Drawing.CopyPixelOperation]::SourceCopy))
  $dir = [System.IO.Path]::GetDirectoryName($Out)
  if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
} catch {
  [Console]::Error.WriteLine('capture failed: ' + $_.Exception.Message)
  exit 3
} finally {
  $gfx.Dispose()
  $bmp.Dispose()
}

Write-Output ('{0},{1},{2},{3}' -f $X, $Y, $W, $H)