# dsh-search-out - desktop pet shell (Windows / PowerShell + WinForms)
#
# One long-lived STA process that owns every window of the search assistant:
#   - pet      128x128 per-pixel-alpha layered window, always on top, no taskbar
#              entry, drag anywhere with a 3 physical-pixel click threshold
#   - bubble   rounded card next to the pet (hints, results, approval alerts)
#   - selector fullscreen overlay showing a frozen screenshot, drag a region,
#              then pick 【翻译】/【提问】/【取消】 (WeChat-style two step)
#   - result   small draggable card with the answer text
#
# Protocol: one JSON object per line.
#   stdin  (host -> UI): bubble / bubble-clear / state / select / result /
#                        result-close / pet-move / ping / quit
#   stdout (UI -> host): ready / click / doubleclick / menu / drag / hover /
#                        unhover / select-confirm / select-cancel /
#                        result-close / closed / error / pong
#
# Window semantics are ported from dsh-desktop-pet (MIT) - see docs/shell-parity.md
# for the line-by-line mapping of drag threshold, always-on-top, skip-taskbar and
# right-click menu behaviour.

param(
  # absolute path to the pet sprite (PNG, transparent background)
  [Parameter(Mandatory = $true)][string]$Sprite,
  # host -> UI command log (JSONL, append-only); polled every few ms
  [Parameter(Mandatory = $true)][string]$CmdFile,
  # UI -> host event log (JSONL, append-only)
  [Parameter(Mandatory = $true)][string]$EvtFile,
  # starting window position, physical pixels
  [int]$X = 1200,
  [int]$Y = 700,
  # logical display size of the pet, physical pixels
  [int]$PetSize = 128,
  # write a debug log here (optional)
  [string]$Log = ''
)

$ErrorActionPreference = 'Stop'
$script:logPath = $Log
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Core

# must run before the first window is created in this process
# keep unhandled exceptions out of a modal dialog: one bad handler would freeze the shell
try { [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException) } catch { }

# DPI awareness first, before WinForms touches any window: see the DshSoDpi block
# below for why this cannot wait until the helper type is declared.
try {
  $dpiBootstrap = @'
using System;
using System.Runtime.InteropServices;
public static class DshSoDpiBoot {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    public static void Enable() {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch { }
        try { SetProcessDPIAware(); } catch { }
    }
}
'@
  Add-Type -TypeDefinition $dpiBootstrap -ErrorAction Stop
  [DshSoDpiBoot]::Enable()
  $script:dpiBootOk = $true
} catch {
  $script:dpiBootOk = $false
}

[System.Windows.Forms.Application]::EnableVisualStyles() | Out-Null
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) | Out-Null

