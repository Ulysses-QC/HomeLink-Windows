param(
    [Parameter(Mandatory)] [string]$Path,
    [switch]$Gateway
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

function New-Frame([int]$Size) {
    $image = [Drawing.Bitmap]::new($Size, $Size)
    $canvas = [Drawing.Graphics]::FromImage($image)
    $box = [Drawing.Drawing2D.GraphicsPath]::new()
    $brush = [Drawing.Drawing2D.LinearGradientBrush]::new(
        [Drawing.Rectangle]::new(0, 0, 64, 64),
        [Drawing.Color]::FromArgb(14, 163, 181),
        [Drawing.Color]::FromArgb(17, 71, 166), 65)
    $pen = [Drawing.Pen]::new([Drawing.Color]::White, 6)
    $buffer = [IO.MemoryStream]::new()
    try {
        $canvas.SmoothingMode = 'AntiAlias'
        $canvas.ScaleTransform($Size / 64.0, $Size / 64.0)
        $box.AddArc(1, 1, 28, 28, 180, 90)
        $box.AddArc(35, 1, 28, 28, 270, 90)
        $box.AddArc(35, 35, 28, 28, 0, 90)
        $box.AddArc(1, 35, 28, 28, 90, 90)
        $box.CloseFigure()
        $canvas.FillPath($brush, $box)

        $pen.LineJoin = $pen.StartCap = $pen.EndCap = 'Round'
        $canvas.DrawLines($pen, [Drawing.Point[]]@(
            [Drawing.Point]::new(10, 28), [Drawing.Point]::new(32, 11), [Drawing.Point]::new(54, 28)
        ))
        if ($Gateway) {
            $canvas.DrawArc($pen, 11, 28, 42, 42, 228, 84)
            $pen.Width = 5
            $canvas.DrawArc($pen, 21, 38, 22, 22, 228, 84)
            $canvas.FillEllipse([Drawing.Brushes]::White, 28, 45, 8, 8)
        } else {
            $canvas.DrawRectangle($pen, 17, 28, 30, 17)
            $canvas.DrawLine($pen, 32, 45, 32, 53)
            $canvas.DrawLine($pen, 24, 53, 40, 53)
        }
        $image.Save($buffer, [Drawing.Imaging.ImageFormat]::Png)
        return ,$buffer.ToArray()
    } finally {
        foreach ($resource in $buffer, $pen, $brush, $box, $canvas, $image) { $resource.Dispose() }
    }
}

# An ICO directory followed by PNG images, with 0 representing a 256-pixel side.
$sizes = @(16, 20, 24, 32, 40, 48, 64, 96, 128, 256)
$frames = foreach ($size in $sizes) { New-Frame $size }
$writer = [IO.BinaryWriter]::new([IO.File]::Create($Path))
try {
    $writer.Write([uint16]0)
    $writer.Write([uint16]1)
    $writer.Write([uint16]$sizes.Length)
    $offset = 6 + 16 * $sizes.Length
    for ($i = 0; $i -lt $sizes.Length; $i++) {
        $side = $sizes[$i] % 256
        $writer.Write([byte[]]@($side, $side, 0, 0))
        $writer.Write([uint16]1)
        $writer.Write([uint16]32)
        $writer.Write([int]$frames[$i].Length)
        $writer.Write([int]$offset)
        $offset += $frames[$i].Length
    }
    foreach ($frame in $frames) { $writer.Write([byte[]]$frame) }
} finally {
    $writer.Dispose()
}
