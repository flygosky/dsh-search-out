param([string]$Title = 'dsh-search-out')
# Post a synthetic left click to the pet window: proves the window accepts input
# and that the plugin's click -> capture -> select chain runs.
$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class Clicker {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern IntPtr FindWindowW(string cls, string title);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    private delegate bool EnumProc(IntPtr h, IntPtr e);

    public static IntPtr FindByTitle(string title) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            StringBuilder sb = new StringBuilder(512);
            GetWindowTextW(h, sb, 512);
            // exact title match: "dsh-search-out bubble" must not steal the click
            if (string.Equals(sb.ToString(), title, StringComparison.OrdinalIgnoreCase)) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@
Add-Type -TypeDefinition $src

$hwnd = [Clicker]::FindByTitle($Title)
if ($hwnd -eq [IntPtr]::Zero) { Write-Output 'WINDOW NOT FOUND'; exit 1 }
$rect = New-Object Clicker+RECT
[void][Clicker]::GetWindowRect($hwnd, [ref]$rect)
$w = $rect.Right - $rect.Left
$h = $rect.Bottom - $rect.Top
$cx = [int](($rect.Left + $rect.Right) / 2)
$cy = [int](($rect.Top + $rect.Bottom) / 2)
Write-Output ("hwnd={0} rect={1},{2} {3}x{4} center={5},{6}" -f $hwnd, $rect.Left, $rect.Top, $w, $h, $cx, $cy)

[void][Clicker]::SetCursorPos($cx, $cy)
Start-Sleep -Milliseconds 150
# lParam is client-relative
$clientX = [int](($rect.Right - $rect.Left) / 2)
$clientY = [int](($rect.Bottom - $rect.Top) / 2)
$lparamDown = [IntPtr](($clientY -shl 16) -bor ($clientX -band 0xFFFF))
[void][Clicker]::PostMessageW($hwnd, 0x0200, [IntPtr]::Zero, $lparamDown)   # WM_MOUSEMOVE
Start-Sleep -Milliseconds 60
[void][Clicker]::PostMessageW($hwnd, 0x0201, [IntPtr]1, $lparamDown)        # WM_LBUTTONDOWN
Start-Sleep -Milliseconds 80
[void][Clicker]::PostMessageW($hwnd, 0x0202, [IntPtr]0, $lparamDown)       # WM_LBUTTONUP
Write-Output 'click posted'