# --------------------------------------------------------- exception safety net
# A WinForms ThreadException dialog is modal and blocks the whole shell: one
# stray null in an event handler would freeze the pet forever. Never let Windows
# show that dialog - log the stack instead and keep running.
try {
  [System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $eventArgs)
    $detail = ''
    try { $detail = $eventArgs.Exception.ToString() } catch { $detail = 'unknown exception' }
    try {
      [System.IO.File]::AppendAllText($script:logPath, ("{0} UNHANDLED {1}`r`n" -f (Get-Date).ToString('HH:mm:ss.fff'), $detail), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
  })
} catch { }
try {
  [System.AppDomain]::CurrentDomain.add_UnhandledException({
    param($sender, $eventArgs)
    try {
      [System.IO.File]::AppendAllText($script:logPath, ("{0} APPDOMAIN {1}`r`n" -f (Get-Date).ToString('HH:mm:ss.fff'), $eventArgs.ExceptionObject.ToString()), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
  })
} catch { }
# ---------------------------------------------------------------- diagnostics
$logLock = New-Object object
function Write-Log([string]$msg) {
  if ($Log -eq '') { return }
  try {
    [System.Threading.Monitor]::Enter($logLock)
    $stamp = (Get-Date).ToString('HH:mm:ss.fff')
    [System.IO.File]::AppendAllText($Log, ($stamp + ' ' + $msg + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
  } catch { } finally { [System.Threading.Monitor]::Exit($logLock) }
}

# ------------------------------------------------------------- output channel
# Events go to an append-only JSONL file instead of stdout: the host may run
# this process with a restricted stdin/stdout (DSH sandbox forbids piped stdio
# in some modes), while a file channel always works and survives restarts.
$outLock = New-Object object
function Send-Event {
  param([string]$Name, [hashtable]$Data)
  $payload = @{ evt = $Name }
  if ($null -ne $Data) { foreach ($k in $Data.Keys) { $payload[$k] = $Data[$k] } }
  $json = ConvertTo-Json -InputObject $payload -Depth 6 -Compress
  [System.Threading.Monitor]::Enter($outLock)
  try {
    [System.IO.File]::AppendAllText($EvtFile, ($json + "`n"), (New-Object System.Text.UTF8Encoding($false)))
  } catch { } finally { [System.Threading.Monitor]::Exit($outLock) }
  Write-Log ('-> ' + $json)
}

function Send-Error([string]$message) {
  Send-Event 'error' @{ message = $message }
}

# ------------------------------------------------------------------ DPI aware
# Declared here, but ENABLED earlier in the file (before EnableVisualStyles runs).
# Windows virtualises coordinates until the process declares awareness: on a 150%
# display a click at screen x=190 arrives as 285, so every selection cropped a
# 1.5x-larger region - the reason small selections "recognised nothing".
$dpiHelper = @'
using System;
using System.Runtime.InteropServices;
public static class DshSoDpi {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    public static void Enable() {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch { }
        try { SetProcessDPIAware(); } catch { }
    }
}
'@
try { Add-Type -TypeDefinition $dpiHelper -ErrorAction Stop } catch { }
try { [DshSoDpi]::Enable() } catch { }

$virtual = [System.Windows.Forms.SystemInformation]::VirtualScreen

# ------------------------------------------------------- layered pet window IO
# UpdateLayeredWindow gives true per-pixel alpha (smooth sprite edges) and makes
# fully transparent pixels click-through, matching the shell's pixel-hit model.
$layered = @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class DshSoLayer {
    [StructLayout(LayoutKind.Sequential)] private struct POINT { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)] private struct SIZE { public int CX; public int CY; }
    [StructLayout(LayoutKind.Sequential, Pack = 1)] private struct BLENDFUNCTION { public byte BlendOp; public byte BlendFlags; public byte SourceConstantAlpha; public byte AlphaFormat; }
    [StructLayout(LayoutKind.Sequential)] private struct BITMAPINFOHEADER {
        public uint biSize; public int biWidth; public int biHeight; public ushort biPlanes; public ushort biBitCount;
        public uint biCompression; public uint biSizeImage; public int biXPelsPerMeter; public int biYPelsPerMeter;
        public uint biClrUsed; public uint biClrImportant;
    }
    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll", SetLastError = true)] private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern bool DeleteDC(IntPtr hdc);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr SelectObject(IntPtr hdc, IntPtr obj);
    [DllImport("gdi32.dll", SetLastError = true)] private static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFOHEADER info, uint usage, out IntPtr bits, IntPtr section, uint offset);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr dst, IntPtr pptDst, ref SIZE size, IntPtr src, ref POINT pptSrc, int colorKey, ref BLENDFUNCTION blend, int flags);
    [DllImport("user32.dll")] private static extern int GetWindowLong(IntPtr hwnd, int index);
    [DllImport("user32.dll")] private static extern int SetWindowLong(IntPtr hwnd, int index, int value);

    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool attach);
    [DllImport("user32.dll")] private static extern void keybd_event(byte vk, byte scan, uint flags, IntPtr extra);
    [DllImport("user32.dll")] private static extern void SwitchToThisWindow(IntPtr hwnd, bool altTab);

    private const byte VK_MENU = 0x12;
    private const uint KEYEVENTF_KEYUP = 0x0002;

    /** The window the keyboard currently belongs to (for diagnostics). */
    public static IntPtr Foreground() {
        return GetForegroundWindow();
    }

    /** Is this window the one the keyboard currently belongs to? */
    public static bool IsForeground(IntPtr hwnd) {
        return hwnd != IntPtr.Zero && GetForegroundWindow() == hwnd;
    }

    /**
     * Bring a window to the front AND give it the keyboard.
     *
     * Windows refuses SetForegroundWindow from a process that is not already
     * foreground (the "user did not click here" rule), which is exactly the state
     * this app is in: its layered pet is a WS_EX_TOOLWINDOW, which is not an
     * activation source. Three documented-ish tricks are layered here because no
     * single one is reliable on Windows 11:
     *
     *   1. a synthetic ALT tap, which lifts the foreground lock for this process
     *   2. AttachThreadInput to the foreground and target input queues
     *   3. SwitchToThisWindow as the last resort
     *
     * The caller re-checks `IsForeground` and retries, so a partial success is
     * still recoverable.
     */
    public static bool ForceForeground(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return false;
        if (GetForegroundWindow() == hwnd) return true;

        keybd_event(VK_MENU, 0, 0, IntPtr.Zero);
        keybd_event(VK_MENU, 0, KEYEVENTF_KEYUP, IntPtr.Zero);

        IntPtr fg = GetForegroundWindow();
        uint ignore;
        uint self = GetCurrentThreadId();
        uint targetThread = GetWindowThreadProcessId(hwnd, out ignore);
        uint fgThread = fg == IntPtr.Zero ? 0 : GetWindowThreadProcessId(fg, out ignore);
        bool attachedFg = false;
        bool attachedTarget = false;
        try {
            if (fgThread != 0 && fgThread != self) attachedFg = AttachThreadInput(self, fgThread, true);
            if (targetThread != 0 && targetThread != self) attachedTarget = AttachThreadInput(self, targetThread, true);
            SetForegroundWindow(hwnd);
        } finally {
            if (attachedTarget) AttachThreadInput(self, targetThread, false);
            if (attachedFg) AttachThreadInput(self, fgThread, false);
        }
        if (GetForegroundWindow() != hwnd) SwitchToThisWindow(hwnd, true);
        return GetForegroundWindow() == hwnd;
    }

    private const int GWL_EXSTYLE = -20;
    private const int WS_EX_TOPMOST = 0x00000008;
    private const int WS_EX_LAYERED = 0x00080000;
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int WS_EX_NOACTIVATE = 0x08000000;
    private const int ULW_ALPHA = 2;
    private const byte AC_SRC_ALPHA = 1;

    public static void Prepare(IntPtr hwnd, bool noActivate) {
        int style = GetWindowLong(hwnd, GWL_EXSTYLE);
        style |= WS_EX_LAYERED | WS_EX_TOOLWINDOW;
        if (noActivate) style |= WS_EX_NOACTIVATE;
        SetWindowLong(hwnd, GWL_EXSTYLE, style);
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

    private static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_NOMOVE = 0x0002;
    private const uint SWP_NOACTIVATE = 0x0010;

    /**
     * Re-assert the topmost band.
     *
     * SetWindowLong(GWL_EXSTYLE) drops WS_EX_TOPMOST, so a WinForms form with
     * TopMost = true still ends up behind the next application that activates.
     * Calling SetWindowPos(HWND_TOPMOST) is what actually keeps the pet on top;
     * it is re-applied on a timer because other tools (fullscreen apps, UAC
     * prompts, some launchers) knock windows out of the band.
     */
    public static bool SetTopMost(IntPtr hwnd) {
        int style = GetWindowLong(hwnd, GWL_EXSTYLE);
        if ((style & WS_EX_TOPMOST) == 0) {
            SetWindowLong(hwnd, GWL_EXSTYLE, style | WS_EX_TOPMOST);
        }
        return SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

    public static bool IsTopMost(IntPtr hwnd) {
        return (GetWindowLong(hwnd, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0;
    }

    private static readonly IntPtr HWND_NOTOPMOST = new IntPtr(-2);

    /** Leave the topmost band without touching activation. */
    public static bool SetNotTopMost(IntPtr hwnd) {
        return SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

    /**
     * Re-insert a window at the top of the topmost band, activation untouched.
     *
     * This replaces the managed `Form.TopMost = false; Form.TopMost = true`
     * round trip the watchdog used to do. WinForms implements that setter with
     * SetWindowPos(...) WITHOUT SWP_NOACTIVATE, so every 2s the pet pulled
     * activation away from whatever the user was typing in - the question box
     * lost its caret, the IME lost its composition, and Chinese input died.
     * Both hops here carry SWP_NOACTIVATE, so the band is refreshed and the
     * keyboard stays exactly where the user left it.
     */
    public static bool ReTopMost(IntPtr hwnd) {
        int style = GetWindowLong(hwnd, GWL_EXSTYLE);
        if ((style & WS_EX_TOPMOST) == 0) SetWindowLong(hwnd, GWL_EXSTYLE, style | WS_EX_TOPMOST);
        SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        return SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

    public static void Apply(IntPtr hwnd, Bitmap bitmap) {
        IntPtr screenDc = GetDC(IntPtr.Zero);
        IntPtr memDc = CreateCompatibleDC(screenDc);
        IntPtr hBitmap = IntPtr.Zero;
        IntPtr oldBitmap = IntPtr.Zero;
        try {
            BITMAPINFOHEADER info = new BITMAPINFOHEADER();
            info.biSize = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
            info.biWidth = bitmap.Width;
            info.biHeight = -bitmap.Height;   // top-down
            info.biPlanes = 1;
            info.biBitCount = 32;
            info.biCompression = 0;
            IntPtr bits;
            hBitmap = CreateDIBSection(screenDc, ref info, 0, out bits, IntPtr.Zero, 0);
            if (hBitmap == IntPtr.Zero) throw new Exception("CreateDIBSection failed");

            BitmapData data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try {
                int rowBytes = bitmap.Width * 4;
                for (int y = 0; y < bitmap.Height; y++) {
                    IntPtr src = new IntPtr(data.Scan0.ToInt64() + (long)y * data.Stride);
                    IntPtr dst = new IntPtr(bits.ToInt64() + (long)y * rowBytes);
                    CopyMemory(dst, src, (uint)rowBytes);
                }
            } finally { bitmap.UnlockBits(data); }

            oldBitmap = SelectObject(memDc, hBitmap);
            SIZE size = new SIZE();
            size.CX = bitmap.Width;
            size.CY = bitmap.Height;
            POINT src0 = new POINT();
            BLENDFUNCTION blend = new BLENDFUNCTION();
            blend.BlendOp = 0;
            blend.BlendFlags = 0;
            blend.SourceConstantAlpha = 255;
            blend.AlphaFormat = AC_SRC_ALPHA;
            if (!UpdateLayeredWindow(hwnd, IntPtr.Zero, IntPtr.Zero, ref size, memDc, ref src0, 0, ref blend, ULW_ALPHA)) {
                throw new Exception("UpdateLayeredWindow failed: " + Marshal.GetLastWin32Error());
            }
        } finally {
            if (oldBitmap != IntPtr.Zero) SelectObject(memDc, oldBitmap);
            if (hBitmap != IntPtr.Zero) DeleteObject(hBitmap);
            DeleteDC(memDc);
            ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")]
    private static extern void CopyMemory(IntPtr dest, IntPtr source, uint length);
}
'@
Add-Type -TypeDefinition $layered -ReferencedAssemblies @('System.Drawing') -ErrorAction Stop

# --------------------------------------------- input-friendly WinForms subclasses
# Two behaviours a script cannot express on a stock control, and both of them are
# the difference between "the question box works" and "it eats my typing":
#
#   DshSoQuietForm - a form that never takes activation when shown. Every bubble
#       used to call Form.Show(), which activates the window; an approval bubble
#       arriving while the user typed a question therefore stole the caret, and
#       so did the once-per-second "翻译中… 3s" progress bubble.
#   DshSoPromptBox - a TextBox that knows when an IME is composing. While a
#       candidate window is open, Enter/Esc/Space belong to the IME; surfacing
#       them to the KeyDown handler submitted a half-typed question and killed
#       the composition, which is how "cannot type Chinese at all" presented.
$uiTypes = @'
using System;
using System.Windows.Forms;

public class DshSoQuietForm : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
}

public class DshSoPromptBox : TextBox {
    private const int WM_KILLFOCUS = 0x0006;
    private const int WM_IME_STARTCOMPOSITION = 0x0108;
    private const int WM_IME_ENDCOMPOSITION = 0x0109;
    private const int WM_IME_COMPOSITION = 0x010C;
    private bool composing;

    /** True while an IME candidate window owns the keystrokes. */
    public bool Composing { get { return composing; } }

    protected override void WndProc(ref Message m) {
        switch (m.Msg) {
            case WM_IME_STARTCOMPOSITION: composing = true; break;
            case WM_IME_ENDCOMPOSITION: composing = false; break;
            case WM_IME_COMPOSITION: if (m.LParam == IntPtr.Zero) composing = false; break;
            case WM_KILLFOCUS: composing = false; break;
        }
        base.WndProc(ref m);
    }

    protected override void OnKeyDown(KeyEventArgs e) {
        // A key the IME is still chewing on must never reach the script handler:
        // it would read Enter as "submit" and throw the composition away.
        if (composing) return;
        base.OnKeyDown(e);
    }

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData) {
        if (composing) return false;
        return base.ProcessCmdKey(ref msg, keyData);
    }

    protected override void OnLeave(EventArgs e) {
        composing = false;
        base.OnLeave(e);
    }
}
'@
$script:uiTypesOk = $false
try {
  Add-Type -TypeDefinition $uiTypes -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -ErrorAction Stop
  $script:uiTypesOk = $true
} catch {
  Write-Log ('ui subclasses unavailable, using plain WinForms: ' + $_.Exception.Message)
}

# A form that shows without taking activation (bubbles).
function New-QuietForm {
  if ($script:uiTypesOk) { return New-Object DshSoQuietForm }
  return New-Object System.Windows.Forms.Form
}

# The IME-aware question input.
function New-PromptBox {
  if ($script:uiTypesOk) { return New-Object DshSoPromptBox }
  return New-Object System.Windows.Forms.TextBox
}

# ------------------------------------------------------------------- palette
$colTeal      = [System.Drawing.Color]::FromArgb(255, 32, 122, 128)
$colInk       = [System.Drawing.Color]::FromArgb(255, 18, 40, 46)
$colCard      = [System.Drawing.Color]::FromArgb(255, 250, 252, 253)
$colCardEdge  = [System.Drawing.Color]::FromArgb(255, 206, 222, 226)
$colAlert     = [System.Drawing.Color]::FromArgb(255, 226, 84, 84)
$colMutedText = [System.Drawing.Color]::FromArgb(255, 92, 112, 118)

$uiFont      = New-Object System.Drawing.Font 'Microsoft YaHei UI', 9.5
$uiFontSmall = New-Object System.Drawing.Font 'Microsoft YaHei UI', 8.5
$uiFontTitle = New-Object System.Drawing.Font 'Microsoft YaHei UI', 10.5, ([System.Drawing.FontStyle]::Bold)
$uiFontMono  = New-Object System.Drawing.Font 'Consolas', 9

# ============================================================== pet window
$petSize = [int]$PetSize
if ($petSize -lt 48) { $petSize = 48 }
if ($petSize -gt 320) { $petSize = 320 }

$script:petImagePath = $Sprite
$script:petImage = $null
$script:quitting = $false
Send-Event 'boot' @{ pid = $PID; sprite = $Sprite; bound = (($MyInvocation.BoundParameters.Keys | Sort-Object) -join ','); exePath = ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) }
try {
  $spriteExists = $false
  if ($Sprite -ne '') { $spriteExists = Test-Path -LiteralPath $Sprite }
  Write-Log ('sprite arg: [' + $Sprite + '] exists=' + $spriteExists)
  if ($spriteExists) { $script:petImage = [System.Drawing.Image]::FromFile($Sprite) }
  else { Send-Error ('sprite missing: [' + $Sprite + ']') }
} catch {
  Send-Error ('sprite load failed: ' + $_.Exception.Message)
}

$script:petState = 'idle'          # idle | busy | alert
$script:alertPhase = 0
$script:dragging = $false
$script:pressPoint = $null
$script:windowAtPress = $null
$script:clickPending = $null
$script:doubleClickAt = $null

$petForm = New-Object System.Windows.Forms.Form
$petForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$petForm.ShowInTaskbar = $false
$petForm.TopMost = $true
$petForm.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
# Clamp the start position: a saved position from a previous (smaller) size, or a
# display change, can leave the pet hanging off the edge. $virtual is the real
# physical desktop, so this is the one place that knows the truth.
$startX = [Math]::Max($virtual.Left, [Math]::Min($X, $virtual.Right - $petSize))
$startY = [Math]::Max($virtual.Top, [Math]::Min($Y, $virtual.Bottom - $petSize))
if ($startX -ne $X -or $startY -ne $Y) {
  Write-Log ("start position clamped: {0},{1} -> {2},{3}" -f $X, $Y, $startX, $startY)
}
$petForm.Location = New-Object System.Drawing.Point $startX, $startY
$petForm.Size = New-Object System.Drawing.Size $petSize, $petSize
$petForm.BackColor = [System.Drawing.Color]::FromArgb(255, 1, 2, 3)
$petForm.Text = 'dsh-search-out'
$petForm.Add_Shown({
  # WS_EX_NOACTIVATE: the pet only ever needs mouse input, and a window that can be
  # activated will happily take the foreground away from the question box (the pet
  # repaints on a timer, and every repaint bumped it back over the prompt). With
  # this style the pet can never become the foreground window, while clicks and
  # drags still arrive normally.
  try { [DshSoLayer]::Prepare($petForm.Handle, $true) } catch { Send-Error ('layer prepare failed: ' + $_.Exception.Message) }
})
$petForm.Add_FormClosing({
  param($sender, $e)
  if (-not $script:quitting) { Send-Event 'closed' $null }
})

# -- rendering: compose the sprite plus a state badge into one alpha bitmap
function New-PetBitmap {
  $bmp = New-Object System.Drawing.Bitmap $petSize, $petSize, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
  $g.Clear([System.Drawing.Color]::Transparent)
  if ($null -ne $script:petImage) {
    $g.DrawImage($script:petImage, 0, 0, $petSize, $petSize)
  }
  if ($script:petState -eq 'alert' -and ($script:alertPhase % 2) -eq 0) {
    $d = [int]($petSize * 0.30)
    $bx = $petSize - $d - 2
    $by = 2
    $shadow = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(60, 0, 0, 0))
    $g.FillEllipse($shadow, $bx, $by + 2, $d, $d)
    $shadow.Dispose()
    $badge = New-Object System.Drawing.SolidBrush $colAlert
    $g.FillEllipse($badge, $bx, $by, $d, $d)
    $badge.Dispose()
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), ([float]([Math]::Max(1.5, $petSize * 0.018)))
    $g.DrawEllipse($pen, $bx, $by, $d, $d)
    $pen.Dispose()
    $f = New-Object System.Drawing.Font 'Segoe UI', ([float]($d * 0.62)), ([System.Drawing.FontStyle]::Bold)
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Alignment = [System.Drawing.StringAlignment]::Center
    $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
    $g.DrawString('!', $f, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF $bx, $by, $d, $d), $fmt)
    $f.Dispose()
    $fmt.Dispose()
  }
  $g.Dispose()
  return $bmp
}

# Push a form back into the topmost band.
#
# UpdateLayeredWindow drops a layered window out of the band, and other apps
# (fullscreen games, UAC prompts, launchers) push the rest down, so the watchdog
# re-asserts on a timer. Every hop goes through SetWindowPos with
# SWP_NOACTIVATE: a band refresh must never move the keyboard.
function Assert-TopMost($form, [switch]$Toggle) {
  if ($null -eq $form -or -not $form.IsHandleCreated) { return }
  try {
    if ($Toggle) {
      # Native round trip with SWP_NOACTIVATE on both hops. The previous version
      # wrote the managed `TopMost` property, whose setter calls SetWindowPos
      # without SWP_NOACTIVATE - that is the single change that made typing in
      # the question box impossible (see DshSoLayer.ReTopMost).
      [DshSoLayer]::ReTopMost($form.Handle) | Out-Null
      return
    }
    if (-not $form.TopMost) { $form.TopMost = $true }
    [DshSoLayer]::SetTopMost($form.Handle) | Out-Null
  } catch { }
}

# `Show()` + `Activate()` is not enough for a window that must receive typing:
# this process owns a WS_EX_TOOLWINDOW pet that Windows does not treat as an
# activation source, so SetForegroundWindow from a background process is refused
# silently and the keys keep going to whatever had the focus. ForceForeground
# attaches to the input queues to make the call legal.
function Focus-Interactive($form) {
  if ($null -eq $form -or -not $form.IsHandleCreated) { return }
  try { [DshSoLayer]::ForceForeground($form.Handle) | Out-Null } catch { }
  try { $form.Activate() } catch { }
}

# ------------------------------------------------------- question box focus
# Three separate operations, because they have three very different costs:
#
#   Focus-PromptBox  - caret only, injects nothing, safe to run forever
#   Test-PromptFocus - "do we own the keyboard right now?", repairs the caret
#   Focus-Prompt     - claims the foreground; injects a synthetic ALT tap, so it
#                      may only run while the user is definitely not typing
#
# The old code had one function that always did all three on a 250ms timer. The
# ALT tap landed inside the focused control every retry, which aborts a running
# IME composition and leaves WinForms in alt-key mode - that is the second half
# of "cannot type Chinese", the first half being the topmost toggle.
function Focus-PromptBox {
  if ($null -eq $script:promptBox) { return $false }
  try { if ($script:promptBox.Focused) { return $true } } catch { }
  # Never move the caret while an IME composition is open: Focus() cancels it and
  # a cancelled composition is a sentence the user typed for nothing. On a plain
  # TextBox (subclass unavailable) `.Composing` reads as $null, which is falsy.
  try { if ($script:promptBox.Composing) { return $false } } catch { }
  # The user may have tabbed or clicked to one of the buttons on purpose; do not
  # yank the caret back out of it. ActiveControl is the box (or null) in every
  # case where the caret was lost to activation churn from outside this window.
  try {
    if ($null -ne $script:promptForm) {
      $active = $script:promptForm.ActiveControl
      if ($null -ne $active -and $active -ne $script:promptBox) { return $false }
    }
  } catch { }
  try { $script:promptBox.Focus() | Out-Null } catch { }
  # Caret to the end. `SelectAll()` here would re-select whatever the user has
  # already typed every time the keeper retries, and the next keystroke then
  # replaces the whole line - that is how "abc" turned into "bc".
  try { $script:promptBox.Select([Math]::Max(0, $script:promptBox.TextLength), 0) } catch { }
  try { return [bool]$script:promptBox.Focused } catch { return $false }
}

# Is the prompt the foreground window, and does its box hold the caret?
function Test-PromptFocus {
  if ($null -eq $script:promptForm -or -not $script:promptForm.IsHandleCreated) { return $false }
  $fg = $false
  try { $fg = [DshSoLayer]::IsForeground($script:promptForm.Handle) } catch { }
  if (-not $fg) { return $false }
  return (Focus-PromptBox)
}

function Focus-Prompt {
  if ($null -eq $script:promptForm) { return $false }
  $fg = $false
  try { $fg = [DshSoLayer]::IsForeground($script:promptForm.Handle) } catch { }
  if (-not $fg) {
    try { $fg = [DshSoLayer]::ForceForeground($script:promptForm.Handle) } catch { }
    try { $script:promptForm.Activate() } catch { }
  }
  $box = Focus-PromptBox
  $who = ''
  try { $who = [string][DshSoLayer]::Foreground() } catch { }
  Write-Log ('focus prompt: fg=' + $who + ' me=' + [string]$script:promptForm.Handle + ' foreground=' + $fg + ' box=' + $box)
  return ($fg -and $box)
}

function Stop-PromptFocusKeeper([string]$why) {
  if ($null -ne $script:promptFocusTimer) {
    try { $script:promptFocusTimer.Stop() } catch { }
    try { $script:promptFocusTimer.Dispose() } catch { }
    $script:promptFocusTimer = $null
  }
  Write-Log ('focus prompt: keeper stopped (' + $why + ') after ' + [string]$script:promptFocusTries + ' ticks')
}

function Update-Pet {
  try {
    $bmp = New-PetBitmap
    [DshSoLayer]::Apply($petForm.Handle, $bmp)
    $bmp.Dispose()
    # UpdateLayeredWindow re-creates the window surface and drops it out of the
    # topmost band, so re-assert right after every paint. While the question box
    # is open the pet skips the Z-order round trip entirely: even a NOACTIVATE
    # hop moves the pet across the prompt for no benefit, and the caret in that
    # box is the one thing this shell must not disturb.
    if ($null -ne $script:promptForm) { Assert-TopMost $petForm } else { Assert-TopMost $petForm -Toggle }
  } catch { Write-Log ('pet paint failed: ' + $_.Exception.Message) }
}

# ============================================================== bubble window
$script:bubbleForm = $null
$script:bubbleLabel = $null
$script:bubbleSig = $null
$script:bubbleTimer = New-Object System.Windows.Forms.Timer
$script:bubbleTimer.Interval = 4500
$script:bubbleTimer.Add_Tick({ Hide-Bubble })

function Get-RoundedRegion([int]$w, [int]$h, [int]$r) {
  $path = New-Object System.Drawing.Drawing2D.GraphicsPath
  $d = $r * 2
  $path.AddArc(0, 0, $d, $d, 180, 90)
  $path.AddArc($w - $d - 1, 0, $d, $d, 270, 90)
  $path.AddArc($w - $d - 1, $h - $d - 1, $d, $d, 0, 90)
  $path.AddArc(0, $h - $d - 1, $d, $d, 90, 90)
  $path.CloseFigure()
  $region = New-Object System.Drawing.Region $path
  $path.Dispose()
  return $region
}

function Ensure-Bubble {
  if ($null -ne $script:bubbleForm) { return }
  # A bubble is a status light, not a dialog: it must never take the keyboard.
  # Form.Show() activates a plain form, so an approval alert arriving while the
  # user typed a question used to steal the caret mid-sentence.
  $form = New-QuietForm
  $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
  $form.ShowInTaskbar = $false
  $form.TopMost = $true
  $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $form.BackColor = $colCard
  $form.Text = 'dsh-search-out bubble'
  $form.Padding = New-Object System.Windows.Forms.Padding 0

  $label = New-Object System.Windows.Forms.Label
  $label.AutoSize = $false
  $label.BackColor = [System.Drawing.Color]::Transparent
  $label.ForeColor = $colInk
  $label.Font = $uiFont
  $label.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
  $form.Controls.Add($label)

  $form.Add_MouseClick({ Handle-BubbleClick })
  $label.Add_MouseClick({ Handle-BubbleClick })

  $script:bubbleForm = $form
  $script:bubbleLabel = $label
}

function Measure-BubbleText([string]$text, [int]$maxWidth) {
  $tmp = New-Object System.Drawing.Bitmap 8, 8
  $g = [System.Drawing.Graphics]::FromImage($tmp)
  $size = $g.MeasureString($text, $uiFont, $maxWidth)
  $g.Dispose()
  $tmp.Dispose()
  return $size
}

function Show-Bubble {
  param([string]$text, [string]$tone = 'info', [int]$timeoutMs = 0)
  Ensure-Bubble
  $maxTextWidth = 300
  $size = Measure-BubbleText $text $maxTextWidth
  $padX = 14
  $padY = 10
  $w = [int][Math]::Ceiling($size.Width) + $padX * 2
  $h = [int][Math]::Ceiling($size.Height) + $padY * 2
  if ($w -lt 120) { $w = 120 }
  if ($w -gt ($maxTextWidth + $padX * 2)) { $w = $maxTextWidth + $padX * 2 }
  if ($h -lt 40) { $h = 40 }

  $script:bubbleForm.Size = New-Object System.Drawing.Size $w, $h
  $script:bubbleForm.Region = Get-RoundedRegion $w $h 12
  $script:bubbleLabel.Bounds = New-Object System.Drawing.Rectangle $padX, $padY, ($w - $padX * 2), ($h - $padY * 2)
  $script:bubbleLabel.Text = $text
  if ($tone -eq 'alert') { $script:bubbleForm.BackColor = [System.Drawing.Color]::FromArgb(255, 255, 244, 240) }
  elseif ($tone -eq 'busy') { $script:bubbleForm.BackColor = [System.Drawing.Color]::FromArgb(255, 240, 250, 250) }
  else { $script:bubbleForm.BackColor = $colCard }
  $script:bubbleLabel.ForeColor = $(if ($tone -eq 'alert') { [System.Drawing.Color]::FromArgb(255, 150, 40, 30) } else { $colInk })

  $px = $petForm.Left
  $py = $petForm.Top
  $bx = $px - [int](($w - $petSize) / 2)
  $by = $py - $h - 6
  if ($by -lt $virtual.Top + 4) { $by = $py + $petSize + 6 }
  if ($bx -lt $virtual.Left + 4) { $bx = $virtual.Left + 4 }
  if (($bx + $w) -gt ($virtual.Right - 4)) { $bx = $virtual.Right - $w - 4 }
  if (($by + $h) -gt ($virtual.Bottom - 4)) { $by = $virtual.Bottom - $h - 4 }
  $script:bubbleForm.Location = New-Object System.Drawing.Point $bx, $by
  $script:bubbleForm.Show()
  # BringToFront() is SetWindowPos(HWND_TOP) without SWP_NOACTIVATE, i.e. another
  # way to steal the caret. The native helper re-orders the band and stays quiet.
  try {
    if ($script:bubbleForm.IsHandleCreated) { [DshSoLayer]::SetTopMost($script:bubbleForm.Handle) | Out-Null }
  } catch { }

  # The progress bubble is re-shown once a second with only the seconds changed.
  # Every show used to write two identical `window` events to the host channel,
  # which the host re-read from byte zero every 70ms - report geometry only when
  # it actually moves.
  $sig = ('{0},{1},{2},{3},{4}' -f $bx, $by, $w, $h, $tone)
  if ($sig -ne $script:bubbleSig) {
    $script:bubbleSig = $sig
    Send-Event 'window' @{ kind = 'bubble'; x = $bx; y = $by; w = $w; h = $h; tone = $tone }
  }

  $script:bubbleTimer.Stop()
  if ($timeoutMs -gt 0) {
    $script:bubbleTimer.Interval = $timeoutMs
    $script:bubbleTimer.Start()
  }
}

function Hide-Bubble {
  $script:bubbleTimer.Stop()
  # forget the geometry signature: the next bubble must be reported again even
  # when it lands on exactly the same pixels
  $script:bubbleSig = $null
  if ($null -ne $script:bubbleForm) { $script:bubbleForm.Hide() }
}

$script:bubbleClickHandler = $null
function Handle-BubbleClick {
  if ($null -ne $script:bubbleClickHandler) { & $script:bubbleClickHandler }
}

# ============================================================ result window
$script:resultForm = $null
$script:resultText = $null

function Close-Result {
  $script:resultText = $null
  if ($null -ne $script:resultForm) {
    $form = $script:resultForm
    $script:resultForm = $null
    try { $form.Close() } catch { }
  }
}

function Show-Result {
  param([string]$title, [string]$text, [string]$meta = '')
  Close-Result
  $w = 420
  $form = New-Object System.Windows.Forms.Form
  $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
  $form.ShowInTaskbar = $false
  $form.TopMost = $true
  $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $form.BackColor = $colCard
  $form.Text = 'dsh-search-out result'
  $form.Size = New-Object System.Drawing.Size $w, 260

  $header = New-Object System.Windows.Forms.Panel
  $header.Dock = [System.Windows.Forms.DockStyle]::Top
  $header.Height = 34
  $header.BackColor = [System.Drawing.Color]::FromArgb(255, 236, 247, 247)
  $form.Controls.Add($header)

  $titleLabel = New-Object System.Windows.Forms.Label
  $titleLabel.Text = $title
  $titleLabel.Font = $uiFontTitle
  $titleLabel.ForeColor = $colTeal
  $titleLabel.AutoSize = $false
  $titleLabel.Bounds = New-Object System.Drawing.Rectangle 12, 0, ($w - 116), 34
  $titleLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
  $titleLabel.BackColor = [System.Drawing.Color]::Transparent
  $header.Controls.Add($titleLabel)

  # One click to take the answer away. The window is shown without activation on
  # purpose (it must never pull the keyboard out of whatever the user was doing),
  # which also means Ctrl+C needs a click first - so provide the button.
  $copyBtn = New-Object System.Windows.Forms.Button
  $copyBtn.Text = '复制'
  $copyBtn.Font = $uiFontSmall
  $copyBtn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
  $copyBtn.FlatAppearance.BorderSize = 0
  $copyBtn.ForeColor = $colMutedText
  $copyBtn.BackColor = [System.Drawing.Color]::Transparent
  $copyBtn.Bounds = New-Object System.Drawing.Rectangle ($w - 96), 4, 52, 26
  $copyBtn.Cursor = [System.Windows.Forms.Cursors]::Hand
  $copyBtn.Add_Click({
    param($sender, $e)
    try {
      if ($null -ne $script:resultText -and $script:resultText -ne '') {
        [System.Windows.Forms.Clipboard]::SetText($script:resultText)
        $sender.Text = '已复制'
      }
    } catch { Write-Log ('copy failed: ' + $_.Exception.Message) }
  })
  $header.Controls.Add($copyBtn)

  $closeBtn = New-Object System.Windows.Forms.Button
  $closeBtn.Text = 'X'
  $closeBtn.Font = $uiFontSmall
  $closeBtn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
  $closeBtn.FlatAppearance.BorderSize = 0
  $closeBtn.ForeColor = $colMutedText
  $closeBtn.BackColor = [System.Drawing.Color]::Transparent
  $closeBtn.Bounds = New-Object System.Drawing.Rectangle ($w - 36), 4, 28, 26
  $closeBtn.Cursor = [System.Windows.Forms.Cursors]::Hand
  $closeBtn.Add_Click({ Close-Result })
  $header.Controls.Add($closeBtn)

  $box = New-Object System.Windows.Forms.TextBox
  $box.Multiline = $true
  $box.ReadOnly = $true
  $box.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
  $box.BorderStyle = [System.Windows.Forms.BorderStyle]::None
  $box.BackColor = $colCard
  $box.ForeColor = $colInk
  $box.Font = $uiFont
  $box.Text = $text
  $footerH = 0
  if ($meta -ne '') {
    $footerH = 24
    $metaLabel = New-Object System.Windows.Forms.Label
    $metaLabel.Text = $meta
    $metaLabel.Font = $uiFontSmall
    $metaLabel.ForeColor = $colMutedText
    $metaLabel.Dock = [System.Windows.Forms.DockStyle]::Bottom
    $metaLabel.Height = $footerH
    $metaLabel.Padding = New-Object System.Windows.Forms.Padding 12, 0, 0, 0
    $metaLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $form.Controls.Add($metaLabel)
  }
  $box.Dock = [System.Windows.Forms.DockStyle]::Fill
  $box.Margin = New-Object System.Windows.Forms.Padding 0
  $box.Padding = New-Object System.Windows.Forms.Padding 0
  $form.Controls.Add($box)
  # padding via a wrapper panel keeps text away from the frame
  $wrapper = New-Object System.Windows.Forms.Panel
  $wrapper.Dock = [System.Windows.Forms.DockStyle]::Fill
  $wrapper.Padding = New-Object System.Windows.Forms.Padding 12, 8, 12, 8
  $wrapper.BackColor = $colCard
  $form.Controls.Add($wrapper)
  $wrapper.Controls.Add($box)

  # drag by header
  $script:resultDrag = $null
  $header.Add_MouseDown({
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
      $ax = 0
      $ay = 0
      if ($null -ne $script:resultForm) { $ax = $script:resultForm.Left; $ay = $script:resultForm.Top }
      $script:resultDrag = @{ px = $e.X; py = $e.Y; wx = $ax; wy = $ay }
    }
  })
  $titleLabel.Add_MouseDown({
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
      $ax = 0
      $ay = 0
      if ($null -ne $script:resultForm) { $ax = $script:resultForm.Left; $ay = $script:resultForm.Top }
      $script:resultDrag = @{ px = $e.X; py = $e.Y; wx = $ax; wy = $ay }
    }
  })
  $header.Add_MouseMove({
    param($sender, $e)
    if ($null -ne $script:resultDrag) {
      if ($null -ne $script:resultForm) { $script:resultForm.Location = New-Object System.Drawing.Point ($script:resultDrag.wx + ($e.X - $script:resultDrag.px)), ($script:resultDrag.wy + ($e.Y - $script:resultDrag.py)) }
    }
  })
  $header.Add_MouseUp({ $script:resultDrag = $null })
  $titleLabel.Add_MouseMove({
    param($sender, $e)
    if ($null -ne $script:resultDrag) {
      if ($null -ne $script:resultForm) { $script:resultForm.Location = New-Object System.Drawing.Point ($script:resultDrag.wx + ($e.X - $script:resultDrag.px)), ($script:resultDrag.wy + ($e.Y - $script:resultDrag.py)) }
    }
  })
  $titleLabel.Add_MouseUp({ $script:resultDrag = $null })

  # ESC closes
  $form.KeyPreview = $true
  $form.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { Close-Result }
  })
  $form.Add_FormClosed({ Send-Event 'result-close' $null })
  $script:resultText = $text

  # Grow to fit the text, keep on screen.
  #
  # Counting newlines only measured a translation that already had line breaks;
  # a long single-line answer was squeezed into the 96px minimum and most of it
  # was only reachable through the scrollbar - which reads exactly like "the
  # result window came back empty". Measure the wrapped height instead.
  $textHeight = 96
  try {
    $measured = [int][Math]::Ceiling((Measure-BubbleText $text ($w - 44)).Height)
    $textHeight = [Math]::Max(96, [Math]::Min(460, $measured + 20))
  } catch {
    $lines = ($text -split "`n").Count
    $textHeight = [Math]::Min(420, [Math]::Max(96, $lines * 20 + 16))
  }
  $height = 34 + $textHeight + $footerH + 16
  $maxHeight = $virtual.Height - 24
  if ($height -gt $maxHeight) { $height = [Math]::Max(120, $maxHeight) }
  $form.Height = $height
  $rx = $petForm.Left + $petSize + 10
  $ry = $petForm.Top
  if (($rx + $w) -gt ($virtual.Right - 8)) { $rx = [Math]::Max($virtual.Left + 8, $petForm.Left - $w - 10) }
  # Left clamp too, matching the question box: the pet can be dragged partly off
  # the left edge, and a result card anchored to it would then open off-screen -
  # a flow that produced an answer but showed nothing.
  if ($rx -lt ($virtual.Left + 8)) { $rx = $virtual.Left + 8 }
  if (($ry + $height) -gt ($virtual.Bottom - 8)) { $ry = $virtual.Bottom - $height - 8 }
  if ($ry -lt $virtual.Top + 8) { $ry = $virtual.Top + 8 }
  $form.Location = New-Object System.Drawing.Point $rx, $ry
  $form.Show()
  # SetTopMost, not BringToFront(): BringToFront is SetWindowPos(HWND_TOP) without
  # SWP_NOACTIVATE and would take the keyboard from whatever the user was typing.
  try { if ($form.IsHandleCreated) { [DshSoLayer]::SetTopMost($form.Handle) | Out-Null } } catch { }
  $script:resultForm = $form
  Send-Event 'window' @{ kind = 'result'; x = $rx; y = $ry; w = $w; h = $height }
}

