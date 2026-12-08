<#
.SYNOPSIS
Render a PNG in VICE x128 using Commodore 128 BASIC multicolor DRAW commands.

.DESCRIPTION
PowerShell and VICE must use opposite ends of a virtual null-modem pair (for
example com0com). The defaults are PowerShell=COM10 and VICE=COM11; they cannot
be the same port. VICE is launched in 40-column mode and remains open afterward.

The C128 KERNAL receiver runs at 2400 baud, so detailed images can take a long
time. Enable VICE warp mode to speed up the emulated BASIC drawing loop.

.PARAMETER PngPath
PNG file to render.

.PARAMETER ViceRoot
VICE installation root. Must contain bin\x128.exe, bin\petcat.exe, and C128\vice.vpl.

.PARAMETER HostComPort
PowerShell side of the null-modem pair.

.PARAMETER ViceComPort
VICE side of the null-modem pair.

.PARAMETER SelfTest
Run converter checks, including baboon.png when present, without opening COM or VICE.

.EXAMPLE
.\Send-PngToC128.ps1 .\baboon.png

.EXAMPLE
.\Send-PngToC128.ps1 .\picture.png -ViceRoot D:\VICE -HostComPort COM20 -ViceComPort COM21

.EXAMPLE
.\Send-PngToC128.ps1 -SelfTest
#>
[CmdletBinding(DefaultParameterSetName = 'Render')]
param(
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Render')]
    [ValidateNotNullOrEmpty()]
    [string]$PngPath,

    [Parameter(Mandatory, ParameterSetName = 'SelfTest')]
    [switch]$SelfTest,

    [ValidateNotNullOrEmpty()]
    [string]$ViceRoot = 'E:\Emu\GTK3VICE-3.10-win64',

    [ValidatePattern('^COM[1-9][0-9]*$')]
    [string]$HostComPort = 'COM10',

    [ValidatePattern('^COM[1-9][0-9]*$')]
    [string]$ViceComPort = 'COM11'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Read-VicePalette([string]$Path) {
    $values = [System.Collections.Generic.List[int]]::new()
    foreach ($line in [System.IO.File]::ReadLines($Path)) {
        if ($line -match '^([0-9A-Fa-f]{2})\s+([0-9A-Fa-f]{2})\s+([0-9A-Fa-f]{2})\s*$') {
            $values.Add([Convert]::ToInt32($Matches[1], 16))
            $values.Add([Convert]::ToInt32($Matches[2], 16))
            $values.Add([Convert]::ToInt32($Matches[3], 16))
        }
    }
    if ($values.Count -ne 48) { throw "Expected 16 RGB colors in '$Path'." }
    return $values.ToArray()
}

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "Self-test failed: $Message" }
}

