param([int]$ObserveSeconds = 8)
# Real topmost test: put another window in front of the pet, then check whether
# the pet's window is still above it in the z-order.
#
# GetWindowLong's WS_EX_TOPMOST bit is not a reliable source of truth on Windows
# (the window manager maintains topmost as a z-order band), so this compares the
# actual z-order instead.

$src = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class ZT {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool EnumWindows(EnumProc cb, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int m);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string c, string t);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    public delegate bool EnumProc(IntPtr h, IntPtr e);

    /** Windows in z-order, top (foreground) first. */
    public static System.Collections.Generic.List<string> ZOrder() {
        var rows = new System.Collections.Generic.List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr e) {
            if (!IsWindowVisible(h)) return true;
            var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256);
            rows.Add(h.ToString() + "|" + sb.ToString());
            return true;
        }, IntPtr.Zero);
        return rows;
    }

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
}
'@
Add-Type -TypeDefinition $src

$pet = [ZT]::ByExactTitle('dsh-search-out')
if ($pet -eq [IntPtr]::Zero) { Write-Output 'pet window not found'; exit 1 }
Write-Output ("pet hwnd = {0}" -f $pet)

# Use the shell's own visible surface as the "other app": a plain WinForms form
# placed over the pet, then give it focus.
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$over = New-Object System.Windows.Forms.Form
$over.Text = 'topmost-probe-overlay'
$over.FormBorderStyle = 'None'
$over.ShowInTaskbar = $false
$over.Size = New-Object System.Drawing.Size 600, 400
$over.StartPosition = 'Manual'
$over.BackColor = [System.Drawing.Color]::Teal
$over.Location = New-Object System.Drawing.Point 300, 300
$over.Show()
[System.Windows.Forms.Application]::DoEvents()
[void][ZT]::SetForegroundWindow($over.Handle)
Start-Sleep -Milliseconds 800

$order = [ZT]::ZOrder()
$petIndex = -1
$overIndex = -1
for ($i = 0; $i -lt $order.Count; $i++) {
  if ($order[$i] -like "$pet|*") { $petIndex = $i }
  if ($order[$i] -like '*|topmost-probe-overlay') { $overIndex = $i }
}
Write-Output ("z-order: pet at #{0}, overlay at #{1} (0 = topmost)" -f $petIndex, $overIndex)
if ($petIndex -ge 0 -and $petIndex -lt $overIndex) {
  Write-Output 'RESULT: pet is ABOVE the other window (topmost works)'
} else {
  Write-Output 'RESULT: pet is BEHIND the other window (topmost broken)'
}
$over.Close()

# keep the window alive for a moment so a human can observe the same thing
Write-Output ("observing for {0}s" -f $ObserveSeconds)
Start-Sleep -Seconds $ObserveSeconds
Write-Output 'probe done'