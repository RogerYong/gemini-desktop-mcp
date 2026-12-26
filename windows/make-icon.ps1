Add-Type -AssemblyName System.Drawing

function New-IconPng([int]$sz) {
    $bmp = New-Object System.Drawing.Bitmap($sz, $sz)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.Clear([System.Drawing.Color]::Transparent)

    $pad = [float]($sz * 0.06)
    $w = [float]($sz - $pad * 2)
    $r = [float]($sz * 0.22)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $path.AddArc($pad, $pad, $d, $d, 180, 90)
    $path.AddArc($pad + $w - $d, $pad, $d, $d, 270, 90)
    $path.AddArc($pad + $w - $d, $pad + $w - $d, $d, $d, 0, 90)
    $path.AddArc($pad, $pad + $w - $d, $d, $d, 90, 90)
    $path.CloseFigure()

    $grad = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        (New-Object System.Drawing.PointF(0, 0)),
        (New-Object System.Drawing.PointF($sz, $sz)),
        [System.Drawing.Color]::FromArgb(255, 28, 35, 48),
        [System.Drawing.Color]::FromArgb(255, 16, 20, 29)
    )
    $g.FillPath($grad, $path)

    $borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(160, 52, 211, 153), [float][Math]::Max(1, $sz * 0.035))
    $g.DrawPath($borderPen, $path)

    # Three-node MCP bridge emblem
    $cx = [float]($sz * 0.5)
    $pTop = New-Object System.Drawing.PointF($cx, [float]($sz * 0.26))
    $pLeft = New-Object System.Drawing.PointF([float]($sz * 0.28), [float]($sz * 0.68))
    $pRight = New-Object System.Drawing.PointF([float]($sz * 0.72), [float]($sz * 0.68))

    $linePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(225, 56, 189, 248), [float][Math]::Max(1.4, $sz * 0.06))
    $linePen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
    $linePen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
    $g.DrawLine($linePen, $pTop, $pLeft)
    $g.DrawLine($linePen, $pTop, $pRight)
    $g.DrawLine($linePen, $pLeft, $pRight)

    $nodeBrushGreen = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 52, 211, 153))
    $nodeBrushBlue  = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 56, 189, 248))
    $nodeBrushLight = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 224, 242, 254))
    $nr = [float]($sz * 0.095)
    foreach ($item in @(@($pTop, $nodeBrushGreen), @($pLeft, $nodeBrushBlue), @($pRight, $nodeBrushLight))) {
        $pt = $item[0]; $br = $item[1]
        $g.FillEllipse($br, $pt.X - $nr, $pt.Y - $nr, $nr * 2, $nr * 2)
    }

    $cr = [float]($sz * 0.045)
    $cy = [float]($sz * 0.52)
    $coreBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(240, 52, 211, 153))
    $g.FillEllipse($coreBrush, $cx - $cr, $cy - $cr, $cr * 2, $cr * 2)

    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose(); $grad.Dispose(); $borderPen.Dispose(); $linePen.Dispose()
    $nodeBrushGreen.Dispose(); $nodeBrushBlue.Dispose(); $nodeBrushLight.Dispose(); $coreBrush.Dispose()
    return ,$ms.ToArray()
}

$sizes = @(16, 32, 48, 64, 256)
$pngs = @()
foreach ($s in $sizes) { $pngs += ,(New-IconPng $s) }

$outPath = 'C:\mcp\mcp_control.ico'
$fs = [System.IO.File]::Create($outPath)
$bw = New-Object System.IO.BinaryWriter($fs)
$bw.Write([uint16]0)
$bw.Write([uint16]1)
$bw.Write([uint16]$sizes.Count)

$offset = 6 + (16 * $sizes.Count)
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $s = $sizes[$i]
    $b = $pngs[$i]
    $dim = 0
    if ($s -ne 256) { $dim = $s }
    $bw.Write([byte]$dim)
    $bw.Write([byte]$dim)
    $bw.Write([byte]0)
    $bw.Write([byte]0)
    $bw.Write([uint16]1)
    $bw.Write([uint16]32)
    $bw.Write([uint32]$b.Length)
    $bw.Write([uint32]$offset)
    $offset += $b.Length
}
for ($i = 0; $i -lt $pngs.Count; $i++) { $bw.Write([byte[]]$pngs[$i]) }
$bw.Close(); $fs.Close()
Write-Host ("ICO_CREATED=" + (Get-Item $outPath).Length)