# ============================================================ prompt dialog
# Small framed input used by the "ask" (visual question) branch: the user types
# a question about the captured region, then the host sends image+question.
#
# Every path that can move the keyboard is deliberately absent here: no managed
# `TopMost` write, no `BringToFront()`, no unconditional `Focus()`, and no
# synthetic ALT tap once the window owns the foreground. Three separate defects
# used to make this box unusable:
#
#   1. the 2s topmost watchdog toggled the pet's band through the managed
#      TopMost setter, i.e. SetWindowPos without SWP_NOACTIVATE, and pulled the
#      caret out of this box every two seconds -> "type two letters, then
#      nothing happens";
#   2. the focus keeper answered that by re-running ForceForeground every 250ms
#      for six seconds, and ForceForeground injects an ALT key -> WinForms went
#      into alt-key mode and an IME composition never survived -> "cannot type
#      Chinese";
#   3. Enter was read as submit even while an IME candidate window was open, so
#      picking a candidate threw the half-composed question away.
#
# The seq travels in the form's Tag: a window must report against the request
# that opened it, never against whatever `$script:` variable happens to be
# current when the close notification finally fires.
$script:promptForm = $null
$script:promptBox = $null
$script:promptSeq = 0
$script:promptTyping = $false
$script:promptFocusTimer = $null
$script:promptFocusTries = 0
$script:promptFocusOk = 0

