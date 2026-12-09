param([int]$WaitSeconds = 180)
# Two consecutive ASK rounds. Round 2 must wait for ITS OWN question and must not
# reuse round 1's answer (the "returns before I asked" bug).

$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class Ask2E {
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

function Wait-Until([scriptblock]$probe, [int]$seconds, [int]$stepMs = 200) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    $v = & $probe
    if ($v -and "$v" -ne '0') { return $v }
    Start-Sleep -Milliseconds $stepMs
  }
  return $null
}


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
$cmdFile = (Get-ChildItem $work.FullName -Filter 'ui-cmds.jsonl' -Recurse | Select-Object -First 1).FullName

function New-Round([string]$label) {
  $pet = [Ask2E]::ByExactTitle('dsh-search-out')
  if ($pet -eq [IntPtr]::Zero) { Write-Output "   $label pet not found"; return $null }
  [void][Ask2E]::PostMessageW($pet, 0x0201, [IntPtr]1, [IntPtr]::Zero)
  [void][Ask2E]::PostMessageW($pet, 0x0202, [IntPtr]0, [IntPtr]::Zero)
  Start-Sleep -Milliseconds 90
  [void][Ask2E]::PostMessageW($pet, 0x0201, [IntPtr]1, [IntPtr]::Zero)
  [void][Ask2E]::PostMessageW($pet, 0x0202, [IntPtr]0, [IntPtr]::Zero)

  $selector = Wait-Until { [Ask2E]::Biggest('dsh-search-out selector') } 15
  if ($selector -eq [IntPtr]::Zero) { Write-Output "   $label selector missing"; return $null }
  $down = [IntPtr](((200 -shl 16) -bor 200))
  [void][Ask2E]::PostMessageW($selector, 0x0201, [IntPtr]1, $down)
  foreach ($s in 1..5) {
    [void][Ask2E]::PostMessageW($selector, 0x0200, [IntPtr]1, [IntPtr]::new(((( 200 + 400 * $s / 5) -shl 16) -bor (200 + 640 * $s / 5))))
    Start-Sleep -Milliseconds 40
  }
  [void][Ask2E]::PostMessageW($selector, 0x0202, [IntPtr]0, [IntPtr]::New(((600 -shl 16) -bor 840)))
  Start-Sleep -Milliseconds 450
  $btn = [Ask2E]::FindChildByText($selector, '提问 (A)')
  if ($btn -eq [IntPtr]::Zero) { Write-Output "   $label ask button missing"; return $null }
  [void][Ask2E]::PostMessageW($btn, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)

  $prompt = Wait-Until { [Ask2E]::ByExactTitle('dsh-search-out prompt') } 20
  if ($prompt -eq [IntPtr]::Zero) { Write-Output "   $label prompt missing"; return $null }
  return @{ Prompt = $prompt }
}

# ---------- round 1 ----------
Write-Output 'ROUND 1: ask, then verify it waits for the typed question'
$r1 = New-Round 'r1'
if ($null -eq $r1) { exit 1 }
Start-Sleep -Milliseconds 400
$early = [Ask2E]::Biggest('dsh-search-out result')
if ($early -ne [IntPtr]::Zero) {
  Write-Output '   FAIL: a result appeared BEFORE any question was typed'
  exit 1
}
Write-Output '   ok: no result before typing (this was the "returns before I asked" bug)'
Send-Cmd $cmdFile ('{"cmd":"prompt-submit","text":"这是什么？"}')
$res1 = Wait-Until { [Ask2E]::Biggest('dsh-search-out result') } $WaitSeconds 400
if ($res1 -eq [IntPtr]::Zero) { Write-Output '   r1 no result'; exit 1 }
Write-Output '   r1 answer shown'
Send-Cmd $cmdFile '{"cmd":"result-close"}'
Start-Sleep -Milliseconds 800

# ---------- round 2 ----------
Write-Output 'ROUND 2: a second ask must not inherit round 1 state'
$r2 = New-Round 'r2'
if ($null -eq $r2) { exit 1 }
Start-Sleep -Milliseconds 400
$early2 = [Ask2E]::Biggest('dsh-search-out result')
if ($early2 -ne [IntPtr]::Zero) {
  Write-Output '   FAIL: round 2 produced a result before its own question (stale event leak)'
  exit 1
}
Write-Output '   ok: round 2 waits for its own question'
Send-Cmd $cmdFile ('{"cmd":"prompt-submit","text":"这块区域说的是什么？"}')
$res2 = Wait-Until { [Ask2E]::Biggest('dsh-search-out result') } $WaitSeconds 400
if ($res2 -eq [IntPtr]::Zero) { Write-Output '   r2 no result'; exit 1 }
Write-Output '   r2 answer shown'
Send-Cmd $cmdFile '{"cmd":"result-close"}'
Start-Sleep -Milliseconds 500

Write-Output 'ASK ROUNDS OK'