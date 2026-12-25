<#
.SYNOPSIS
    Times a screenshot of every monitor at once, to compare one computer with another.

.DESCRIPTION
    Captures all monitors at full resolution several times and reports how
    long the capture takes and how long saving it as a PNG takes. The images
    stay in memory and are discarded; none is written to disk.

    It runs in Windows PowerShell 5.1 and in PowerShell 7, needs no
    installation and no administrator rights, and can be copied to another
    computer on its own. For a fair comparison, connect the same monitors and
    close the same programs. It uses the standard Windows capture method, so
    the times of a screenshot program can differ.

.CONTEXT
    Personal PowerShell profile - hardware and utilization evidence

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-25
    Revision History:
        2026-12-25 - Initial version
#>

[CmdletBinding()]
param(
    [ValidateRange(3, 100)][int]$Count = 15
)

# Keep the results next to the usage records.
$StateRoot  = Join-Path $env:LOCALAPPDATA '_UsageRecorder'
$ResultPath = Join-Path $StateRoot 'screen-capture.csv'

$Main = {
    . $Helpers

    Initialize-CaptureApi
    $result = Measure-ScreenCapture
    Save-CaptureResult $result
    $result | Format-List
}

$Helpers = {
    # Load the drawing library and a helper that finds each monitor in real pixels.
    function Initialize-CaptureApi {
        Add-Type -AssemblyName System.Drawing
        if ('ScreenCapture.Native' -as [type]) { return }

        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
namespace ScreenCapture {
    public static class Native {
        [StructLayout(LayoutKind.Sequential)] struct Area { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Info {
            public int Size; public Area Monitor; public Area Work; public int Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Device;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Mode {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name;
            public short SpecVersion, DriverVersion, Size, DriverExtra;
            public int Fields, X, Y, Orientation, FixedOutput;
            public short Color, Duplex, YResolution, TTOption, Collate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Form;
            public short LogPixels;
            public int BitsPerPel, Width, Height, Flags, Frequency, IcmMethod, IcmIntent, MediaType, DitherType, Reserved1, Reserved2, PanningWidth, PanningHeight;
        }
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfo(IntPtr monitor, ref Info info);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string device, int mode, ref Mode info);
        delegate bool MonitorProc(IntPtr monitor, IntPtr dc, ref Area area, IntPtr data);
        [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr dc, IntPtr clip, MonitorProc proc, IntPtr data);
        [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);

        // Left, top, width, height, and refresh rate of each monitor, without display scaling.
        public static List<int[]> Monitors() {
            SetThreadDpiAwarenessContext(new IntPtr(-4));
            var found = new List<int[]>();
            MonitorProc proc = delegate(IntPtr monitor, IntPtr dc, ref Area area, IntPtr data) {
                var info = new Info(); info.Size = Marshal.SizeOf(info);
                var mode = new Mode(); mode.Size = (short)Marshal.SizeOf(mode);
                bool known = GetMonitorInfo(monitor, ref info) && EnumDisplaySettings(info.Device, -1, ref mode);
                found.Add(new int[] { area.Left, area.Top, area.Right - area.Left, area.Bottom - area.Top, known ? mode.Frequency : 0 });
                return true;
            };
            EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, proc, IntPtr.Zero);
            return found;
        }
    }
}
'@
    }

    # Return the middle value of a list.
    function Get-Middle([double[]]$Value) {
        $sorted = @($Value | Sort-Object)
        [math]::Round($sorted[[math]::Floor(($sorted.Count - 1) / 2)], 1)
    }

    # Capture every monitor repeatedly, timing the capture and the PNG conversion separately.
    function Measure-ScreenCapture {
        $monitors = @([ScreenCapture.Native]::Monitors())
        $bitmaps  = @($monitors | ForEach-Object { New-Object System.Drawing.Bitmap $_[2], $_[3] })
        $capture  = @()
        $encode   = @()

        try {
            # The first round only warms up, so it is not counted.
            foreach ($round in 0..$Count) {
                $clock = [Diagnostics.Stopwatch]::StartNew()
                for ($i = 0; $i -lt $monitors.Count; $i++) { Copy-Monitor $monitors[$i] $bitmaps[$i] }
                if ($round) { $capture += $clock.Elapsed.TotalMilliseconds }

                # Converting is slow, so a few rounds are enough.
                if ($round -lt 1 -or $round -gt 3) { continue }
                $clock = [Diagnostics.Stopwatch]::StartNew()
                foreach ($bitmap in $bitmaps) { ConvertTo-PngInMemory $bitmap }
                $encode += $clock.Elapsed.TotalMilliseconds
            }
        }
        finally { $bitmaps | ForEach-Object { $_.Dispose() } }

        $pixels = ($monitors | ForEach-Object { $_[2] * $_[3] } | Measure-Object -Sum).Sum
        New-Object psobject -Property ([ordered]@{
                Time             = (Get-Date).ToString('yyyy-MM-dd HH:mm')
                Processor        = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()
                Graphics         = (Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name }) -join '; '
                Monitors         = $monitors.Count
                Megapixels       = [math]::Round($pixels / 1e6, 1)
                Displays         = Get-DisplayLayout $monitors
                Captures         = $capture.Count
                CaptureMs        = Get-Middle $capture
                CaptureSlowestMs = [math]::Round(($capture | Measure-Object -Maximum).Maximum, 1)
                EncodeMs         = Get-Middle $encode
            })
    }

    # Copy one monitor into its bitmap.
    function Copy-Monitor([int[]]$Monitor, [Drawing.Bitmap]$Bitmap) {
        $graphics = [Drawing.Graphics]::FromImage($Bitmap)
        try { $graphics.CopyFromScreen($Monitor[0], $Monitor[1], 0, 0, $Bitmap.Size) }
        finally { $graphics.Dispose() }
    }

    # Convert a bitmap to PNG in memory and discard it.
    function ConvertTo-PngInMemory([Drawing.Bitmap]$Bitmap) {
        $stream = New-Object IO.MemoryStream
        try { $Bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png) }
        finally { $stream.Dispose() }
    }

    # List each monitor's resolution with its refresh rate, using the same format as the recorder.
    function Get-DisplayLayout([object[]]$Monitor) {
        ($Monitor | ForEach-Object { "$($_[2])x$($_[3])@$($_[4])" } | Sort-Object) -join '; '
    }

    # Add the result to the saved records.
    function Save-CaptureResult([object]$Result) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        # Only Windows PowerShell needs NoTypeInformation; newer versions warn about it.
        $Result | Export-Csv -LiteralPath $ResultPath -Append -NoTypeInformation -Encoding UTF8 -WarningAction SilentlyContinue
    }
}

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
