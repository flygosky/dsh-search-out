param([int]$WaitSeconds = 180)
# End-to-end for the ASK branch: click pet (double) -> drag -> press 提问 -> wait for
# the question dialog -> type the question -> wait for the answer card.
# Uses only window messages, so no physical keyboard/mouse is needed.

$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class AskE {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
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

function Wait-Until([scriptblock]$probe, [int]$seconds, [int]$stepMs = 250) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    $v = & $probe
    if ($v -and "$v" -ne '0') { return $v }
    Start-Sleep -Milliseconds $stepMs
  }
  return $null
}

$pet = [AskE]::ByExactTitle('dsh-search-out')
if ($pet -eq [IntPtr]::Zero) { Write-Output 'pet not found'; exit 1 }
Write-Output "1) pet hwnd=$pet"

# double click opens the ask branch directly
[void][AskE]::PostMessageW($pet, 0x0201, [IntPtr]1, [IntPtr]::Zero)
[void][AskE]::PostMessageW($pet, 0x0202, [IntPtr]0, [IntPtr]::Zero)
Start-Sleep -Milliseconds 90
[void][AskE]::PostMessageW($pet, 0x0201, [IntPtr]1, [IntPtr]::Zero)
[void][AskE]::PostMessageW($pet, 0x0202, [IntPtr]0, [IntPtr]::Zero)

$selector = Wait-Until { [AskE]::Biggest('dsh-search-out selector') } 15
if ($selector -eq [IntPtr]::Zero) { Write-Output '   selector did not open'; exit 1 }
$rc = New-Object AskE+RECT
[void][AskE]::GetWindowRect($selector, [ref]$rc)
Write-Output ("2) selector {0}x{1}" -f ($rc.Right - $rc.Left), ($rc.Bottom - $rc.Top))

Write-Output '3) drag'
$down = [IntPtr](((200 -shl 16) -bor 200))
[void][AskE]::PostMessageW($selector, 0x0201, [IntPtr]1, $down)
foreach ($s in 1..6) {
  [void][AskE]::PostMessageW($selector, 0x0200, [IntPtr]1, [IntPtr]::new((( (200 + 400 * $s / 6) -shl 16) -bor (200 + 700 * $s / 6))))
  Start-Sleep -Milliseconds 40
}
[void][AskE]::PostMessageW($selector, 0x0202, [IntPtr]0, [IntPtr]::new(((600 -shl 16) -bor 900)))
Start-Sleep -Milliseconds 500

Write-Output '4) press 提问'
$btn = [AskE]::FindChildByText($selector, '提问 (A)')
if ($btn -eq [IntPtr]::Zero) { Write-Output '   ask button not found'; exit 1 }
[void][AskE]::PostMessageW($btn, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)

$prompt = Wait-Until { [AskE]::ByExactTitle('dsh-search-out prompt') } 20
if ($prompt -eq [IntPtr]::Zero) { Write-Output '   question dialog did not open'; exit 1 }
$pr = New-Object AskE+RECT
[void][AskE]::GetWindowRect($prompt, [ref]$pr)
Write-Output ("5) prompt {0}x{1}" -f ($pr.Right - $pr.Left), ($pr.Bottom - $pr.Top))

Write-Output '6) type the question through the test hook'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# The shell polls this file, so a write can collide with its read handle.
# Append UTF-8 with a few retries instead of failing the round.
function Send-Cmd([string]$path, [string]$json) {
  for ($i = 0; $i -lt 40; $i++) {
    try {
      $bytes = [System.Text.Encoding]::UTF8.GetBytes($json + "`n")
      $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
      try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush() } finally { $fs.Dispose() }
      return $true
    } catch {
      Start-Sleep -Milliseconds 50
    }
  }
  Write-Output "   warn: could not append command after retries"
  return $false
}
$work = Get-ChildItem $env:TEMP -Directory -Filter 'dsh-search-out-*' |
  Where-Object { $_.Name -notlike '*smoke*' } |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1
$cmdFile = Get-ChildItem $work.FullName -Filter 'ui-cmds.jsonl' -Recurse | Select-Object -First 1
Send-Cmd $cmdFile.FullName ('{"cmd":"prompt-submit","text":"这是哪个国家的国旗？"}')

Write-Output '7) wait for the answer card'
$result = Wait-Until { [AskE]::Biggest('dsh-search-out result') } $WaitSeconds 500
if ($result -eq [IntPtr]::Zero) { Write-Output '   FAIL: no answer card appeared'; exit 1 }
$rr = New-Object AskE+RECT
[void][AskE]::GetWindowRect($result, [ref]$rr)
Write-Output ("   result {0}x{1}" -f ($rr.Right - $rr.Left), ($rr.Bottom - $rr.Top))
Write-Output 'ASK E2E OK'