$isCorePowerShell = $PSVersionTable.PSEdition -eq 'Core'
if ($isCorePowerShell) {
    $drawingAssembly = [Reflection.Assembly]::Load('System.Drawing.Common').Location
} else {
    Add-Type -AssemblyName System.Drawing
    $drawingAssembly = [System.Drawing.Bitmap].Assembly.Location
}
if (-not ('C128ImageConverter' -as [type])) {
    $converterSource = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;

public sealed class C128Run {
    public int Source;
    public int Color;
    public int X1;
    public int X2;
    public int Y;
}

public sealed class C128Conversion {
    public int Background;
    public byte[] Pixels = new byte[32000];
    public List<C128Run> Runs = new List<C128Run>();
}

public static class C128ImageConverter {
    private const int Width = 160;
    private const int Height = 200;

    public static C128Conversion Convert(string path, int[] palette) {
        using (var source = new Bitmap(path)) {
            return Convert(source, palette);
        }
    }

    public static C128Conversion Convert(Bitmap source, int[] palette) {
        if (palette == null || palette.Length != 48)
            throw new ArgumentException("The palette must contain 16 RGB entries.", "palette");

        var result = new C128Conversion();
        using (var bitmap = new Bitmap(Width, Height, PixelFormat.Format24bppRgb)) {
            using (var graphics = Graphics.FromImage(bitmap)) {
                double scale = Math.Min((double)Width / source.Width, (double)Height / source.Height);
                int width = Math.Max(1, (int)Math.Round(source.Width * scale));
                int height = Math.Max(1, (int)Math.Round(source.Height * scale));
                var destination = new Rectangle((Width - width) / 2, (Height - height) / 2, width, height);
                graphics.Clear(Color.Black);
                graphics.CompositingMode = CompositingMode.SourceOver;
                graphics.CompositingQuality = CompositingQuality.HighQuality;
                graphics.InterpolationMode = scale == 1.0 ? InterpolationMode.NearestNeighbor : InterpolationMode.HighQualityBicubic;
                graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
                graphics.DrawImage(source, destination, 0, 0, source.Width, source.Height, GraphicsUnit.Pixel);
            }

            var distances = new int[Width * Height * 16];
            var counts = new int[16];
            for (int y = 0; y < Height; y++) {
                for (int x = 0; x < Width; x++) {
                    int pixel = y * Width + x;
                    Color color = bitmap.GetPixel(x, y);
                    int nearest = 0;
                    int nearestDistance = Int32.MaxValue;
                    for (int c = 0; c < 16; c++) {
                        int red = color.R - palette[c * 3];
                        int green = color.G - palette[c * 3 + 1];
                        int blue = color.B - palette[c * 3 + 2];
                        int distance = red * red + green * green + blue * blue;
                        distances[pixel * 16 + c] = distance;
                        if (distance < nearestDistance) {
                            nearestDistance = distance;
                            nearest = c;
                        }
                    }
                    counts[nearest]++;
                }
            }

            // ponytail: most-common background avoids a 16x global-background search.
            int background = 0;
            for (int c = 1; c < 16; c++)
                if (counts[c] > counts[background]) background = c;
            result.Background = background;

            for (int cellY = 0; cellY < 25; cellY++) {
                for (int cellX = 0; cellX < 40; cellX++) {
                    int bestA = -1, bestB = -1, bestC = -1;
                    long bestScore = Int64.MaxValue;
                    for (int a = 0; a < 16; a++) {
                        if (a == background) continue;
                        for (int b = a + 1; b < 16; b++) {
                            if (b == background) continue;
                            for (int c = b + 1; c < 16; c++) {
                                if (c == background) continue;
                                long score = 0;
                                for (int y = 0; y < 8; y++) {
                                    for (int x = 0; x < 4; x++) {
                                        int offset = ((cellY * 8 + y) * Width + cellX * 4 + x) * 16;
                                        int distance = distances[offset + background];
                                        if (distances[offset + a] < distance) distance = distances[offset + a];
                                        if (distances[offset + b] < distance) distance = distances[offset + b];
                                        if (distances[offset + c] < distance) distance = distances[offset + c];
                                        score += distance;
                                    }
                                }
                                if (score < bestScore) {
                                    bestScore = score;
                                    bestA = a; bestB = b; bestC = c;
                                }
                            }
                        }
                    }

                    var cellSources = new byte[32];
                    for (int y = 0; y < 8; y++) {
                        for (int x = 0; x < 4; x++) {
                            int pixel = (cellY * 8 + y) * Width + cellX * 4 + x;
                            int offset = pixel * 16;
                            int selected = background;
                            int sourceNumber = 0;
                            int distance = distances[offset + background];
                            if (distances[offset + bestA] < distance) {
                                distance = distances[offset + bestA]; selected = bestA; sourceNumber = 1;
                            }
                            if (distances[offset + bestB] < distance) {
                                distance = distances[offset + bestB]; selected = bestB; sourceNumber = 2;
                            }
                            if (distances[offset + bestC] < distance) {
                                selected = bestC; sourceNumber = 3;
                            }
                            result.Pixels[pixel] = (byte)selected;
                            cellSources[y * 4 + x] = (byte)sourceNumber;
                        }
                    }

                    for (int sourceNumber = 1; sourceNumber <= 3; sourceNumber++) {
                        int runColor = sourceNumber == 1 ? bestA : (sourceNumber == 2 ? bestB : bestC);
                        for (int y = 0; y < 8; y++) {
                            int x = 0;
                            while (x < 4) {
                                if (cellSources[y * 4 + x] != sourceNumber) { x++; continue; }
                                int start = x++;
                                while (x < 4 && cellSources[y * 4 + x] == sourceNumber) x++;
                                result.Runs.Add(new C128Run {
                                    Source = sourceNumber,
                                    Color = runColor,
                                    X1 = cellX * 4 + start,
                                    X2 = cellX * 4 + x - 1,
                                    Y = cellY * 8 + y
                                });
                            }
                        }
                    }
                }
            }
        }
        return result;
    }

    public static void Validate(C128Conversion image) {
        if (image.Background < 0 || image.Background >= 16 || image.Pixels.Length != 32000)
            throw new Exception("Invalid converted image dimensions or background.");
        for (int cellY = 0; cellY < 25; cellY++) {
            for (int cellX = 0; cellX < 40; cellX++) {
                var seen = new bool[16];
                seen[image.Background] = true;
                int count = 1;
                for (int y = 0; y < 8; y++) {
                    for (int x = 0; x < 4; x++) {
                        int color = image.Pixels[(cellY * 8 + y) * Width + cellX * 4 + x];
                        if (color >= 16) throw new Exception("Invalid palette index.");
                        if (!seen[color]) { seen[color] = true; count++; }
                    }
                }
                if (count > 4) throw new Exception("A cell exceeds the four-color limit.");
            }
        }

        var rebuilt = new byte[Width * Height];
        for (int i = 0; i < rebuilt.Length; i++) rebuilt[i] = (byte)image.Background;
        foreach (var run in image.Runs) {
            if (run.Source < 1 || run.Source > 3 || run.Color < 0 || run.Color >= 16 ||
                run.X1 < 0 || run.X1 > run.X2 || run.X2 >= Width || run.Y < 0 || run.Y >= Height ||
                run.X1 / 4 != run.X2 / 4)
                throw new Exception("Invalid drawing run.");
            for (int x = run.X1; x <= run.X2; x++) rebuilt[run.Y * Width + x] = (byte)run.Color;
        }
        for (int i = 0; i < rebuilt.Length; i++)
            if (rebuilt[i] != image.Pixels[i]) throw new Exception("Drawing runs do not reproduce the converted pixels.");
    }
}
'@
    if ($isCorePowerShell) {
        $gdiplusAssembly = [Reflection.Assembly]::Load('System.Private.Windows.GdiPlus').Location
        $windowsCoreAssembly = [Reflection.Assembly]::Load('System.Private.Windows.Core').Location
        $primitivesAssembly = [Reflection.Assembly]::Load('System.Drawing.Primitives').Location
        $drawingReferences = @($drawingAssembly, $gdiplusAssembly, $windowsCoreAssembly, $primitivesAssembly, 'System.Collections')
    } else {
        $drawingReferences = @($drawingAssembly)
    }
    Add-Type -TypeDefinition $converterSource -ReferencedAssemblies $drawingReferences
}