function Close-Prompt {
  Stop-PromptFocusKeeper 'prompt closed'
  $script:promptCounter = $null
  $script:promptTyping = $false
  if ($null -ne $script:promptForm) {
    $form = $script:promptForm
    $script:promptForm = $null
    $script:promptBox = $null
    try { $form.Close() } catch { }
  }
}

# Read the input box and report it. Safe to call from any event handler.
# Order matters: emit the result BEFORE closing. Otherwise the dialog-close
# notification reaches the host first and a submitted question looks like a
# cancel, so the flow silently stops.
function Submit-Prompt {
  if ($null -eq $script:promptForm) { return }
  $answer = ''
  if ($null -ne $script:promptBox) { $answer = [string]$script:promptBox.Text }
  $tag = $script:promptForm.Tag
  $seq = 0
  if ($null -ne $tag) { $seq = [int]$tag.Seq; $tag.Settled = $true }
  Write-Log ('prompt submit: seq=' + $seq + ' chars=' + $answer.Trim().Length)
  Send-Event 'prompt-result' @{ seq = $seq; text = $answer.Trim() }
  Close-Prompt
}

function Cancel-Prompt {
  if ($null -eq $script:promptForm) { return }
  $tag = $script:promptForm.Tag
  $seq = 0
  if ($null -ne $tag) { $seq = [int]$tag.Seq; $tag.Settled = $true }
  # Settled BEFORE the close: the host used to receive `prompt-close` and
  # `prompt-cancel` for one click, resolve on the first one and then burn 600ms
  # waiting for a late result that could not exist.
  Write-Log ('prompt cancel: seq=' + $seq)
  Send-Event 'prompt-cancel' @{ seq = $seq }
  Close-Prompt
}

