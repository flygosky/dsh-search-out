# dsh-search-out - bring the DSH window to the foreground
#
# Called by lib/activate.js:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File activate.ps1 [-Match "DeepSeek,DSH"] [-Url http://127.0.0.1:PORT]
#
# Strategy: enumerate top-level windows, pick the first whose title contains one
# of the keywords, restore it when minimised and raise it. When nothing matches
# and -Url is given, open the Web UI instead (single documented fallback).
#
# stdout: one JSON object {"ok":true,"hwnd":N,"title":"..."} or {"ok":false,"reason":"..."}

param(
  [string]$Match = 'DeepSeek Harness,DeepSeek,dsh,DSH',
  [string]$Url = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$src = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class DshSoActivate {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr hwnd, StringBuilder text, int max);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hwnd, int cmd);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, IntPtr pid);
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint attach, uint attachTo, bool on);
    [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr hwnd);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    private delegate bool EnumProc(IntPtr hwnd, IntPtr extra);

    private static List<IntPtr> candidates = new List<IntPtr>();
    private static List<string> titles = new List<string>();

    public static string Find(string[] keywords) {
        candidates.Clear();
        titles.Clear();
        EnumWindows(delegate(IntPtr hwnd, IntPtr extra) {
            if (!IsWindowVisible(hwnd)) return true;
            StringBuilder sb = new StringBuilder(512);
            GetWindowTextW(hwnd, sb, 512);
            string title = sb.ToString();
            if (title.Length == 0) return true;
            foreach (string k in keywords) {
                if (k.Length > 0 && title.IndexOf(k, StringComparison.OrdinalIgnoreCase) >= 0) {
                    candidates.Add(hwnd);
                    titles.Add(title);
                    break;
                }
            }
            return true;
        }, IntPtr.Zero);
        if (candidates.Count == 0) return null;
        return candidates[0].ToString() + "\n" + titles[0];
    }

    public static bool Focus(IntPtr hwnd) {
        if (IsIconic(hwnd)) ShowWindow(hwnd, 9);
        else ShowWindow(hwnd, 5);
        BringWindowToTop(hwnd);
        bool ok = SetForegroundWindow(hwnd);
        if (ok) return true;
        // foreground lock: borrow the foreground thread's input state
        IntPtr fg = GetForegroundWindow();
        uint fgThread = fg == IntPtr.Zero ? 0 : GetWindowThreadProcessId(fg, IntPtr.Zero);
        uint me = GetCurrentThreadId();
        if (fgThread != 0 && fgThread != me) {
            AttachThreadInput(me, fgThread, true);
            ok = SetForegroundWindow(hwnd);
            AttachThreadInput(me, fgThread, false);
        }
        return ok;
    }

    public static string FocusByTitle(string[] keywords) {
        string found = Find(keywords);
        if (found == null) return null;
        string[] parts = found.Split('\n');
        IntPtr hwnd = new IntPtr(long.Parse(parts[0]));
        bool ok = Focus(hwnd);
        return "{\"ok\":" + (ok ? "true" : "false") + ",\"hwnd\":" + parts[0] + ",\"title\":\"" + parts[1].Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"}";
    }
}
'@
Add-Type -TypeDefinition $src -Language CSharp -ErrorAction Stop

$keywords = @($Match -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
$result = [DshSoActivate]::FocusByTitle($keywords)
if ($null -ne $result) {
  Write-Output $result
  exit 0
}

if ($Url -ne '') {
  try {
    Start-Process $Url
    Write-Output '{"ok":false,"reason":"no-window","openedUrl":true}'
    exit 0
  } catch {
    Write-Output ('{"ok":false,"reason":"no-window","error":"' + $_.Exception.Message.Replace('"', "'") + '"}')
    exit 0
  }
}

Write-Output '{"ok":false,"reason":"no-window"}'
exit 0