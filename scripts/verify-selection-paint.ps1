param([int]$Left = 400, [int]$Top = 300, [int]$Right = 1200, [int]$Bottom = 800)
# Leave the selector open with a committed rectangle, capture the screen and
# compare brightness inside vs outside the selection. Proves the rubber band is
# actually painted (the "drag does nothing" bug drew a 0x0 rectangle).

$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class Sel2 {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string cls, string title);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
    private delegate bool EnumProc(IntPtr h, IntPtr e);

    public static IntPtr ByExactTitle(string title) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            if (!IsWindowVisible(h)) return true;
            var sb = new StringBuilder(512); GetWindowTextW(h, sb, 512);
            if (string.Equals(sb.ToString(), title, StringComparison.OrdinalIgnoreCase)) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static IntPtr Biggest(string title) {
        IntPtr best = IntPtr.Zero; long area = 0;
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            if (!IsWindowVisible(h)) return true;
            var sb = new StringBuilder(512); GetWindowTextW(h, sb, 512);
            if (sb.ToString() != title) return true;
            RECT r; GetWindowRect(h, out r);
            long a = (long)(r.Right - r.Left) * (r.Bottom - r.Top);
            if (a > area) { area = a; best = h; }
            return true;
        }, IntPtr.Zero);
        return best;
    }
}
'@
Add-Type -TypeDefinition $src

$pet = [Sel2]::ByExactTitle('dsh-search-out')
if ($pet -eq [IntPtr]::Zero) { Write-Output 'pet not found'; exit 1 }
[void][Sel2]::PostMessageW($pet, 0x0200, [IntPtr]::Zero, [IntPtr]::Zero)
[void][Sel2]::PostMessageW($pet, 0x0201, [IntPtr]1, [IntPtr]::Zero)
[void][Sel2]::PostMessageW($pet, 0x0202, [IntPtr]0, [IntPtr]::Zero)

$selector = [IntPtr]::Zero
for ($i = 0; $i -lt 40 -and $selector -eq [IntPtr]::Zero; $i++) {
  Start-Sleep -Milliseconds 250
  $selector = [Sel2]::Biggest('dsh-search-out selector')
}
if ($selector -eq [IntPtr]::Zero) { Write-Output 'selector did not open'; exit 1 }
Start-Sleep -Milliseconds 400

$down = [IntPtr]((($Top -shl 16) -bor $Left))
[void][Sel2]::PostMessageW($selector, 0x0201, [IntPtr]1, $down)
foreach ($step in 1..8) {
  $mx = $Left + [int](($Right - $Left) * $step / 8)
  $my = $Top + [int](($Bottom - $Top) * $step / 8)
  [void][Sel2]::PostMessageW($selector, 0x0200, [IntPtr]1, [IntPtr]((($my -shl 16) -bor $mx)))
  Start-Sleep -Milliseconds 40
}
[void][Sel2]::PostMessageW($selector, 0x0202, [IntPtr]0, [IntPtr]((($Bottom -shl 16) -bor $Right)))
Start-Sleep -Milliseconds 600

# capture while the selection is still on screen
$out = Join-Path $env:TEMP 'so-pix-sel.png'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PSScriptRoot\..\assets\ps\capture.ps1" -Out $out | Out-Null

Add-Type -AssemblyName System.Drawing
$bmp = New-Object System.Drawing.Bitmap $out
$insideSum = 0.0; $insideN = 0
$outsideSum = 0.0; $outsideN = 0
for ($y = 5; $y -lt $bmp.Height - 5; $y += 17) {
  for ($x = 5; $x -lt $bmp.Width - 5; $x += 17) {
    $p = $bmp.GetPixel($x, $y)
    $lum = 0.299 * $p.R + 0.587 * $p.G + 0.114 * $p.B
    if ($x -ge $Left + 10 -and $x -le $Right - 10 -and $y -ge $Top + 10 -and $y -le $Bottom - 10) { $insideSum += $lum; $insideN++ }
    elseif ($x -lt $Left - 30 -or $x -gt $Right + 30 -or $y -lt $Top - 30 -or $y -gt $Bottom + 30) { $outsideSum += $lum; $outsideN++ }
  }
}
$bmp.Dispose()
$inside = if ($insideN -gt 0) { [Math]::Round($insideSum / $insideN, 1) } else { 0 }
$outside = if ($outsideN -gt 0) { [Math]::Round($outsideSum / $outsideN, 1) } else { 0 }
Write-Output ("inside brightness  = {0}  (n={1})" -f $inside, $insideN)
Write-Output ("outside brightness = {0}  (n={1})" -f $outside, $outsideN)
if ($inside -gt ($outside + 8)) { Write-Output "SELECTION VISIBLE (inside is brighter)" } else { Write-Output "SELECTION NOT VISIBLE" }
Write-Output 'capture: ' + $out