function Show-Prompt {
  param(
    [string]$title = '对选中区域提问',
    [string]$placeholder = '例如：这张图里的报错是什么意思？',
    [string]$value = '',
    [int]$seq = 0
  )
  # Replacing an open question box is the host's decision, not a cancel: mark
  # the old window settled so its FormClosed stays quiet. Without this the new
  # request was answered by the old window's close event and the question was
  # dropped before the user could type it.
  if ($null -ne $script:promptForm) {
    try { $script:promptForm.Tag.Settled = $true } catch { }
  }
  Close-Prompt

  $w = 480
  $h = 192
  $form = New-Object System.Windows.Forms.Form
  $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
  $form.ShowInTaskbar = $false
  $form.TopMost = $true
  $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $form.BackColor = $colCard
  $form.Text = 'dsh-search-out prompt'
  $form.Size = New-Object System.Drawing.Size $w, $h
  $form.Tag = @{ Seq = $seq; Settled = $false }

  $header = New-Object System.Windows.Forms.Panel
  $header.Dock = [System.Windows.Forms.DockStyle]::Top
  $header.Height = 30
  $header.BackColor = [System.Drawing.Color]::FromArgb(255, 236, 247, 247)
  $form.Controls.Add($header)

  $label = New-Object System.Windows.Forms.Label
  $label.Text = $title
  $label.Font = $uiFontTitle
  $label.ForeColor = $colTeal
  $label.Bounds = New-Object System.Drawing.Rectangle 12, 0, ($w - 48), 30
  $label.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
  $label.BackColor = [System.Drawing.Color]::Transparent
  $header.Controls.Add($label)

  # IME-aware subclass: while a candidate window is open, Enter/Esc belong to the
  # IME and never reach the handlers below.
  $box = New-PromptBox
  $box.Multiline = $true
  $box.AcceptsReturn = $true
  $box.AcceptsTab = $false
  $box.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
  $box.Font = $uiFont
  $box.Text = $value
  $box.Bounds = New-Object System.Drawing.Rectangle 12, 38, ($w - 24), 76
  $form.Controls.Add($box)

  $hint = New-Object System.Windows.Forms.Label
  $hint.Text = $placeholder
  $hint.Font = $uiFontSmall
  $hint.ForeColor = $colMutedText
  $hint.Bounds = New-Object System.Drawing.Rectangle 12, 120, ($w - 176), 18
  $hint.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
  $form.Controls.Add($hint)

  $counter = New-Object System.Windows.Forms.Label
  $counter.Text = 'Enter 提问 · Shift+Enter 换行'
  $counter.Font = $uiFontSmall
  $counter.ForeColor = $colMutedText
  $counter.Bounds = New-Object System.Drawing.Rectangle ($w - 164), 120, 152, 18
  $counter.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
  $form.Controls.Add($counter)
  # script scope, not local: an event handler runs long after Show-Prompt
  # returned, when the local is already gone
  $script:promptCounter = $counter

  $ok = New-Object System.Windows.Forms.Button
  $ok.Text = '提问 (Enter)'
  $ok.Font = $uiFontSmall
  $ok.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
  $ok.FlatAppearance.BorderColor = $colTeal
  $ok.BackColor = [System.Drawing.Color]::FromArgb(255, 236, 247, 247)
  $ok.ForeColor = $colTeal
  $ok.Bounds = New-Object System.Drawing.Rectangle ($w - 224), 150, 104, 30
  $ok.Cursor = [System.Windows.Forms.Cursors]::Hand
  $form.Controls.Add($ok)

  $cancel = New-Object System.Windows.Forms.Button
  $cancel.Text = '取消 (Esc)'
  $cancel.Font = $uiFontSmall
  $cancel.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
  $cancel.FlatAppearance.BorderColor = $colCardEdge
  $cancel.BackColor = $colCard
  $cancel.ForeColor = $colMutedText
  $cancel.Bounds = New-Object System.Drawing.Rectangle ($w - 114), 150, 102, 30
  $cancel.Cursor = [System.Windows.Forms.Cursors]::Hand
  $form.Controls.Add($cancel)

  $script:promptForm = $form
  $script:promptBox = $box
  $script:promptTyping = ($value -ne '')

  # The submit action must be a $script: function, not a local scriptblock: an
  # event handler runs after Show-Prompt returned, when the local is already null
  # (`& $null` throws "You cannot call a method on a null-valued expression").
  $ok.Add_Click({ Submit-Prompt })
  $cancel.Add_Click({ Cancel-Prompt })

  # No KeyPreview and no Accept/CancelButton on purpose: both route the key
  # through ProcessDialogKey, which fires BEFORE the box can see it and would
  # therefore bypass the IME guard in DshSoPromptBox.
  $box.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
      if ($e.Shift) { return }   # Shift+Enter keeps the newline
      $e.Handled = $true
      $e.SuppressKeyPress = $true
      Submit-Prompt
      return
    }
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
      $e.Handled = $true
      $e.SuppressKeyPress = $true
      Cancel-Prompt
    }
  })
  $box.Add_TextChanged({
    # First character typed: from here on the keyboard belongs to the user, so
    # the keeper stops re-claiming the foreground (and stops injecting ALT).
    $script:promptTyping = $true
    if ($null -ne $script:promptCounter -and $null -ne $script:promptBox) {
      try { $script:promptCounter.Text = ([string]$script:promptBox.TextLength + ' 字 · Enter 提问') } catch { }
    }
  })
  $form.Add_KeyDown({
    param($sender, $e)
    # Only reached when the form itself holds the focus (no KeyPreview), so this
    # cannot interfere with typing or with an IME composition.
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { $e.Handled = $true; Cancel-Prompt }
  })
  $form.Add_FormClosed({
    param($sender, $e)
    $tag = $null
    try { $tag = $sender.Tag } catch { }
    if ($null -eq $tag) { return }
    if ($tag.Settled) { return }
    $tag.Settled = $true
    Send-Event 'prompt-close' @{ seq = [int]$tag.Seq }
  })

  $px = $petForm.Left + [int]($petSize / 2) - [int]($w / 2)
  $py = $petForm.Top - $h - 8
  if ($py -lt $virtual.Top + 8) { $py = $petForm.Top + $petSize + 8 }
  if ($px -lt $virtual.Left + 8) { $px = $virtual.Left + 8 }
  if (($px + $w) -gt ($virtual.Right - 8)) { $px = $virtual.Right - $w - 8 }
  if (($py + $h) -gt ($virtual.Bottom - 8)) { $py = $virtual.Bottom - $h - 8 }
  $form.Location = New-Object System.Drawing.Point $px, $py
  $form.Show()
  # SetTopMost, not BringToFront: same Z-order result, no activation churn.
  try { if ($form.IsHandleCreated) { [DshSoLayer]::SetTopMost($form.Handle) | Out-Null } } catch { }
  Focus-Prompt | Out-Null

  # Caret keeper. Two very different jobs, kept apart on purpose:
  #   - while the window is not foreground and the user has not typed yet, it may
  #     re-claim the foreground (that is the only path that injects an ALT tap),
  #     and it gives up after ~8s instead of fighting the user forever;
  #   - once the window is foreground it only repairs the caret, which injects
  #     nothing, skips a running IME composition and skips a button the user
  #     focused on purpose. That half is cheap enough to run for the whole
  #     lifetime of the dialog, which is what makes the box stay usable.
  $script:promptFocusTries = 0
  $script:promptFocusOk = 0
  $script:promptFocusTimer = New-Object System.Windows.Forms.Timer
  $script:promptFocusTimer.Interval = 200
  $script:promptFocusTimer.Add_Tick({
    if ($null -eq $script:promptForm) { Stop-PromptFocusKeeper 'closed'; return }
    $script:promptFocusTries = $script:promptFocusTries + 1
    $fg = $false
    try { $fg = [DshSoLayer]::IsForeground($script:promptForm.Handle) } catch { }
    if (-not $fg) {
      $script:promptFocusOk = 0
      if ($script:promptTyping) { return }
      if ($script:promptFocusTries -le 40) {
        # every 4th tick (800ms) is plenty; each attempt costs one ALT tap
        if ((($script:promptFocusTries - 1) % 4) -eq 0) { Focus-Prompt | Out-Null }
      } elseif (($script:promptFocusTries % 50) -eq 0) {
        Write-Log ('focus prompt: still not foreground at tick ' + $script:promptFocusTries + ', waiting for a click')
      }
      return
    }
    if (Focus-PromptBox) {
      $script:promptFocusOk = $script:promptFocusOk + 1
      if ($script:promptFocusOk -eq 4) { Write-Log 'focus prompt: held' }
      return
    }
    $script:promptFocusOk = 0
  })
  $script:promptFocusTimer.Start()
  Send-Event 'window' @{ kind = 'prompt'; x = $px; y = $py; w = $w; h = $h; seq = $seq }
}

