# e2e-prompt-typing.ps1 - does the question box actually receive keystrokes?
#
# The old e2e used the `prompt-submit` hook, which fills the box from the host
# side and therefore could never catch "I cannot type in it". This script opens
# the real prompt window and checks the two things that decide whether a human
# can type:
#
#   1. is the prompt the FOREGROUND window (otherwise the keys go to whoever is)
#   2. does the edit control accept WM_CHAR and echo it back
#
# Exit code 0 and a final `PROMPT TYPING OK` line mean both hold.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

public class PromptProbe {
    public delegate bool EnumProc(IntPtr hwnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumProc callback, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hwnd, StringBuilder text, int max);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageW")]
    public static extern IntPtr SendMessageText(IntPtr hwnd, uint msg, IntPtr wParam, StringBuilder lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int max);

    public static string Describe(IntPtr hwnd) {
        StringBuilder cls = new StringBuilder(256);
        StringBuilder title = new StringBuilder(256);
        GetClassName(hwnd, cls, 256);
        GetWindowText(hwnd, title, 256);
        return cls.ToString() + " / '" + title.ToString() + "'";
    }

    public static IntPtr FindEdit(IntPtr parent) {
        IntPtr found = IntPtr.Zero;
        EnumChildWindows(parent, delegate(IntPtr hwnd, IntPtr lParam) {
            StringBuilder sb = new StringBuilder(256);
            GetClassName(hwnd, sb, 256);
            if (sb.ToString().IndexOf("EDIT", StringComparison.OrdinalIgnoreCase) >= 0) {
                found = hwnd;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static string TextOf(IntPtr hwnd) {
        StringBuilder sb = new StringBuilder(4096);
        SendMessageText(hwnd, 0x000D, (IntPtr)4096, sb);
        return sb.ToString();
    }
}
'@

$root = Split-Path -Parent $PSScriptRoot
$work = Join-Path $env:TEMP ("dsh-search-out-prompt-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$cmdFile = Join-Path $work 'cmds.jsonl'
$evtFile = Join-Path $work 'evts.jsonl'
$logFile = Join-Path $work 'ui.log'
Set-Content -LiteralPath $cmdFile -Value '' -NoNewline
Set-Content -LiteralPath $evtFile -Value '' -NoNewline

function Send-Cmd($object) {
    $line = ($object | ConvertTo-Json -Compress -Depth 6) + "`n"
    [System.IO.File]::AppendAllText($cmdFile, $line, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-Events {
    if (-not (Test-Path -LiteralPath $evtFile)) { return @() }
    $raw = [System.IO.File]::ReadAllText($evtFile)
    $result = @()
    foreach ($line in ($raw -split "`n")) {
        $trimmed = $line.Trim()
        if ($trimmed -eq '') { continue }
        try { $result += ($trimmed | ConvertFrom-Json) } catch { }
    }
    return $result
}

function Wait-EventKind([string]$kind, [int]$timeoutMs = 8000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        foreach ($event in (Read-Events)) { if ($event.evt -eq $kind) { return $event } }
        Start-Sleep -Milliseconds 80
    }
    return $null
}

$proc = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass',
    '-File', (Join-Path $root 'assets\win\ui.ps1'),
    '-Sprite', (Join-Path $root 'assets\pet\pet.png'),
    '-CmdFile', $cmdFile,
    '-EvtFile', $evtFile,
    '-Log', $logFile,
    '-X', '400', '-Y', '400'
)

$failed = 0
try {
    if (-not (Wait-EventKind 'ready' 15000)) { throw 'the shell never reported ready' }

    # Reproduce the REAL order: the question box opens right after the fullscreen
    # selector overlay closed. That overlay grabs and releases activation, which is
    # where the focus was getting lost.
    $shot = Join-Path $work 'shot.png'
    Add-Type -AssemblyName System.Drawing
    $screen = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object System.Drawing.Bitmap $screen.Width, $screen.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($screen.X, $screen.Y, 0, 0, $bmp.Size)
    $g.Dispose()
    $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Send-Cmd @{ cmd = 'select'; seq = 5; image = $shot; screen = @{ x = $screen.X; y = $screen.Y; w = $screen.Width; h = $screen.Height }; auto = @{ x = 300; y = 300; w = 260; h = 120; mode = 'ask' } }
    if (-not (Wait-EventKind 'select-confirm' 12000)) { throw 'the selector never confirmed' }
    Start-Sleep -Milliseconds 250

    Send-Cmd @{ cmd = 'prompt'; title = '对选中区域提问'; placeholder = '例如：这段报错是什么意思？'; seq = 7 }
    $window = $null
    $deadline = (Get-Date).AddSeconds(8)
    while ($null -eq $window -and (Get-Date) -lt $deadline) {
        foreach ($event in (Read-Events)) {
            if ($event.evt -eq 'window' -and $event.kind -eq 'prompt') { $window = $event; break }
        }
        Start-Sleep -Milliseconds 100
    }
    if ($null -eq $window) { throw 'no prompt window event' }

    $prompt = [PromptProbe]::FindWindow([NullString]::Value, 'dsh-search-out prompt')
    "prompt hwnd: $prompt"
    if ($prompt -eq [IntPtr]::Zero) { throw 'the prompt window was not found' }

    Start-Sleep -Milliseconds 300
    $foreground = [PromptProbe]::GetForegroundWindow()
    $isForeground = ($foreground -eq $prompt)
    "foreground hwnd: $foreground  is prompt: $isForeground  ($([PromptProbe]::Describe($foreground)))"
    "prompt window: $([PromptProbe]::Describe($prompt))"

    $edit = [PromptProbe]::FindEdit($prompt)
    "edit hwnd: $edit"
    if ($edit -eq [IntPtr]::Zero) { throw 'no edit control inside the prompt' }

    $toType = 'abc'
    for ($i = 0; $i -lt $toType.Length; $i++) {
        $code = [int][char]$toType[$i]
        [void][PromptProbe]::PostMessage($edit, 0x0102, [IntPtr]$code, [IntPtr]::Zero)
        Start-Sleep -Milliseconds 40
    }
    Start-Sleep -Milliseconds 200
    $typed = [PromptProbe]::TextOf($edit)
    "typed text: '$typed'"

    Send-Cmd @{ cmd = 'prompt-submit' }
    $result = Wait-EventKind 'prompt-result' 4000
    if ($result) { "submitted: '$($result.text)'" } else { 'submitted: (no prompt-result event)' }

    if (-not $isForeground) {
        'PROMPT NOT FOREGROUND - a human typing would reach another window'
        $failed++
    }
    if ($typed -ne 'abc') {
        "EDIT DID NOT RECEIVE WM_CHAR (got '$typed')"
        $failed++
    }
    if (-not $result -or $result.text -ne 'abc') {
        "SUBMIT DID NOT RETURN THE TYPED TEXT (got '$($result.text)')"
        $failed++
    }

    Send-Cmd @{ cmd = 'quit' }
    Start-Sleep -Milliseconds 400
} catch {
    "ERROR: $($_.Exception.Message)"
    $failed++
} finally {
    if (-not $proc.HasExited) { try { $proc.Kill() } catch { } }
}

if ($failed -eq 0) { "`nPROMPT TYPING OK" } else { "`nPROMPT TYPING FAILED ($failed)" }
exit $failed