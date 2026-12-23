param(
    [string]$OutputPath = (Join-Path $PSScriptRoot "..\windows\src\OpenListDrive.App\Assets\OpenListDrive.ico")
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Drawing

function New-RoundedRectPath {
    param([float]$X, [float]$Y, [float]$W, [float]$H, [float]$R)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [Math]::Max(1.0, $R * 2.0)
    $path.AddArc($X, $Y, $d, $d, 180, 90)
    $path.AddArc($X + $W - $d, $Y, $d, $d, 270, 90)
    $path.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, 0, 90)
    $path.AddArc($X, $Y + $H - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function Render-IconPngBytes {
    param([int]$Size)

    # Render at 2x supersampling for crisp edges at small sizes (16/24/32)
    $scale = if ($Size -le 64) { 4 } else { 2 }
    $canvasSize = $Size * $scale
    $hiBmp = New-Object System.Drawing.Bitmap($canvasSize, $canvasSize, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($hiBmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.Clear([System.Drawing.Color]::Transparent)

        $s = [float]$canvasSize
        $inset = $s * 0.06
        $w = $s - ($inset * 2.0)
        $h = $w
        $radius = $w * 0.225

        $bgPath = New-RoundedRectPath -X $inset -Y $inset -W $w -H $h -R $radius
        try {
            # Deep vibrant blue gradient matching macOS generate_icon.swift
            $topColor = [System.Drawing.Color]::FromArgb(255, 23, 122, 250)
            $botColor = [System.Drawing.Color]::FromArgb(255, 10, 56, 168)
            $midX = [float]($s / 2.0)
            $gradBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                (New-Object System.Drawing.PointF($midX, [float]$inset)),
                (New-Object System.Drawing.PointF($midX, [float]($inset + $h))),
                $topColor,
                $botColor
            )
            try {
                $g.FillPath($gradBrush, $bgPath)
            } finally { $gradBrush.Dispose() }

            # Subtle top sheen clipped to rounded rect
            $state = $g.Save()
            $g.SetClip($bgPath)
            $sheenRect = New-Object System.Drawing.RectangleF($inset, $inset, $w, $h * 0.50)
            $sheenBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                (New-Object System.Drawing.PointF($midX, [float]$inset)),
                (New-Object System.Drawing.PointF($midX, [float]($inset + $h * 0.50))),
                ([System.Drawing.Color]::FromArgb(62, 255, 255, 255)),
                ([System.Drawing.Color]::FromArgb(0, 255, 255, 255))
            )
            try {
                $g.FillRectangle($sheenBrush, $sheenRect)
            } finally { $sheenBrush.Dispose() }
            $g.Restore($state)

            # Subtle outer rim highlight
            $rimPen = New-Object System.Drawing.Pen(([System.Drawing.Color]::FromArgb(78, 255, 255, 255)), [Math]::Max(1.0, $s * 0.015))
            try {
                $g.DrawPath($rimPen, $bgPath)
            } finally { $rimPen.Dispose() }
        } finally { $bgPath.Dispose() }

        # Note: macOS CoreGraphics Y=0 is bottom; GDI+ Y=0 is top -> flip vertical positions
        $cloudBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(248, 255, 255, 255))
        try {
            $cloudW = $s * 0.56
            $cloudBaseH = $s * 0.155
            $cloudBaseY = $s * 0.465
            $basePath = New-RoundedRectPath -X (($s - $cloudW) / 2.0) -Y $cloudBaseY -W $cloudW -H $cloudBaseH -R ($cloudBaseH / 2.0)
            try {
                $g.FillPath($cloudBrush, $basePath)
            } finally { $basePath.Dispose() }

            # Three overlapping cloud lobes (mirrored from macOS generate_icon.swift)
            $g.FillEllipse($cloudBrush, [float]($s * 0.24), [float]($s * 0.33), [float]($s * 0.24), [float]($s * 0.24))
            $g.FillEllipse($cloudBrush, [float]($s * 0.395), [float]($s * 0.22), [float]($s * 0.315), [float]($s * 0.315))
            $g.FillEllipse($cloudBrush, [float]($s * 0.555), [float]($s * 0.365), [float]($s * 0.21), [float]($s * 0.21))
        } finally { $cloudBrush.Dispose() }

        # Drive accent bar under the cloud
        $barW = $s * 0.44
        $barH = $s * 0.072
        $barY = $s * 0.695
        $barPath = New-RoundedRectPath -X (($s - $barW) / 2.0) -Y $barY -W $barW -H $barH -R ($barH / 2.0)
        $barBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(240, 184, 230, 255))
        try {
            $g.FillPath($barBrush, $barPath)
        } finally {
            $barBrush.Dispose()
            $barPath.Dispose()
        }
    } finally {
        $g.Dispose()
    }

    $outBmp = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $og = [System.Drawing.Graphics]::FromImage($outBmp)
    try {
        $og.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $og.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $og.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $og.Clear([System.Drawing.Color]::Transparent)
        $og.DrawImage($hiBmp, 0, 0, $Size, $Size)
    } finally {
        $og.Dispose()
        $hiBmp.Dispose()
    }

    $ms = New-Object System.IO.MemoryStream
    try {
        $outBmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $bytes = $ms.ToArray()
        return ,$bytes
    } finally {
        $ms.Dispose()
        $outBmp.Dispose()
    }
}

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$frames = New-Object 'System.Collections.Generic.List[object]'
foreach ($sz in $sizes) {
    [byte[]]$png = Render-IconPngBytes -Size $sz
    if ($png.Length -lt 100) { throw "Invalid PNG length ($($png.Length)) for size $sz" }
    $frames.Add([PSCustomObject]@{ Size = $sz; Bytes = $png })
}

$outDir = Split-Path -Parent $OutputPath
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

$fs = [System.IO.File]::Create($OutputPath)
$bw = New-Object System.IO.BinaryWriter($fs)
try {
    # ICONDIR header (6 bytes)
    $bw.Write([UInt16]0)             # Reserved
    $bw.Write([UInt16]1)             # Type = 1 (ICO)
    $bw.Write([UInt16]$frames.Count) # Image count

    # Directory entries (16 bytes each)
    $offset = 6 + (16 * $frames.Count)
    foreach ($f in $frames) {
        $dimByte = if ($f.Size -ge 256) { [byte]0 } else { [byte]$f.Size }
        $bw.Write($dimByte)            # Width (0 means 256)
        $bw.Write($dimByte)            # Height (0 means 256)
        $bw.Write([byte]0)             # Color count
        $bw.Write([byte]0)             # Reserved
        $bw.Write([UInt16]1)           # Color planes
        $bw.Write([UInt16]32)          # Bits per pixel
        $bw.Write([UInt32]$f.Bytes.Length)
        $bw.Write([UInt32]$offset)
        $offset += $f.Bytes.Length
    }

    # PNG payloads
    foreach ($f in $frames) {
        $bw.Write([byte[]]$f.Bytes)
    }
} finally {
    $bw.Dispose()
    $fs.Dispose()
}

$len = (Get-Item $OutputPath).Length
Write-Host "Generated Windows ICO ($len bytes, $($frames.Count) sizes: $($sizes -join ',')) -> $OutputPath"
