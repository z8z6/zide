# Optional Windows maintainer tool. The source PNG already includes optical padding.
# The editor embeds a single ICO and does not use System.Drawing at runtime.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName PresentationCore
$sizes = @(16, 20, 24, 28, 32, 36, 40, 44, 48, 56, 60, 64, 72, 80, 96, 128, 256)

function Get-IconFrame([Drawing.Image]$Source, [int]$Size, [switch]$Shell) {
    $image = [Drawing.Bitmap]::new($Size, $Size, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [Drawing.Graphics]::FromImage($image)
    $bytes = [IO.MemoryStream]::new()
    try {
        $graphics.CompositingMode = 'SourceCopy'
        $graphics.InterpolationMode = 'HighQualityBicubic'
        $graphics.PixelOffsetMode = 'HighQuality'
        if ($Shell) {
            # Windows controls the taskbar slot. Trim only the transparent
            # part of this logo's optical padding for the shell frames.
            $dst = [Drawing.Rectangle]::new(0, 0, $Size, $Size)
            $unit = $Source.Width
            $graphics.DrawImage($Source, $dst, [single]($unit * 0.040), [single]($unit * 0.044),
                [single]($unit * 0.906), [single]($unit * 0.906), [Drawing.GraphicsUnit]::Pixel)
        } else {
            $graphics.DrawImage($Source, 0, 0, $Size, $Size)
        }
        $image.Save($bytes, [Drawing.Imaging.ImageFormat]::Png)
        return ,$bytes.ToArray()
    } finally {
        $bytes.Dispose()
        $graphics.Dispose()
        $image.Dispose()
    }
}

function Write-AppIcon([IO.FileInfo]$Source) {
    $original = [Drawing.Image]::FromFile($Source.FullName)
    $frames = [Collections.Generic.List[byte[]]]::new()
    try {
        if ($original.Width -ne $original.Height -or $original.Width -lt 256 -or
            ![Drawing.Image]::IsAlphaPixelFormat($original.PixelFormat)) {
            throw "Expected a square transparent image of at least 256px in $Source"
        }
        foreach ($size in $sizes) { $frames.Add((Get-IconFrame $original $size -Shell)) }
        $titleFrame = Get-IconFrame $original 64
    } finally { $original.Dispose() }

    $buffer = [IO.MemoryStream]::new()
    $writer = [IO.BinaryWriter]::new($buffer)
    try {
        # ICONDIR followed by one 16-byte ICONDIRENTRY per PNG.
        $writer.Write([uint16]0)
        $writer.Write([uint16]1)
        $writer.Write([uint16]$frames.Count)
        $offset = 6 + 16 * $frames.Count
        for ($i = 0; $i -lt $frames.Count; $i++) {
            $dimension = [byte]($sizes[$i] % 256)
            $writer.Write($dimension)
            $writer.Write($dimension)
            $writer.Write([uint16]0)
            $writer.Write([uint16]1)
            $writer.Write([uint16]32)
            $writer.Write([uint32]$frames[$i].Length)
            $writer.Write([uint32]$offset)
            $offset += $frames[$i].Length
        }
        foreach ($frame in $frames) { $writer.Write($frame) }
        $writer.Flush()
        $path = [IO.Path]::ChangeExtension($Source.FullName, 'ico')
        [IO.File]::WriteAllBytes($path, $buffer.ToArray())
        # The Vulkan title bar and welcome page retain the original padding.
        $stream = [IO.MemoryStream]::new($titleFrame)
        try {
            $frame = [Windows.Media.Imaging.BitmapFrame]::Create($stream)
            $bitmap = [Windows.Media.Imaging.FormatConvertedBitmap]::new(
                $frame, [Windows.Media.PixelFormats]::Pbgra32, $null, 0)
            $pixels = [byte[]]::new(64 * 64 * 4)
            $bitmap.CopyPixels($pixels, 64 * 4, 0)
            [IO.File]::WriteAllBytes([IO.Path]::ChangeExtension($path, 'bgra'), $pixels)
        } finally { $stream.Dispose() }
        Write-Output "$path ($($frames.Count) sizes and title bar)"
    } finally {
        $writer.Dispose()
        $buffer.Dispose()
    }
}

Write-AppIcon (Get-Item -LiteralPath "$PSScriptRoot/../assets/icons/zide.png")