$root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ViceRoot)
$palettePath = Join-Path $root 'C128\vice.vpl'
if (-not (Test-Path -LiteralPath $palettePath -PathType Leaf)) { throw "VICE palette not found: $palettePath" }
$palette = Read-VicePalette $palettePath

if ($SelfTest) {
    $colors = for ($i = 0; $i -lt 16; $i++) {
        [System.Drawing.Color]::FromArgb($palette[$i * 3], $palette[$i * 3 + 1], $palette[$i * 3 + 2])
    }
    $fixture = [System.Drawing.Bitmap]::new(160, 200)
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($fixture)
        try { $graphics.Clear($colors[0]) } finally { $graphics.Dispose() }
        $firstRow = @(0, 1, 2, 3)
        $secondRow = @(1, 2, 3, 1)
        for ($y = 0; $y -lt 8; $y++) {
            for ($x = 0; $x -lt 4; $x++) {
                $colorIndex = if ($y -eq 0) { $firstRow[$x] } elseif ($y -eq 1) { $secondRow[$x] } else { 0 }
                $fixture.SetPixel($x, $y, $colors[$colorIndex])
            }
        }
        $convertedFixture = [C128ImageConverter]::Convert($fixture, $palette)
        [C128ImageConverter]::Validate($convertedFixture)
        Assert-True ($convertedFixture.Background -eq 0) 'background selection'
        for ($y = 0; $y -lt 200; $y++) {
            for ($x = 0; $x -lt 160; $x++) {
                $expected = if ($x -lt 4 -and $y -eq 0) { $firstRow[$x] } elseif ($x -lt 4 -and $y -eq 1) { $secondRow[$x] } else { 0 }
                Assert-True ($convertedFixture.Pixels[$y * 160 + $x] -eq $expected) "exact-palette pixel $x,$y"
            }
        }
    } finally {
        $fixture.Dispose()
    }

    $baboonPath = Join-Path $PSScriptRoot 'baboon.png'
    if (Test-Path -LiteralPath $baboonPath -PathType Leaf) {
        $convertedBaboon = [C128ImageConverter]::Convert($baboonPath, $palette)
        [C128ImageConverter]::Validate($convertedBaboon)
        Write-Host "Self-test passed. baboon.png: $($convertedBaboon.Runs.Count) runs, background BASIC color $($convertedBaboon.Background + 1)."
    } else {
        Write-Host 'Self-test passed.'
    }
    return
}

