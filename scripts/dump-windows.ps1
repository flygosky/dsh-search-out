param([string]$Filter = 'dsh-search-out')
# Detailed dump of matching windows: pid|hwnd|owner|class|exstyle|title|x,y,w,h|childCount
$src = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class WL4 {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [DllImport("user32.dll")] private static extern int GetWindowLong(IntPtr h, int index);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string title);
    private delegate bool EnumProc(IntPtr h, IntPtr e);

    private static int CountChildren(IntPtr h) {
        int n = 0;
        IntPtr child = FindWindowExW(h, IntPtr.Zero, null, null);
        while (child != IntPtr.Zero && n < 64) { n++; child = FindWindowExW(h, child, null, null); }
        return n;
    }

    public static List<string> List() {
        var rows = new List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            if (!IsWindowVisible(h)) return true;
            uint pid; GetWindowThreadProcessId(h, out pid);
            var t = new StringBuilder(512); GetWindowTextW(h, t, 512);
            var c = new StringBuilder(256); GetClassNameW(h, c, 256);
            RECT r; GetWindowRect(h, out r);
            IntPtr owner = GetWindow(h, 4); // GW_OWNER
            int ex = GetWindowLong(h, -20);
            rows.Add(pid + "|" + h + "|" + owner + "|" + c.ToString() + "|0x" + ex.ToString("X") + "|" + t.ToString()
                + "|" + r.Left + "," + r.Top + "," + (r.Right - r.Left) + "x" + (r.Bottom - r.Top) + "|children=" + CountChildren(h));
            return true;
        }, IntPtr.Zero);
        return rows;
    }
}
'@
Add-Type -TypeDefinition $src
try { Add-Type -Name Dpi2 -Namespace WL4 -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);' -ErrorAction Stop | Out-Null; [WL4.Dpi2]::SetProcessDpiAwarenessContext([IntPtr]::new(-4)) | Out-Null } catch { }
$rows = [WL4]::List() | Where-Object { $_ -like "*$Filter*" }
if (-not $rows) { Write-Output 'NO MATCH' } else { $rows | ForEach-Object { $_ } }