# ========================================================== selector overlay
$script:selector = $null

function Close-Selector {
  if ($null -ne $script:selector) {
    $sel = $script:selector
    $script:selector = $null
    try { $sel.Form.Close() } catch { }
    # Image.FromFile keeps the file locked until disposed; without this the next
    # capture cannot overwrite its PNG and fails with a generic GDI+ error
    try { $sel.Dim.Dispose() } catch { }
    try { $sel.Image.Dispose() } catch { }
  }
}

# Client -> screen conversion for the selector overlay.
#
# PointToScreen already accounts for the window origin, the DPI scale, and any
# theme padding, so it is the single correct mapping from a mouse message to a
# physical pixel. Both MouseDown and MouseMove route through it.
$script:selToScreen = {
  param($form, $clientX, $clientY)
  $point = New-Object System.Drawing.Point ([int]$clientX), ([int]$clientY)
  return $form.PointToScreen($point)
}
function Show-Selector {
  param([string]$imagePath, [int]$sx, [int]$sy, [int]$sw, [int]$sh, $auto, [int]$seq = 0)
  # Replacing an open selector is the host's decision, not a cancel. Without this
  # the old window's FormClosed reported `select-cancel` against the NEW seq (it
  # read the global `$script:selSeq`, which Invoke-UiCommand had already updated),
  # the host settled the fresh request as cancelled, and the confirm the user
  # produced a moment later was answered by nobody - "框选之后没有任何翻译结果".
  if ($null -ne $script:selector) {
    try { $script:selector.Form.Tag.Settled = $true } catch { }
  }
  Close-Selector
  $script:selectorConfirmed = $false
  $script:selectorRect = $null
  $script:selectorScreenRect = $null
  $img = $null
  try { $img = [System.Drawing.Image]::FromFile($imagePath) } catch {
    Send-Error ('selector: cannot load screenshot: ' + $_.Exception.Message)
    return
  }
  $dim = New-Object System.Drawing.Bitmap $img.Width, $img.Height, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $dg = [System.Drawing.Graphics]::FromImage($dim)
  $dg.DrawImage($img, 0, 0, $img.Width, $img.Height)
  $veil = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(140, 8, 16, 20))
  $dg.FillRectangle($veil, 0, 0, $img.Width, $img.Height)
  $veil.Dispose()
  $dg.Dispose()

  $form = New-Object System.Windows.Forms.Form
  $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
  $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $form.Location = New-Object System.Drawing.Point $sx, $sy
  $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
  $form.Size = New-Object System.Drawing.Size $sw, $sh
  $form.TopMost = $true
  $form.ShowInTaskbar = $false
  $form.BackColor = [System.Drawing.Color]::Black
  $form.Cursor = [System.Windows.Forms.Cursors]::Cross
  $form.KeyPreview = $true
  # DoubleBuffered is protected; reflection is the only way to switch it from script
  try {
    $prop = $form.GetType().GetProperty('DoubleBuffered', ([System.Reflection.BindingFlags]::NonPublic -bor [System.Reflection.BindingFlags]::Instance))
    if ($null -ne $prop) { $prop.SetValue($form, $true, $null) }
  } catch { }
  $form.Text = 'dsh-search-out selector'
  # The request id travels with the window: every event this selector emits must
  # name the request that opened it, even if the host has already moved on.
  $form.Tag = @{ Seq = $seq; Settled = $false }

  $script:selState = @{ start = $null; rect = $null; dragging = $false; mode = 'translate'; auto = $auto }
  $script:selButtons = New-Object System.Collections.ArrayList

  $form.Add_Paint({
    param($sender, $e)
    # image sources live on $script:selector: a closed selector disposes its
    # bitmaps and still receives one final paint, which must never throw - that
    # used to raise a modal WinForms error dialog and freeze the whole shell
    $sel = $script:selector
    if ($null -eq $sel) { return }
    $g = $e.Graphics
    try {
      if ($null -ne $sel.Dim) { $g.DrawImageUnscaled($sel.Dim, 0, 0) }
      $r = $script:selState.rect
      if ($null -ne $r -and $null -ne $sel.Image) {
        # Rectangle exposes Width/Height; $r.W is $null and would silently draw a
        # 0x0 selection (PowerShell does not error on unknown properties)
        $selW = $r.Width
        $selH = $r.Height
        if ($selW -ge 1 -and $selH -ge 1) {
          $srcRect = New-Object System.Drawing.Rectangle $r.X, $r.Y, $selW, $selH
          $g.DrawImage($sel.Image, $srcRect, $srcRect, [System.Drawing.GraphicsUnit]::Pixel)
          $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 86, 216, 200)), 2
          try { $g.DrawRectangle($pen, $r.X, $r.Y, $selW, $selH) } finally { $pen.Dispose() }
          $label = ('{0} x {1}' -f $selW, $selH)
          $g.DrawString($label, $uiFontSmall, [System.Drawing.Brushes]::White, ($r.X + 4), ([Math]::Max(2, $r.Y - 20)))
        }
      }
    } catch { }
  })

  $form.Add_MouseDown({
    param($sender, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    # `auto` is a test hook that presets the rectangle and confirms on a timer.
    # Letting a stray real click through cleared the preset, so the confirm found
    # no rectangle and reported a bogus "selection too small (0x0)" - which made
    # test/plugin.mjs fail whenever anyone happened to move the mouse. The hook
    # is documented as "skips the mouse", so the mouse is ignored while it is armed.
    if ($null -ne $script:selState.auto) { return }
    # Convert the message's client coordinate to a physical screen pixel.
    #
    # Two traps met here. (1) WinForms scales client coordinates by the display
    # DPI: with 150% scaling a click at client X=186 arrives as 279, so the crop
    # landed 1.5x to the right and small selections looked unrecognised.
    # (2) Cursor.Position is the *real* pointer, which is not the coordinate in
    # the message - so the message is the only trustworthy source.
    $pt = $script:selToScreen.Invoke($sender, $e.X, $e.Y)
    $geom = ''
    try {
      $cur = [System.Windows.Forms.Cursor]::Position
      $geom = (' bounds=' + $sender.Bounds.ToString() + ' client=' + $sender.ClientSize.ToString() + ' dpi=' + $sender.DeviceDpi +
               ' cursor=' + $cur.X + ',' + $cur.Y +
               ' vscreen=' + [System.Windows.Forms.SystemInformation]::VirtualScreen.ToString() +
               ' primary=' + [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.ToString())
    } catch { }
    Write-Log ('sel down client=' + $e.X + ',' + $e.Y + ' screen=' + $pt.X + ',' + $pt.Y + ' dpiBoot=' + $script:dpiBootOk + $geom)
    $script:selState.startScreen = @{ x = $pt.X; y = $pt.Y }
    $script:selState.rect = $null
    $script:selectorRect = $null
    $script:selectorScreenRect = $null
    $script:selState.dragging = $true
    foreach ($b in $script:selButtons) { $b.Visible = $false }
    $sender.Invalidate()
  })
  $form.Add_MouseMove({
    param($sender, $e)
    if (-not $script:selState.dragging) { return }
    if ($null -eq $script:selState.startScreen) { return }
    $pt = $script:selToScreen.Invoke($sender, $e.X, $e.Y)
    $sx0 = $script:selState.startScreen.x
    $sy0 = $script:selState.startScreen.y
    $x1 = [Math]::Min($sx0, $pt.X)
    $y1 = [Math]::Min($sy0, $pt.Y)
    $x2 = [Math]::Max($sx0, $pt.X)
    $y2 = [Math]::Max($sy0, $pt.Y)
    if (($x2 - $x1) -lt 3 -and ($y2 - $y1) -lt 3) { return }
    $formLeft = 0
    $formTop = 0
    if ($null -ne $sender) { $formLeft = $sender.Left; $formTop = $sender.Top }
    $script:selState.screenRect = New-Object System.Drawing.Rectangle $x1, $y1, ($x2 - $x1), ($y2 - $y1)
    # client-space copy, only used for painting the rubber band
    $script:selState.rect = New-Object System.Drawing.Rectangle ($x1 - $formLeft), ($y1 - $formTop), ($x2 - $x1), ($y2 - $y1)
    $script:selectorRect = $script:selState.rect
    $script:selectorScreenRect = $script:selState.screenRect
    $sender.Invalidate()
  })
  $form.Add_MouseUp({
    param($sender, $e)
    $rectText = 'null'
    if ($null -ne $script:selState.rect) { $rectText = $script:selState.rect.ToString() }
    Write-Log ('sel up rect=' + $rectText)
    $script:selState.dragging = $false
    $r = $script:selState.rect
    if ($null -eq $r) { return }
    # a few pixels of UI text cannot be OCR'd; say so instead of silently doing nothing
    if ($r.Width -lt 8 -or $r.Height -lt 8) {
      Write-Log ('sel too small: ' + $r.Width + 'x' + $r.Height)
      Send-Event 'select-too-small' @{ seq = (Get-SelectorSeq); w = $r.Width; h = $r.Height }
      return
    }
    # place the action buttons under the selection (or above when there is no room)
    $clientW = 0
    $clientH = 0
    if ($null -ne $sender) { $clientW = $sender.ClientSize.Width; $clientH = $sender.ClientSize.Height }
    $bx = $r.X
    $by = $r.Y + $r.Height + 8
    if (($by + 34) -gt $clientH) { $by = [Math]::Max(4, $r.Y - 42) }
    if ($clientW -gt 0 -and ($bx + 250) -gt $clientW) { $bx = [Math]::Max(4, $clientW - 250) }
    $offset = 0
    foreach ($b in $script:selButtons) {
      $b.Location = New-Object System.Drawing.Point ($bx + $offset), $by
      $b.Visible = $true
      $b.BringToFront()
      $offset += $b.Width + 8
    }
  })
  $form.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { $e.Handled = $true; Cancel-Selection; return }
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter -and $null -ne $script:selState.rect) { $e.Handled = $true; Confirm-Selection 'translate'; return }
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::A -and $null -ne $script:selState.rect) { $e.Handled = $true; Confirm-Selection 'ask' }
  })

  $script:selButtons.Clear()
  foreach ($spec in @(@{ text = '翻译 (Enter)'; mode = 'translate' }, @{ text = '提问 (A)'; mode = 'ask' }, @{ text = '取消 (Esc)'; mode = 'cancel' })) {
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $spec.text
    $btn.Font = $uiFontSmall
    $btn.AutoSize = $false
    $btn.Width = 80
    $btn.Height = 30
    $btn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btn.FlatAppearance.BorderSize = 1
    $btn.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(255, 86, 216, 200)
    $btn.BackColor = [System.Drawing.Color]::FromArgb(255, 16, 46, 52)
    $btn.ForeColor = [System.Drawing.Color]::White
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btn.Visible = $false
    $mode = $spec.mode
    $btn.Tag = $mode
    $btn.Add_Click({ param($sender2, $e2) Handle-SelectorButton $sender2.Tag })
    $form.Controls.Add($btn)
    [void]$script:selButtons.Add($btn)
  }

  $form.Add_FormClosed({
    param($sender, $e)
    $script:selector = $null
    # Closed by anything other than confirm/cancel (Alt+F4, host shutdown, a
    # display change): the host is still waiting on its promise, so settle it
    # here - with the seq this window was opened with, never a global that a
    # newer request may already have overwritten.
    $tag = $null
    try { $tag = $sender.Tag } catch { }
    if ($null -eq $tag -or $tag.Settled) { return }
    $tag.Settled = $true
    Send-Event 'select-cancel' @{ seq = [int]$tag.Seq }
  })
  # record before showing: the first paint already reads from here
  $script:selector = @{ Form = $form; Dim = $dim; Image = $img; Seq = $seq }
  $form.Show()
  # SetTopMost, not BringToFront(): same Z-order, no activation churn
  try { if ($form.IsHandleCreated) { [DshSoLayer]::SetTopMost($form.Handle) | Out-Null } } catch { }
  # same activation problem as the question box: without the foreground the
  # Enter / A / Esc shortcuts on this overlay never reach it
  Focus-Interactive $form
  Send-Event 'window' @{ kind = 'selector'; x = $sx; y = $sy; w = $sw; h = $sh; seq = $seq }

  if ($null -ne $auto) {
    # dev/test hook: preset the rectangle and confirm without a mouse
    $script:selState.rect = New-Object System.Drawing.Rectangle ([int]$auto.x), ([int]$auto.y), ([int]$auto.w), ([int]$auto.h)
    $script:selectorRect = $script:selState.rect
    $script:selectorScreenRect = New-Object System.Drawing.Rectangle (($sx + [int]$auto.x)), ($sy + [int]$auto.y), ([int]$auto.w), ([int]$auto.h)
    $form.Invalidate()
    $autoMode = 'translate'
    if ($null -ne $auto.mode) { $autoMode = [string]$auto.mode }
    # keep a rooted reference: an unrooted WinForms timer is collected and never ticks
    $script:autoTimer = New-Object System.Windows.Forms.Timer
    $script:autoTimer.Interval = 350
    $script:autoMode = $autoMode
    $script:autoTimer.Add_Tick({
      $script:autoTimer.Stop()
      Write-Log ('auto tick; selector=' + ($null -ne $script:selector) + ' rect=' + ($null -ne $script:selectorRect))
      Confirm-Selection $script:autoMode
    })
    $script:autoTimer.Start()
    Write-Log ('auto select armed mode=' + $autoMode + ' seq=' + $seq + ' rect=' + $script:selState.rect.ToString() + ' enabled=' + $script:autoTimer.Enabled)
  }
  return $true
}

