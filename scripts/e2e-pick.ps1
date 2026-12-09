param(
  [int]$Left = 188, [int]$Top = 215, [int]$Right = 388, [int]$Bottom = 271,
  [int]$WaitSeconds = 120
)
# Drags a specific screen rectangle (used to test small UI text), presses 翻译,
# and prints the resulting text so a human can judge accuracy.
$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class PickE {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowExW(IntPtr p, IntPtr a, string c, string t);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
    delegate bool EnumProc(IntPtr h, IntPtr e);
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
    Start-Sleep -Milliseconds 250
  }
  return $null
}

$pet = [PickE]::ByExactTitle('dsh-search-out')
if ($pet -eq [IntPtr]::Zero) { Write-Output 'pet not found'; exit 1 }
[void][PickE]::PostMessageW($pet, 0x0201, [IntPtr]1, [IntPtr]::Zero)
[void][PickE]::PostMessageW($pet, 0x0202, [IntPtr]0, [IntPtr]::Zero)

$selector = Wait-Until { [PickE]::Biggest('dsh-search-out selector') } 15
if ($selector -eq [IntPtr]::Zero) { Write-Output 'selector missing'; exit 1 }

$w = $Right - $Left; $h = $Bottom - $Top
Write-Output ("drag {0},{1} -> {2},{3}  ({4}x{5})" -f $Left,$Top,$Right,$Bottom,$w,$h)
[void][PickE]::PostMessageW($selector, 0x0201, [IntPtr]1, [IntPtr]::new((($Top -shl 16) -bor $Left)))
foreach ($s in 1..6) {
  $mx = $Left + [int]($w * $s / 6)
  $my = $Top + [int]($h * $s / 6)
  [void][PickE]::PostMessageW($selector, 0x0200, [IntPtr]1, [IntPtr]::new((($my -shl 16) -bor $mx)))
  Start-Sleep -Milliseconds 45
}
[void][PickE]::PostMessageW($selector, 0x0202, [IntPtr]0, [IntPtr]::new((($Bottom -shl 16) -bor $Right)))
Start-Sleep -Milliseconds 500

$btn = [PickE]::FindChildByText($selector, '翻译 (Enter)')
if ($btn -eq [IntPtr]::Zero) { Write-Output 'translate button missing'; exit 1 }
[void][PickE]::PostMessageW($btn, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)

$result = Wait-Until { [PickE]::Biggest('dsh-search-out result') } $WaitSeconds
if ($result -eq [IntPtr]::Zero) { Write-Output 'FAIL: no result'; exit 1 }
Write-Output 'RESULT WINDOW UP'
Write-Output 'PRESS ESC TO CLOSE'