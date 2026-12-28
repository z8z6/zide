# Optional maintainer tool. The checked-in icons are ready to embed, even offline.
# Supply the original files listed in ui/src/components/languages/README.md.
param(
    [string]$Source = "$PSScriptRoot/../.zig-cache/official-logos",
    [string]$Language
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationCore
$destination = "$PSScriptRoot/../ui/src/components/languages"
New-Item -ItemType Directory -Force -Path $destination | Out-Null

# These specific SVGs contain only filled paths and polygons. Ignore
# external declarations and resolve no external data during conversion.
function Read-LogoDrawing([string]$Path) {
    $document = [xml]::new()
    $document.XmlResolver = $null
    $document.LoadXml(([IO.File]::ReadAllText($Path) -replace '<!DOCTYPE[^>]+>', ''))
    $box = $document.DocumentElement.viewBox.Split(' ')
    $visual = [Windows.Media.DrawingVisual]::new()
    $context = $visual.RenderOpen()
    $scale = 256 / [Math]::Max([double]$box[2], [double]$box[3])
    $context.PushTransform([Windows.Media.MatrixTransform]::new($scale,0,0,$scale,(256-$scale*$box[2])/2,(256-$scale*$box[3])/2))
    foreach ($node in $document.SelectNodes('//*[local-name()="path" or local-name()="polygon"]')) {
        $fill = $node.SelectSingleNode('ancestor-or-self::*[@fill][1]').fill
        $pathData = if ($node.LocalName -eq 'path') { $node.d } else { 'M' + $node.points + 'Z' }
        $context.DrawGeometry([Windows.Media.Brush]$fill, $null, [Windows.Media.Geometry]::Parse($pathData))
    }
    $context.Close()
    $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new(256,256,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($visual)
    return $bitmap
}

function Write-LanguageIcon([string]$Name, [string]$SourceFile, [string]$Digest) {
    if ($Language -and $Name -ne $Language) { return }
    $directory = if ($Name -eq "c") { $destination } else { $Source }
    $file = (Resolve-Path -LiteralPath "$directory/$SourceFile").Path
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $Digest) {
        throw "Unexpected version of $SourceFile. Verify the original and its terms before updating."
    }
    $image = if ($file.EndsWith('.svg')) {
        Read-LogoDrawing $file
    } else {
        [Windows.Media.Imaging.BitmapDecoder]::Create([uri]$file,'None','OnLoad').Frames[0]
    }
    # Ignore the empty margin in Go's print asset. Maven's leaf is the
    # compact symbol embedded in the full Apache Maven wordmark.
    if ($Name -eq "go") {
        $image = [Windows.Media.Imaging.CroppedBitmap]::new($image, [Windows.Int32Rect]::new(102,322,860,326))
    } elseif ($Name -eq "maven") {
        $image = [Windows.Media.Imaging.CroppedBitmap]::new($image, [Windows.Int32Rect]::new(591,0,161,256))
    }
    $side = 64
    $scale = $side / [Math]::Max($image.PixelWidth, $image.PixelHeight)
    $w = $image.PixelWidth * $scale
    $h = $image.PixelHeight * $scale
    $visual = [Windows.Media.DrawingVisual]::new()
    [Windows.Media.RenderOptions]::SetBitmapScalingMode($visual, 'HighQuality')
    $context = $visual.RenderOpen()
    # Keep the black strokes of the YAML logo legible on a dark title bar.
    if ($Name -eq "yaml") {
        $context.DrawRoundedRectangle([Windows.Media.Brushes]::White, $null, [Windows.Rect]::new(0, 0, $side, $side), 6, 6)
        $w *= 0.88
        $h *= 0.88
    }
    $context.DrawImage($image, [Windows.Rect]::new(($side-$w)/2,($side-$h)/2,$w,$h))
    if ($Name -eq "java") {
        # The cup and steam are centred at (128,125) in the 256px source.
        # Zoom the interior only, leaving the rounded tile and shadow in place.
        $zoom = 1.30
        $cx = $side / 2
        $cy = $side * 125 / 256
        $inner = [Windows.Rect]::new(6, 4, 52, 54)
        $context.PushClip([Windows.Media.RectangleGeometry]::new($inner, 12, 12))
        $context.DrawImage($image, [Windows.Rect]::new($cx * (1-$zoom), $cy * (1-$zoom), $w * $zoom, $h * $zoom))
        $context.Pop()
    }
    $context.Close()
    $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new($side,$side,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($visual)
    $pixels = [byte[]]::new($side * $side * 4)
    $bitmap.CopyPixels($pixels, $side * 4, 0)
    # Rust is distributed as black artwork on white. Store it as a mask
    # so either theme can select the contrasting monochrome mark.
    if ($Name -eq "rust") {
        for ($i = 0; $i -lt $pixels.Length; $i += 4) {
            $cover = [byte](255 - $pixels[$i])
            for ($j = 0; $j -lt 4; $j++) { $pixels[$i+$j] = $cover }
        }
    }
    [IO.File]::WriteAllBytes("$destination/$Name.bgra", $pixels)
}
Write-LanguageIcon c      'c.svg'      (Get-FileHash "$destination/c.svg").Hash
Write-LanguageIcon cpp    'cpp.svg'    '7A16311BF5DF3B6EC7E4F307D8A2EA339FBF8F03B68590A5372E4DE72FC587C6'
Write-LanguageIcon zig    'zig.svg'    'ECC0A34FA5F753E5BB1730F97DEA337B6DF2722B59AA52696EA90E2EA6E45ED4'
Write-LanguageIcon python 'python.ico' '39A32ED052EC937B46C40AFCC3B87B98ECF2526CF8B6E2CD1698A8B4CD9A6E39'
Write-LanguageIcon java   'java_22523.png' '0E938B2171ABCCAA0DB537222901A6CCDB40F9145C0C418D920DA902F9694CBA'
Write-LanguageIcon xml      'xml.png' '72120890A43F0C1BFAC59E43B7E190435B257E75AED9D36750B4EA123DD12D2C'
Write-LanguageIcon json     'json.gif' '0F86C80CE5FA855C9E3E0B08ACCF5080DB4D78993C9F5710C3A10F104B2FF94F'
Write-LanguageIcon toml     'toml.png' 'CA62E277A5635F1C464C7CE443D353483903B60FE1A3E09121188466A937193D'
Write-LanguageIcon markdown 'markdown.png' '7C1F1474A8FA8500DD956B6D4B3281A63D8F63018F975CC0675283E64BADCB9B'
Write-LanguageIcon html     'html.png' '5F74F606BE401F5B59DAA21663ECB6CE4798B21D669EB6AAC37D3B814EC5AA3A'
Write-LanguageIcon css      'css.svg' '28DCEB38651B6D3D43119BAE6F56DC6DD76415CFEDD4A718AFCD61FC7BEC8BA3'
Write-LanguageIcon cmake    'cmake.png' '5654BAE1FB133A85DC100244E5D2976F863540518DB81C7FAB2A5FFF877D1800'
Write-LanguageIcon yaml     'yaml.png' '1FAE257E8C1293DDB50F18D2E3A8BA88A1DAD700477610E2D2BBB9F92C608EB1'
Write-LanguageIcon go         'go.png'         'F6F7AB8A06282E6A0617B7D91E14E3221DA2EEA536B6483625D9A38D2C0C3B48'
Write-LanguageIcon rust       'rust.png'       '2C6257567A5A77975AF9286E352C416FB8DA20709D02EB0DC7A2B524C0D858DC'
Write-LanguageIcon csharp     'csharp.png'     '6F3C3283C922FE61789F5C9F210E31AC7BA7C5214437756BDCC5B3763C31D788'
Write-LanguageIcon powershell 'powershell.png' 'AB09C050A04360AD1D8C4CA38BA50533BC569E61A0DC5870129B9A97B87C729F'
Write-LanguageIcon typescript 'typescript.png' '9978BE55ACA635271B3DB535341A88C4E48E5B6A0141E9BF9090034A9F67C376'
Write-LanguageIcon gradle     'gradle.png'     'CE1FE30A2516BF6D5B4F513323FA2FAD8925F31D7EA7217AE405186C6A9008DE'
Write-LanguageIcon maven      'maven.png'      'EA1B8A6F87442B37D7EE178ADEAC604092CC55AA4FAC390DF3C67B9215B88402'
Write-LanguageIcon mlir       'mlir.png'       '49A1F38745F509AC521A5F6B763118BD7F5B2B81423E9DBF0E061B8C4E82C786'
Write-LanguageIcon mir        'mir.png'        'CAFC9A66A88181E55F30D1E523E3DB5787C607C72AD268A8CD9E9778AB8EBE96'
Write-LanguageIcon llvm_ir    'llvm_ir.png'    'A7E44644FF8BF70211B502176A775194357CC55F8967ABB1DFE11695797236C4'
