# Agent Task Monitor — 黑白配色图标生成器
# 产出 app.ico（多尺寸 PNG 条目）：白色圆角方块 + 黑色对勾 + 极淡描边。
# 用法：powershell -NoProfile -File make-icon.ps1

Add-Type -AssemblyName System.Drawing

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$out  = Join-Path $root 'app.ico'
$sizes = @(16, 20, 24, 32, 40, 48, 64, 128, 256)

$white  = [System.Drawing.Color]::FromArgb(255, 255, 255, 255)
$rimCol = [System.Drawing.Color]::FromArgb(255, 212, 212, 212)
$inkCol = [System.Drawing.Color]::FromArgb(255, 17, 17, 17)

function New-IconPng {
    param([int]$Size)

    $s = [double]$Size
    $bmp = [System.Drawing.Bitmap]::new($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)

    $pad = $s * 0.04
    $rect = [System.Drawing.RectangleF]::new($pad, $pad, ($s - 2 * $pad), ($s - 2 * $pad))
    $r = $s * 0.22
    $d = 2 * $r

    $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
    $path.AddArc($rect.X, $rect.Y, $d, $d, 180, 90)
    $path.AddArc(($rect.Right - $d), $rect.Y, $d, $d, 270, 90)
    $path.AddArc(($rect.Right - $d), ($rect.Bottom - $d), $d, $d, 0, 90)
    $path.AddArc($rect.X, ($rect.Bottom - $d), $d, $d, 90, 90)
    $path.CloseFigure()

    $whiteBrush = [System.Drawing.SolidBrush]::new($white)
    $g.FillPath($whiteBrush, $path)

    $rimPen = [System.Drawing.Pen]::new($rimCol, ([Math]::Max(1.0, $s * 0.012)))
    $g.DrawPath($rimPen, $path)

    if ($Size -ge 24) {
        $pen = [System.Drawing.Pen]::new($inkCol, ($s * 0.095))
        $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        $pts = [System.Drawing.PointF[]]@(
            [System.Drawing.PointF]::new(($s * 0.27), ($s * 0.52)),
            [System.Drawing.PointF]::new(($s * 0.43), ($s * 0.68)),
            [System.Drawing.PointF]::new(($s * 0.74), ($s * 0.33))
        )
        $g.DrawLines($pen, $pts)
        $pen.Dispose()
    }
    else {
        $pen = [System.Drawing.Pen]::new($inkCol, ($s * 0.16))
        $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pts = [System.Drawing.PointF[]]@(
            [System.Drawing.PointF]::new(($s * 0.28), ($s * 0.53)),
            [System.Drawing.PointF]::new(($s * 0.44), ($s * 0.69)),
            [System.Drawing.PointF]::new(($s * 0.73), ($s * 0.34))
        )
        $g.DrawLines($pen, $pts)
        $pen.Dispose()
    }

    $whiteBrush.Dispose()
    $rimPen.Dispose()
    $path.Dispose()
    $g.Dispose()

    $ms = [System.IO.MemoryStream]::new()
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    $bytes = $ms.ToArray()
    $ms.Dispose()
    return ,$bytes
}

$pngs = @{}
foreach ($sz in $sizes) { $pngs[$sz] = New-IconPng -Size $sz }

# 组装 ICO：目录 + PNG 负载（Vista+ 支持 PNG 条目）
if (Test-Path $out) { Remove-Item $out -Force }
$fs = [System.IO.File]::Create($out)
$bw = [System.IO.BinaryWriter]::new($fs)
try {
    $bw.Write([UInt16]0)
    $bw.Write([UInt16]1)
    $bw.Write([UInt16]$sizes.Count)

    $offset = 6 + 16 * $sizes.Count
    foreach ($sz in $sizes) {
        $len = $pngs[$sz].Length
        $b = if ($sz -ge 256) { 0 } else { $sz }
        $bw.Write([byte]$b)
        $bw.Write([byte]$b)
        $bw.Write([byte]0)
        $bw.Write([byte]0)
        $bw.Write([UInt16]1)
        $bw.Write([UInt16]32)
        $bw.Write([UInt32]$len)
        $bw.Write([UInt32]$offset)
        $offset += $len
    }
    foreach ($sz in $sizes) { $bw.Write($pngs[$sz]) }
}
finally {
    $bw.Dispose(); $fs.Dispose()
}

$preview = Join-Path $env:TEMP 'icon-preview-256.png'
[System.IO.File]::WriteAllBytes($preview, $pngs[256])
Write-Output ("icon: {0} ({1} bytes)" -f $out, (Get-Item $out).Length)
Write-Output ("preview: {0}" -f $preview)