if ($HostComPort.Equals($ViceComPort, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'HostComPort and ViceComPort must be opposite ends of the null-modem pair, not the same port.'
}
$png = (Resolve-Path -LiteralPath $PngPath).ProviderPath
$petcat = Join-Path $root 'bin\petcat.exe'
$x128 = Join-Path $root 'bin\x128.exe'
foreach ($file in @($petcat, $x128)) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "VICE executable not found: $file" }
}

Write-Host 'Converting image and optimizing 4x8 multicolor cells...'
$converted = [C128ImageConverter]::Convert($png, $palette)
[C128ImageConverter]::Validate($converted)
$background = $converted.Background + 1
Write-Host "Generated $($converted.Runs.Count) drawing runs; background BASIC color $background."

$tempDirectory = Join-Path ([IO.Path]::GetTempPath()) ('c128-png-' + [Guid]::NewGuid().ToString('N'))
$port = $null
try {
    $null = New-Item -ItemType Directory -Path $tempDirectory
    $basicPath = Join-Path $tempDirectory 'receiver.bas'
    $programPath = Join-Path $tempDirectory 'receiver.prg'
    $basic = @"
10 GRAPHIC 3,1:SCALE 0
20 COLOR 0,$background:COLOR 4,$background
30 OPEN 2,2,0,CHR$(10)+CHR$(0)
40 PRINT#2,"R";
50 DIM CO(3)
60 INPUT#2,S,C,A,B,Y
70 IF S<0 THEN PRINT#2,"D";:CLOSE 2:END
80 IF CO(S)<>C THEN COLOR S,C:CO(S)=C
90 IF A=B THEN DRAW S,A,Y
100 IF A<>B THEN DRAW S,A,Y TO B,Y
110 PRINT#2,"K";:GOTO 60
"@
    [IO.File]::WriteAllText($basicPath, $basic, [Text.Encoding]::ASCII)
    $petcatOutput = & $petcat -w70 -o $programPath -- $basicPath 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $programPath -PathType Leaf)) {
        throw "petcat failed: $petcatOutput"
    }

    $port = [IO.Ports.SerialPort]::new($HostComPort, 2400, [IO.Ports.Parity]::None, 8, [IO.Ports.StopBits]::One)
    $port.Handshake = [IO.Ports.Handshake]::None
    $port.Encoding = [Text.Encoding]::ASCII
    $port.ReadTimeout = 60000
    $port.WriteTimeout = 10000
    $port.Open()
    $port.DiscardInBuffer()

    $viceDevice = if ([int]$ViceComPort.Substring(3) -gt 9) { "\\.\$ViceComPort" } else { $ViceComPort }
    $viceArguments = @(
        '-40col', '-autostart', ('"{0}"' -f $programPath),
        '-userportdevice', '2', '-rsuserdev', '0', '-rsuserbaud', '2400',
        '-rsdev1', $viceDevice, '-rsdev1baud', '2400'
    )
    $null = Start-Process -FilePath $x128 -ArgumentList $viceArguments -WorkingDirectory (Split-Path $x128) -PassThru

    $response = $port.ReadChar()
    if ($response -ne [int][char]'R') { throw "Expected receiver ready response, got byte $response." }
    $port.ReadTimeout = 30000
    $bytesSent = 0
    for ($i = 0; $i -lt $converted.Runs.Count; $i++) {
        $run = $converted.Runs[$i]
        $record = '{0},{1},{2},{3},{4}' -f $run.Source, ($run.Color + 1), $run.X1, $run.X2, $run.Y
        $port.Write($record + "`r")
        $bytesSent += $record.Length + 1
        $response = $port.ReadChar()
        if ($response -ne [int][char]'K') { throw "Receiver returned byte $response for drawing record $($i + 1)." }
        if (($i % 100) -eq 0 -or $i -eq $converted.Runs.Count - 1) {
            Write-Progress -Activity 'Drawing PNG on Commodore 128' -Status "Run $($i + 1) of $($converted.Runs.Count)" -PercentComplete (($i + 1) * 100 / $converted.Runs.Count)
        }
    }
    $terminator = '-1,0,0,0,0'
    $port.Write($terminator + "`r")
    $bytesSent += $terminator.Length + 1
    $response = $port.ReadChar()
    if ($response -ne [int][char]'D') { throw "Expected receiver done response, got byte $response." }
    Write-Progress -Activity 'Drawing PNG on Commodore 128' -Completed
    Write-Host "Done: $($converted.Runs.Count) runs, $bytesSent bytes sent. VICE remains open."
} finally {
    if ($null -ne $port) {
        if ($port.IsOpen) { $port.Close() }
        $port.Dispose()
    }
    if (Test-Path -LiteralPath $tempDirectory) {
        Remove-Item -LiteralPath $tempDirectory -Recurse -Force
    }
}