# The seq of the selector that is currently open (0 when there is none).
function Get-SelectorSeq {
  try {
    if ($null -ne $script:selector -and $null -ne $script:selector.Form.Tag) { return [int]$script:selector.Form.Tag.Seq }
  } catch { }
  return 0
}

# The seq of the question box that is currently open (0 when there is none).
function Get-PromptSeq {
  try {
    if ($null -ne $script:promptForm -and $null -ne $script:promptForm.Tag) { return [int]$script:promptForm.Tag.Seq }
  } catch { }
  return 0
}

function Handle-SelectorButton([string]$mode) {
  if ($mode -eq 'cancel') { Cancel-Selection; return }
  Confirm-Selection $mode
}

# Mark the open selector settled, close it, and tell the host with ITS seq.
# Every terminal path goes through here so a window can never emit twice or emit
# against a request that has already been replaced.
function Cancel-Selection {
  if ($null -eq $script:selector) { return }
  $seq = 0
  try {
    $tag = $script:selector.Form.Tag
    if ($null -ne $tag) { $seq = [int]$tag.Seq; $tag.Settled = $true }
  } catch { }
  Write-Log ('cancel: seq=' + $seq)
  Close-Selector
  Send-Event 'select-cancel' @{ seq = $seq }
}

function Confirm-Selection([string]$mode) {
  if ($null -eq $script:selector) { Write-Log 'confirm: no selector open'; return }
  $seq = 0
  $tag = $null
  try { $tag = $script:selector.Form.Tag } catch { }
  if ($null -ne $tag) { $seq = [int]$tag.Seq }
  # Prefer the screen-space rectangle recorded while dragging: it is already in
  # physical pixels and immune to DPI scaling of client coordinates.
  $screenRect = $script:selectorScreenRect
  if ($null -eq $screenRect) {
    $r = $script:selectorRect
    if ($null -eq $r -or $r.Width -lt 1 -or $r.Height -lt 1) {
      # Enter/A pressed with nothing drawn yet. Do nothing and stay open: the
      # overlay is still usable, and emitting an event here would either settle
      # the request with a nonsense 0x0 rectangle or make the host bubble
      # "选区太小（0x0）" at a user who has not dragged anything.
      Write-Log 'confirm: nothing selected yet, staying open'
      return
    }
    $form = $script:selector.Form
    $screenRect = New-Object System.Drawing.Rectangle ($form.Left + $r.X), ($form.Top + $r.Y), $r.Width, $r.Height
  }
  # Settle BEFORE closing so FormClosed stays quiet, and only once we know an
  # event is actually going out.
  if ($null -ne $tag) { $tag.Settled = $true }
  $script:selectorConfirmed = $true
  Write-Log ('confirm: mode=' + $mode + ' seq=' + $seq + ' rect=' + $screenRect.ToString())
  Close-Selector
  Send-Event 'select-confirm' @{
    seq = $seq
    mode = $mode
    rect = @{ x = $screenRect.X; y = $screenRect.Y; w = $screenRect.Width; h = $screenRect.Height }
  }
}

# =================================================================== menu
# A plain owned form instead of ContextMenuStrip: the native drop-down creates
# its own top-level window that inherits the owner's title, which showed up as a
# stray box in the middle of the screen while selecting a region.
$script:menuForm = $null

function Close-Menu {
  if ($null -ne $script:menuForm) {
    $form = $script:menuForm
    $script:menuForm = $null
    try { $form.Close() } catch { }
  }
}

function Show-Menu {
  param([int]$sx, [int]$sy)
  Close-Menu
  $items = @(
    @{ text = '翻译选中区域'; hint = '左键单击'; id = 'translate' },
    @{ text = '截图提问'; hint = '双击'; id = 'ask' },
    @{ text = '搜索助手设置'; hint = ''; id = 'settings' },
    @{ text = '关闭桌宠'; hint = ''; id = 'close' }
  )
  $rowH = 34
  $w = 210
  $h = $items.Count * $rowH + 8
  $form = New-Object System.Windows.Forms.Form
  $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
  $form.ShowInTaskbar = $false
  $form.TopMost = $true
  $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
  $form.BackColor = $colCard
  $form.Text = 'dsh-search-out menu'
  $form.Size = New-Object System.Drawing.Size $w, $h
  $form.Region = Get-RoundedRegion $w $h 10

  $index = 0
  foreach ($item in $items) {
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $item.text
    if ($item.hint -ne '') { $btn.Text = $item.text + '   (' + $item.hint + ')' }
    $btn.Font = $uiFontSmall
    $btn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btn.FlatAppearance.BorderSize = 0
    $btn.BackColor = $colCard
    $btn.ForeColor = $colInk
    $btn.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    $btn.Padding = New-Object System.Windows.Forms.Padding 10, 0, 0, 0
    $btn.Bounds = New-Object System.Drawing.Rectangle 4, (4 + $index * $rowH), ($w - 8), $rowH
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
    $btn.Tag = $item.id
    $btn.Add_Click({ param($sender, $e) Send-Event 'menu' @{ id = [string]$sender.Tag }; Close-Menu })
    $form.Controls.Add($btn)
    $index++
  }

  $form.Add_KeyDown({ param($sender, $e) if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { Close-Menu } })
  $form.Add_FormClosed({ $script:menuForm = $null })
  $form.Add_Deactivate({ Close-Menu })

  # open to the left/above of the cursor when there is no room on screen
  $mx = $sx
  $my = $sy
  if (($mx + $w) -gt ($virtual.Right - 8)) { $mx = $virtual.Right - $w - 8 }
  if (($my + $h) -gt ($virtual.Bottom - 8)) { $my = $virtual.Bottom - $h - 8 }
  if ($mx -lt $virtual.Left + 4) { $mx = $virtual.Left + 4 }
  if ($my -lt $virtual.Top + 4) { $my = $virtual.Top + 4 }
  $form.Location = New-Object System.Drawing.Point $mx, $my
  $script:menuForm = $form
  $form.Show()
  $form.BringToFront()
  Send-Event 'window' @{ kind = 'menu'; x = $mx; y = $my; w = $w; h = $h }
}
# ============================================================ input handling
$script:clickTimer = New-Object System.Windows.Forms.Timer
$script:clickTimer.Interval = 260
$script:clickTimer.Add_Tick({
  $script:clickTimer.Stop()
  if ($null -ne $script:clickPending) {
    $script:clickPending = $null
    Send-Event 'click' $null
  }
})

function Begin-Press([System.Windows.Forms.MouseEventArgs]$e) {
  # screen coordinates: form-relative ones drift while the window itself moves
  $script:pressPoint = @{ sx = [System.Windows.Forms.Cursor]::Position.X; sy = [System.Windows.Forms.Cursor]::Position.Y; wx = $petForm.Left; wy = $petForm.Top }
  $script:dragging = $false
}

function Move-Press([System.Windows.Forms.MouseEventArgs]$e) {
  if ($null -eq $script:pressPoint) { return }
  # 3 physical pixels: same threshold as dsh-desktop-pet's `if (!moved && |dx|<3 && |dy|<3)`
  $cx = [System.Windows.Forms.Cursor]::Position.X
  $cy = [System.Windows.Forms.Cursor]::Position.Y
  $dx = $cx - $script:pressPoint.sx
  $dy = $cy - $script:pressPoint.sy
  if (-not $script:dragging -and [Math]::Abs($dx) -lt 3 -and [Math]::Abs($dy) -lt 3) { return }
  $script:dragging = $true
  $petForm.Location = New-Object System.Drawing.Point ($script:pressPoint.wx + $dx), ($script:pressPoint.wy + $dy)
}

