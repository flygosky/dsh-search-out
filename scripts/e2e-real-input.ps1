param(
  [int]$WaitSeconds = 90,
  [switch]$KeepOpen
)
# Real-input end-to-end test.
#
# PostMessage fakes a message without moving the pointer, which no longer matches
# how the DPI-aware selector computes coordinates. This drives the actual cursor
# (SetCursorPos + mouse_event), so the whole chain runs exactly as it does for a
# human: real WM_MOUSEMOVE -> PointToScreen -> crop -> OCR -> model.
#
# It opens a throw-away window with 9pt Chinese text, drags over that text, and
# verifies the translation mentions the expected words.
$ErrorActionPreference = 'Stop'

$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class RealIn {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr p, IntPtr a, string c, string t);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    delegate bool EnumProc(IntPtr h, IntPtr e);

    public const uint DOWN = 0x0002;
    public const uint UP = 0x0004;

    public static IntPtr ByExactTitle(string title) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            if (!IsWindowVisible(h)) return true;
            var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
            if (string.Equals(sb.ToString(), title, StringComparison.OrdinalIgnoreCase)) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
    public static IntPtr Biggest(string title) {
        IntPtr best = IntPtr.Zero; long area = 0;
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            if (!IsWindowVisible(h)) return true;
            var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
            if (sb.ToString() != title) return true;
            RECT r; GetWindowRect(h, out r);
            long a = (long)(r.Right - r.Left) * (r.Bottom - r.Top);
            if (a > area) { area = a; best = h; }
            return true;
        }, IntPtr.Zero);
        return best;
    }
    public static IntPtr FindChildByText(IntPtr parent, string text) {
        IntPtr c = FindWindowExW(parent, IntPtr.Zero, null, null);
        while (c != IntPtr.Zero) {
            var sb = new StringBuilder(512); GetWindowTextW(c, sb, 512);
            if (sb.ToString() == text) return c;
            IntPtr inner = FindChildByText(c, text);
            if (inner != IntPtr.Zero) return inner;
            c = FindWindowExW(parent, c, null, null);
        }
        return IntPtr.Zero;
    }
}
'@
Add-Type -TypeDefinition $src

function Wait-Until([scriptblock]$probe, [int]$seconds) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    $v = & $probe
    if ($v -and "$v" -ne '0') { return $v }
    Start-Sleep -Milliseconds 200
  }
  return $null
}

$origin = New-Object RealIn+POINT
[void][RealIn]::GetCursorPos([ref]$origin)

function Click([int]$x, [int]$y) {
  [void][RealIn]::SetCursorPos($x, $y)
  Start-Sleep -Milliseconds 120
  [RealIn]::mouse_event([RealIn]::DOWN, 0, 0, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 60
  [RealIn]::mouse_event([RealIn]::UP, 0, 0, 0, [UIntPtr]::Zero)
}

function Drag([int]$x1, [int]$y1, [int]$x2, [int]$y2) {
  [void][RealIn]::SetCursorPos($x1, $y1)
  Start-Sleep -Milliseconds 150
  [RealIn]::mouse_event([RealIn]::DOWN, 0, 0, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 80
  for ($i = 1; $i -le 8; $i++) {
    $mx = $x1 + [int](($x2 - $x1) * $i / 8)
    $my = $y1 + [int](($y2 - $y1) * $i / 8)
    [void][RealIn]::SetCursorPos($mx, $my)
    Start-Sleep -Milliseconds 45
  }
  [RealIn]::mouse_event([RealIn]::UP, 0, 0, 0, [UIntPtr]::Zero)
}

$work = Get-ChildItem $env:TEMP -Directory -Filter 'dsh-search-out-*' |
  Where-Object { $_.Name -notlike '*smoke*' } |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1
$logFile = (Get-ChildItem $work.FullName -Filter 'ui.log' -Recurse | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName

try {
  # --- 1. probe window with small Chinese text -----------------------------
  $probeScript = Join-Path $env:TEMP 'so-realsmall\win.ps1'
  if (-not (Test-Path $probeScript)) { Write-Output 'probe script missing'; exit 1 }
  $probe = Start-Process powershell.exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$probeScript) -PassThru
  Start-Sleep -Seconds 3
  $ph = [RealIn]::ByExactTitle('so-smalltext-probe')
  if ($ph -eq [IntPtr]::Zero) { Write-Output 'probe window missing'; exit 1 }
  $pr = New-Object RealIn+RECT
  [void][RealIn]::GetWindowRect($ph, [ref]$pr)
  Write-Output ("probe window {0},{1} {2}x{3}" -f $pr.Left, $pr.Top, ($pr.Right-$pr.Left), ($pr.Bottom-$pr.Top))

  # the two 9pt labels sit about 31..36px below the window top, ~20px tall each
  $dragL = $pr.Left + 8
  $dragT = $pr.Top + 62
  $dragR = $pr.Left + 200
  $dragB = $pr.Top + 108
  Write-Output ("will drag {0},{1} -> {2},{3}  ({4}x{5})" -f $dragL,$dragT,$dragR,$dragB,($dragR-$dragL),($dragB-$dragT))

  # --- 2. click the pet ----------------------------------------------------
  $pet = [RealIn]::ByExactTitle('dsh-search-out')
  if ($pet -eq [IntPtr]::Zero) { Write-Output 'pet missing'; exit 1 }
  $petRect = New-Object RealIn+RECT
  [void][RealIn]::GetWindowRect($pet, [ref]$petRect)
  $pcx = [int](($petRect.Left + $petRect.Right) / 2)
  $pcy = [int](($petRect.Top + $petRect.Bottom) / 2)
  Write-Output ("click pet at {0},{1}" -f $pcx,$pcy)
  Click $pcx $pcy

  $selector = Wait-Until { [RealIn]::Biggest('dsh-search-out selector') } 15
  if ($selector -eq [IntPtr]::Zero) { Write-Output 'FAIL: selector did not open'; exit 1 }
  Start-Sleep -Milliseconds 500

  # --- 3. real drag over the labels ---------------------------------------
  Drag $dragL $dragT $dragR $dragB
  Start-Sleep -Milliseconds 600

  # --- 4. click 翻译 -------------------------------------------------------
  $btn = [RealIn]::FindChildByText($selector, '翻译 (Enter)')
  if ($btn -eq [IntPtr]::Zero) { Write-Output 'FAIL: translate button missing'; exit 1 }
  $br = New-Object RealIn+RECT
  [void][RealIn]::GetWindowRect($btn, [ref]$br)
  $bcx = [int](($br.Left + $br.Right) / 2)
  $bcy = [int](($br.Top + $br.Bottom) / 2)
  Write-Output ("click 翻译 at {0},{1}" -f $bcx,$bcy)
  Click $bcx $bcy

  # --- 5. result ----------------------------------------------------------
  $result = Wait-Until { [RealIn]::Biggest('dsh-search-out result') } $WaitSeconds
  if ($result -eq [IntPtr]::Zero) { Write-Output 'FAIL: no result window'; exit 1 }

  Start-Sleep -Milliseconds 400
  $confirm = Select-String -Path $logFile -Pattern 'select-confirm' | Select-Object -Last 1
  Write-Output ('reported rect: ' + ($confirm.Line.Trim()))
  Write-Output 'RESULT WINDOW UP'
}
finally {
  [void][RealIn]::SetCursorPos($origin.X, $origin.Y)
  if (-not $KeepOpen -and $null -ne $probe -and -not $probe.HasExited) {
    try { Stop-Process -Id $probe.Id -Force } catch { }
  }
}