param(
  [Parameter(Mandatory = $true)][string]$Hwnd,
  [Parameter(Mandatory = $true)][string]$OutPath
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class RPBWin32 {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr dc, uint flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hwnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hwnd, ref POINT point);
    private delegate bool EnumProc(IntPtr child, IntPtr param);
    [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr hwnd, EnumProc callback, IntPtr param);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, System.Text.StringBuilder text, int length);
    public static IntPtr FindPreset(IntPtr hwnd, int clientTop) {
        IntPtr found = IntPtr.Zero;
        EnumChildWindows(hwnd, delegate(IntPtr child, IntPtr unused) {
            var name = new System.Text.StringBuilder(80);
            GetClassName(child, name, name.Capacity);
            RECT rect;
            if (name.ToString() == "ComboBox" && GetWindowRect(child, out rect)
                    && rect.Top >= clientTop && rect.Top - clientTop < 12) {
                found = child;
                return false;
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
}
"@

function Report-Failure([string]$Reason) {
  [System.IO.File]::WriteAllText("$OutPath.error", $Reason)
  exit 1
}

trap { Report-Failure "Window capture failed" }
[RPBWin32]::SetProcessDPIAware() | Out-Null
try {
  $hwndValue = [Int64]::Parse($Hwnd, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture)
} catch {
  Report-Failure "BAD_HWND"
}

$handle = New-Object System.IntPtr -ArgumentList $hwndValue
if (-not [RPBWin32]::IsWindow($handle)) {
  Report-Failure "NO_WINDOW"
}

# Bring the plugin window to the front so CopyFromScreen captures it, not
# whatever happened to be covering it.
[RPBWin32]::ShowWindow($handle, 5) | Out-Null
[RPBWin32]::SetForegroundWindow($handle) | Out-Null
Start-Sleep -Milliseconds 100

$rect = New-Object RPBWin32+RECT
if (-not [RPBWin32]::GetWindowRect($handle, [ref]$rect)) {
  Report-Failure "NO_WINDOW"
}

$width = $rect.Right - $rect.Left
$height = $rect.Bottom - $rect.Top
if ($width -lt 40 -or $height -lt 40) {
  Report-Failure "NO_IMAGE"
}

$dir = [System.IO.Path]::GetDirectoryName($OutPath)
if ($dir -and $dir.Length -gt 0) {
  [System.IO.Directory]::CreateDirectory($dir) | Out-Null
}

$bitmap = New-Object System.Drawing.Bitmap($width, $height)
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
try {
  if ([RPBWin32]::GetForegroundWindow() -eq $handle) {
    $graphics.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $bitmap.Size)
  } else {
    $dc = $graphics.GetHdc()
    try {
      $printed = [RPBWin32]::PrintWindow($handle, $dc, 2)
    } finally {
      $graphics.ReleaseHdc($dc)
    }
    if (-not $printed) { Report-Failure "Could not capture background window" }
  }
  # Some hardware-accelerated editors return an empty surface.
  $colors = [System.Collections.Generic.HashSet[int]]::new()
  for ($y = 4; $y -lt 19; $y++) {
    for ($x = 1; $x -lt 20; $x++) {
      $pixel = $bitmap.GetPixel([int]($width * $x / 20), [int]($height * $y / 20))
      [void]$colors.Add($pixel.ToArgb())
    }
  }
  if ($colors.Count -lt 3) { Report-Failure "Empty image. Keep the editor visible and retry." }
  # Use actual client and preset control coordinates to accommodate DPI and themes.
  $client = New-Object RPBWin32+RECT
  $origin = New-Object RPBWin32+POINT
  $crop = [Drawing.Rectangle]::new(0, 0, $width, $height)
  if ([RPBWin32]::GetClientRect($handle, [ref]$client) -and [RPBWin32]::ClientToScreen($handle, [ref]$origin)) {
    $left = $origin.X - $rect.Left
    $top = $origin.Y - $rect.Top
    $bottom = $top + $client.Bottom
    $preset = [RPBWin32]::FindPreset($handle, $origin.Y)
    $row = New-Object RPBWin32+RECT
    if ($preset -ne [IntPtr]::Zero -and [RPBWin32]::GetWindowRect($preset, [ref]$row) -and
        $row.Top -ge $origin.Y -and $row.Top - $origin.Y -lt 12) {
      $top = $row.Bottom - $rect.Top + ($row.Top - $origin.Y)
    }
    if ($left -ge 0 -and $top -ge 0 -and $left + $client.Right -le $width -and
        $bottom -le $height -and $bottom - $top -gt 40) {
      $crop = [Drawing.Rectangle]::new($left, $top, $client.Right, ($bottom - $top))
    }
  }
  $editor = $bitmap.Clone($crop, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
  try {
    $editor.Save("$OutPath.part", [System.Drawing.Imaging.ImageFormat]::Png)
  } finally {
    $editor.Dispose()
  }
  [System.IO.File]::Move("$OutPath.part", $OutPath)
} finally {
  $graphics.Dispose()
  $bitmap.Dispose()
}

Write-Output "SUCCESS"