function End-Press([System.Windows.Forms.MouseEventArgs]$e) {
  if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) { return }
  $wasDrag = $script:dragging
  $script:pressPoint = $null
  $script:dragging = $false
  if ($wasDrag) {
    Send-Event 'drag' @{ x = $petForm.Left; y = $petForm.Top }
    return
  }
  # click-vs-double-click arbitration (shell has a single click action; ours has two)
  if ($null -ne $script:clickPending) {
    $script:clickTimer.Stop()
    $script:clickPending = $null
    Send-Event 'doubleclick' $null
  } else {
    $script:clickPending = $true
    $script:clickTimer.Start()
  }
}

$petForm.Add_MouseDown({
  param($sender, $e)
  if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Begin-Press $e }
})
$petForm.Add_MouseMove({
  param($sender, $e)
  Move-Press $e
})
$petForm.Add_MouseUp({
  param($sender, $e)
  if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
    $cursor = [System.Windows.Forms.Cursor]::Position
    Show-Menu $cursor.X $cursor.Y
    return
  }
  End-Press $e
})
$petForm.Add_MouseEnter({ Send-Event 'hover' $null })
$petForm.Add_MouseLeave({ Send-Event 'unhover' $null })

# ================================================================== command loop
$script:cmdConsumed = 0

function Read-Commands {
  if (-not (Test-Path -LiteralPath $CmdFile)) { return @() }
  $raw = ''
  $lock = $null
  try {
    # shared read: the host appends while we poll, so never take an exclusive lock
    $fs = New-Object System.IO.FileStream $CmdFile, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]::ReadWrite)
    try {
      # strict UTF-8: silently replacing invalid bytes would turn a mistyped
      # command into mangled text instead of a clear error
      $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
      $sr = New-Object System.IO.StreamReader $fs, $utf8
      try { $raw = $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $fs.Dispose() }
  } catch { return @() }
  if ($raw -eq '') { return @() }
  # Only complete lines count: a command is consumed once its terminating
  # newline is on disk. Counting the trailing fragment would shift the offset
  # and silently skip the next command.
  $lastBreak = $raw.LastIndexOf("`n")
  if ($lastBreak -lt 0) { return @() }
  $complete = $raw.Substring(0, $lastBreak)
  if ($complete -eq '') { return @() }
  $lines = $complete -split "`n"
  if ($lines.Count -le $script:cmdConsumed) { return @() }
  $fresh = @()
  for ($i = $script:cmdConsumed; $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ($null -ne $line) { $line = $line.TrimEnd("`r") }
    if ($null -ne $line -and $line.Trim() -ne '') { $fresh += $line }
  }
  $script:cmdConsumed = $lines.Count
  return $fresh
}

function Handle-Command([string]$raw) {
  $cmd = $null
  try { $cmd = ConvertFrom-Json -InputObject $raw } catch { Send-Error 'bad json'; return }
  $name = [string]$cmd.cmd
  Write-Log ('<- ' + $raw)
  try {
    Invoke-UiCommand $name $cmd
  } catch {
    Send-Error ('command "' + $name + '" failed: ' + $_.Exception.Message)
  }
}

function Invoke-UiCommand([string]$name, $cmd) {
  switch ($name) {
    'ping' { Send-Event 'pong' $null }
    'quit' { $script:quitting = $true; [System.Windows.Forms.Application]::Exit() }
    'state' {
      $script:petState = [string]$cmd.state
      Update-Pet
    }
    'bubble' {
      $ms = 0
      if ($null -ne $cmd.timeoutMs) { $ms = [int]$cmd.timeoutMs }
      $tone = 'info'
      if ($null -ne $cmd.tone) { $tone = [string]$cmd.tone }
      Show-Bubble -text ([string]$cmd.text) -tone $tone -timeoutMs $ms
    }
    'bubble-clear' { Hide-Bubble }
    'bubble-onclick' {
      if ($null -ne $cmd.enabled -and [bool]$cmd.enabled) {
        $script:bubbleClickHandler = { Send-Event 'bubble-click' $null }
      } else {
        $script:bubbleClickHandler = $null
      }
    }
    'result' {
      $meta = ''
      if ($null -ne $cmd.meta) { $meta = [string]$cmd.meta }
      Show-Result -title ([string]$cmd.title) -text ([string]$cmd.text) -meta $meta
    }
    'result-close' { Close-Result }
    'prompt' {
      $script:promptSeq = 0
      if ($null -ne $cmd.seq) { $script:promptSeq = [int]$cmd.seq }
      $ph = '例如：这张图里的报错是什么意思？'
      if ($null -ne $cmd.placeholder) { $ph = [string]$cmd.placeholder }
      $title = '对选中区域提问'
      if ($null -ne $cmd.title) { $title = [string]$cmd.title }
      $value = ''
      if ($null -ne $cmd.value) { $value = [string]$cmd.value }
      Show-Prompt -title $title -placeholder $ph -value $value -seq $script:promptSeq
    }
    'prompt-close' { Close-Prompt }
    'prompt-info' {
      # Diagnostics for "the box will not take my typing": report what the shell
      # itself sees instead of letting the host guess from the outside. `focused`
      # is the field that was silently false every two seconds while the topmost
      # watchdog toggled the pet's band.
      $box = $script:promptBox
      $info = @{
        seq        = 0
        open       = ($null -ne $script:promptForm)
        boxType    = ''
        focused    = $false
        composing  = $false
        foreground = $false
        typing     = [bool]$script:promptTyping
        keeper     = ($null -ne $script:promptFocusTimer)
        ticks      = [int]$script:promptFocusTries
        text       = ''
      }
      if ($null -ne $box) {
        $info.boxType = $box.GetType().Name
        $info.focused = [bool]$box.Focused
        $info.composing = [bool]$box.Composing
        $info.text = [string]$box.Text
      }
      try {
        if ($null -ne $script:promptForm) {
          if ($null -ne $script:promptForm.Tag) { $info.seq = [int]$script:promptForm.Tag.Seq }
          $info.foreground = [DshSoLayer]::IsForeground($script:promptForm.Handle)
        }
      } catch { }
      Send-Event 'prompt-info' $info
    }
    'prompt-type' {
      # Test/diagnostic hook: put text into the box without a keyboard, so IME and
      # focus regressions can be told apart from "the model got nothing".
      if ($null -ne $script:promptBox -and $null -ne $cmd.text) {
        $script:promptBox.Text = [string]$cmd.text
        $script:promptBox.Select($script:promptBox.TextLength, 0)
      }
      Send-Event 'prompt-typed' @{ seq = (Get-PromptSeq); chars = $script:promptBox.TextLength }
    }
    'prompt-submit' {
      # test hook: type into the open prompt and submit it without a keyboard
      if ($null -ne $script:promptBox -and $null -ne $cmd.text) { $script:promptBox.Text = [string]$cmd.text }
      Submit-Prompt
    }
    'pet-move' {
      $petForm.Location = New-Object System.Drawing.Point ([int]$cmd.x), ([int]$cmd.y)
      Send-Event 'drag' @{ x = $petForm.Left; y = $petForm.Top }
    }
    'select' {
      $auto = $null
      if ($null -ne $cmd.auto) { $auto = $cmd.auto }
      $script:selSeq = 0
      if ($null -ne $cmd.seq) { $script:selSeq = [int]$cmd.seq }
      Show-Selector -imagePath ([string]$cmd.image) -sx ([int]$cmd.screen.x) -sy ([int]$cmd.screen.y) -sw ([int]$cmd.screen.w) -sh ([int]$cmd.screen.h) -auto $auto -seq $script:selSeq | Out-Null
    }
    'select-cancel' {
      # Report against the selector's own seq: the bare event this used to send
      # carried no seq at all, so the host's waiter ignored it and blocked for
      # the full three-minute timeout instead of returning "cancelled".
      if ($null -ne $script:selector) { Cancel-Selection } else { Close-Selector }
    }
    default { Send-Error ('unknown cmd: ' + $name) }
  }
}

$pump = New-Object System.Windows.Forms.Timer
$pump.Interval = 60
$pump.Add_Tick({
  $batch = Read-Commands
  foreach ($item in $batch) {
    try { Handle-Command ([string]$item) }
    catch { Send-Error ('command crashed: ' + $_.Exception.Message) }
  }
})
$pump.Start()

# alert blinking keeps the badge visible without a busy repaint loop
$blink = New-Object System.Windows.Forms.Timer
$blink.Interval = 550
$blink.Add_Tick({
  if ($script:petState -ne 'alert') { return }
  $script:alertPhase = ($script:alertPhase + 1) % 2
  Update-Pet
})
$blink.Start()

$petForm.Add_Shown({
  # Prepare() changes the extended style, which drops WS_EX_TOPMOST: re-assert it
  # after the handle exists, then keep re-asserting (other apps steal the band).
  try { [DshSoLayer]::SetTopMost($petForm.Handle) | Out-Null } catch { }
  Update-Pet
  Send-Event 'ready' @{ x = $petForm.Left; y = $petForm.Top; size = $petSize; dpiBoot = $script:dpiBootOk; dpiAware = ([System.Windows.Forms.SystemInformation]::VirtualScreen.Width); screen = @{ x = $virtual.X; y = $virtual.Y; w = $virtual.Width; h = $virtual.Height } }
})

# Topmost watchdog: a fullscreen app, a UAC prompt or a window that calls
# SetWindowPos(HWND_NOTOPMOST) can push the pet behind everything, which looks
# like "the pet disappeared". Re-assert every 2s; it is a no-op when already on
# top, and every hop carries SWP_NOACTIVATE so the keyboard never moves.
$topmostTimer = New-Object System.Windows.Forms.Timer
$topmostTimer.Interval = 2000
$topmostTimer.Add_Tick({
  try {
    if ($null -ne $script:menuForm -and $script:menuForm.Visible) { Assert-TopMost $script:menuForm }
    if ($null -ne $script:bubbleForm -and $script:bubbleForm.Visible) { Assert-TopMost $script:bubbleForm }
    if ($null -ne $script:resultForm -and $script:resultForm.Visible) { Assert-TopMost $script:resultForm }
    if ($null -ne $script:selector -and $null -ne $script:selector.Form -and $script:selector.Form.Visible) { Assert-TopMost $script:selector.Form }
    $typing = ($null -ne $script:promptForm -and $script:promptForm.Visible)
    if ($typing) { Assert-TopMost $script:promptForm }
    # The question box owns the keyboard, so while it is open the pet only gets
    # the plain assert - no Z-order round trip at all. This is the timer that
    # used to toggle the pet's managed TopMost every 2s and silently take the
    # caret (and the IME composition) away from the input box.
    if ($typing) { Assert-TopMost $petForm } else { Assert-TopMost $petForm -Toggle }
  } catch { }
})
$topmostTimer.Start()

[System.Windows.Forms.Application]::Run($petForm)
$pump.Stop()
$blink.Stop()
$topmostTimer.Stop()
Write-Log 'ui exited'
