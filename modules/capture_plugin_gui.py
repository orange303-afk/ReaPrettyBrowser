import ctypes
import os
import platform
import plistlib
import struct
import subprocess
import sys


def visible_windows():
    """Read window metadata using Screen Recording permission alone."""
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    if not cg.CGPreflightScreenCaptureAccess():
        raise PermissionError("Allow Screen Recording for REAPER")

    pointer = ctypes.c_void_p
    copy_windows = cg.CGWindowListCopyWindowInfo
    copy_windows.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    copy_windows.restype = pointer
    serialize = cf.CFPropertyListCreateData
    serialize.argtypes = [pointer, pointer, ctypes.c_long, ctypes.c_long, pointer]
    serialize.restype = pointer
    cf.CFDataGetLength.argtypes = [pointer]
    cf.CFDataGetLength.restype = ctypes.c_long
    cf.CFDataGetBytePtr.argtypes = [pointer]
    cf.CFDataGetBytePtr.restype = pointer
    cf.CFRelease.argtypes = [pointer]
    cf.CFRelease.restype = None

    windows = copy_windows(1, 0)  # kCGWindowListOptionOnScreenOnly
    if not windows:
        return []
    try:
        data = serialize(None, windows, 200, 0, None)  # binary property list
        if not data:
            return []
        try:
            raw = ctypes.string_at(cf.CFDataGetBytePtr(data), cf.CFDataGetLength(data))
            return plistlib.loads(raw)
        finally:
            cf.CFRelease(data)
    finally:
        cf.CFRelease(windows)


def capture_window_mac(dest_path, title, left, width, height, editor_height):
    try:
        matches = []
        for window in visible_windows():
            if window.get("kCGWindowOwnerName") != "REAPER" or window.get("kCGWindowName") != title:
                continue
            bounds = window["kCGWindowBounds"]
            # Cocoa and CoreGraphics use opposite vertical axes.
            if (abs(bounds["X"] - left) <= 1 and abs(bounds["Width"] - width) <= 1
                    and abs(bounds["Height"] - height) <= 1):
                matches.append(window["kCGWindowNumber"])
        if len(matches) != 1:
            return "Could not uniquely identify the FX window"

        subprocess.run(
            ["/usr/sbin/screencapture", "-x", "-o", "-l", str(matches[0]), dest_path],
            timeout=5, check=True, capture_output=True,
        )
        with open(dest_path, "rb") as image:
            header = image.read(24)
        if len(header) != 24 or not header.startswith(b"\x89PNG\r\n\x1a\n"):
            return "NO_IMAGE"
        pixels_w, pixels_h = struct.unpack(">II", header[16:24])
        if 0 < editor_height < height:
            # Convert logical points to pixels, including Retina displays.
            keep = round(pixels_h * editor_height / height)
            # sips skips a crop ending exactly at the lower image boundary.
            offset = max(0, pixels_h - keep - 1)
            subprocess.run(
                ["/usr/bin/sips", "-c", str(keep), str(pixels_w), "--cropOffset",
                 str(offset), "0", dest_path],
                timeout=5, check=True, capture_output=True,
            )
        return "SUCCESS"
    except PermissionError as error:
        return str(error)
    except (OSError, subprocess.SubprocessError):
        return "Could not capture the FX window"


def capture_window_win(dest_path):
    try:
        dest_path_win = dest_path.replace("/", "\\")
        ps_script = f"""
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        
        $code = @'
        using System;
        using System.Runtime.InteropServices;
        public class Win32 {{
            [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
            [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
            [StructLayout(LayoutKind.Sequential)] public struct RECT {{ public int Left; public int Top; public int Right; public int Bottom; }}
        }}
'@
        Add-Type -TypeDefinition $code
        
        $hwnd = [Win32]::GetForegroundWindow()
        $rect = New-Object Win32+RECT
        [Win32]::GetWindowRect($hwnd, [ref]$rect)
        
        $w = $rect.Right - $rect.Left
        $h = $rect.Bottom - $rect.Top
        
        if ($w -gt 50 -and $h -gt 50) {{
            $bmp = New-Object System.Drawing.Bitmap($w, $h)
            $gfx = [System.Drawing.Graphics]::FromImage($bmp)
            $gfx.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $bmp.Size)
            
            [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName('{dest_path_win}'))
            $bmp.Save('{dest_path_win}', [System.Drawing.Imaging.ImageFormat]::Png)
            $gfx.Dispose()
            $bmp.Dispose()
            Write-Output "SUCCESS"
        }} else {{
            Write-Output "NO_IMAGE"
        }}
        """
        res = subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_script], capture_output=True, text=True)
        if "SUCCESS" in res.stdout and os.path.exists(dest_path) and os.path.getsize(dest_path) > 0:
            return "SUCCESS"
        return "NO_IMAGE"
    except Exception as e:
        return f"ERROR: {e}"

if __name__ == "__main__":
    if len(sys.argv) > 1:
        out_file = sys.argv[1]
        if platform.system() == "Darwin":
            print(capture_window_mac(out_file, sys.argv[2], *map(int, sys.argv[3:7]))
                  if len(sys.argv) == 7 else "NO_WINDOW")
        else:
            print(capture_window_win(out_file))
    else:
        print("NO_PATH")
