param(
  [int]$Left = 300,
  [int]$Top = 300,
  [int]$Right = 900,
  [int]$Bottom = 640,
  [int]$WaitSeconds = 180
)
# End-to-end equivalent of a human gesture:
#   click the pet -> selector appears -> drag a rectangle -> press "翻译" -> wait for the result card.
# Uses PostMessage, so no physical mouse is needed.

$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class E2E {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowW(string cls, string title);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
    private delegate bool EnumProc(IntPtr h, IntPtr e);

    public static IntPtr ByExactTitle(string title) {
        return FindWindowW(null, title);
    }

    public static IntPtr Biggest(string title) {
        IntPtr best = IntPtr.Zero; long bestArea = 0;
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            if (!IsWindowVisible(h)) return true;
            var sb = new StringBuilder(512); GetWindowTextW(h, sb, 512);
            if (sb.ToString() != title) return true;
            RECT r; GetWindowRect(h, out r);
            long area = (long)(r.Right - r.Left) * (r.Bottom - r.Top);
            if (area > bestArea) { bestArea = area; best = h; }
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

    public static string Children(IntPtr parent) {
        var sb = new StringBuilder();
        int n = 0;
        IntPtr c = FindWindowExW(parent, IntPtr.Zero, null, null);
        while (c != IntPtr.Zero && n < 20) {
            var ts = new StringBuilder(256); GetWindowTextW(c, ts, 256);
            var cs = new StringBuilder(256); GetClassNameW(c, cs, 256);
            RECT r; GetWindowRect(c, out r);
            sb.Append("[" + cs.ToString() + " text=" + ts.ToString() + " " + (r.Right-r.Left) + "x" + (r.Bottom-r.Top) + " visible=" + IsWindowVisible(c) + "] ");
            n++; c = FindWindowExW(parent, c, null, null);
        }
        return n == 0 ? "no child windows" : sb.ToString();
    }

    public static void ClickAt(IntPtr h, int x, int y) {
        IntPtr lp = new IntPtr((y << 16) | (x & 0xFFFF));
        PostMessageW(h, 0x0200, IntPtr.Zero, lp);
        PostMessageW(h, 0x0201, new IntPtr(1), lp);
        PostMessageW(h, 0x0202, IntPtr.Zero, lp);
    }
}
'@
Add-Type -TypeDefinition $src

function Wait-Until([scriptblock]$probe, [int]$seconds, [int]$stepMs = 250) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    $value = & $probe
    if ($null -ne $value -and "$value" -ne '' -and "$value" -ne '0') { return $value }
    Start-Sleep -Milliseconds $stepMs
  }
  return $null
}

Write-Output '1) pet'
$pet = [E2E]::ByExactTitle('dsh-search-out')
if ($pet -eq [IntPtr]::Zero) { Write-Output '   FAIL: pet window not found'; exit 1 }
Write-Output ("   hwnd={0}" -f $pet)

Write-Output '2) click the pet'
[E2E]::ClickAt($pet, 64, 64)
$selector = Wait-Until { [E2E]::Biggest('dsh-search-out selector') } 15
if ($selector -eq [IntPtr]::Zero) { Write-Output '   FAIL: selector did not open'; exit 1 }
$rect = New-Object E2E+RECT
[void][E2E]::GetWindowRect($selector, [ref]$rect)
Write-Output ("   selector hwnd={0} rect={1},{2} {3}x{4}" -f $selector, $rect.Left, $rect.Top, ($rect.Right - $rect.Left), ($rect.Bottom - $rect.Top))

Write-Output ("3) drag {0},{1} -> {2},{3}" -f $Left, $Top, $Right, $Bottom)
$down = [IntPtr]((($Top -shl 16) -bor $Left))
[void][E2E]::PostMessageW($selector, 0x0201, [IntPtr]1, $down)
Start-Sleep -Milliseconds 150
foreach ($step in 1..6) {
  $mx = $Left + [int](($Right - $Left) * $step / 6)
  $my = $Top + [int](($Bottom - $Top) * $step / 6)
  $mv = [IntPtr]((($my -shl 16) -bor $mx))
  [void][E2E]::PostMessageW($selector, 0x0200, [IntPtr]1, $mv)
  Start-Sleep -Milliseconds 60
}
$up = [IntPtr]((($Bottom -shl 16) -bor $Right))
[void][E2E]::PostMessageW($selector, 0x0202, [IntPtr]0, $up)
Start-Sleep -Milliseconds 500

Write-Output ('3b) selector children: ' + [E2E]::Children($selector))
Write-Output '4) press 翻译'
$button = [E2E]::FindChildByText($selector, '翻译 (Enter)')
if ($button -eq [IntPtr]::Zero) { Write-Output '   FAIL: translate button not found'; exit 1 }
[void][E2E]::PostMessageW($button, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)  # BM_CLICK

Write-Output '5) wait for the result card'
$result = Wait-Until { [E2E]::Biggest('dsh-search-out result') } $WaitSeconds 500
if ($result -eq [IntPtr]::Zero) { Write-Output '   FAIL: no result window appeared'; exit 1 }
$r2 = New-Object E2E+RECT
[void][E2E]::GetWindowRect($result, [ref]$r2)
Write-Output ("   result hwnd={0} rect={1},{2} {3}x{4}" -f $result, $r2.Left, $r2.Top, ($r2.Right - $r2.Left), ($r2.Bottom - $r2.Top))
Write-Output 'E2E OK'