<#
.SYNOPSIS
  Draws Burrow's icons (a burrow entrance on a rounded square) and writes
  multi-size .ico files:
    windows\runner\resources\app_icon.ico   app + installer icon
    assets\tray\tray_on.ico                 notification area, connected
    assets\tray\tray_off.ico                notification area, not connected
  Run from the repo root: powershell -ExecutionPolicy Bypass -File tool\make_icons.ps1
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)

function New-RoundedRect([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
  $p = New-Object System.Drawing.Drawing2D.GraphicsPath
  $d = $r * 2
  $p.AddArc($x, $y, $d, $d, 180, 90)
  $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
  $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
  $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
  $p.CloseFigure()
  return $p
}

function New-IconBitmap([int]$size, [System.Drawing.Color]$bg, [System.Drawing.Color]$fg, [bool]$dot) {
  $bmp = New-Object System.Drawing.Bitmap $size, $size, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = 'AntiAlias'
  $g.PixelOffsetMode = 'HighQuality'
  $g.Clear([System.Drawing.Color]::Transparent)
  $s = [float]$size
  $pad = [Math]::Max(0.5, $s * 0.03)
  $rect = New-RoundedRect $pad $pad ($s - 2 * $pad) ($s - 2 * $pad) ($s * 0.24)
  $g.FillPath((New-Object System.Drawing.SolidBrush $bg), $rect)
  # Ground line and the arched entrance.
  $ground = $s * 0.74
  $w = $s * 0.56
  $h = $s * 0.40
  $x = ($s - $w) / 2
  $arch = New-Object System.Drawing.Drawing2D.GraphicsPath
  $arch.AddArc($x, $ground - $h, $w, $w, 180, 180)
  $arch.AddLine($x + $w, $ground - $h + $w / 2, $x + $w, $ground)
  $arch.AddLine($x + $w, $ground, $x, $ground)
  $arch.CloseFigure()
  $g.FillPath((New-Object System.Drawing.SolidBrush $fg), $arch)
  if ($dot) {
    $r = $s * 0.13
    $g.FillEllipse((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 63, 125, 88))), ($s / 2 - $r), ($ground - $h * 0.55 - $r / 2), (2 * $r), (2 * $r))
  }
  $g.Dispose()
  return $bmp
}

function Write-Ico([string]$path, [int[]]$sizes, [System.Drawing.Color]$bg, [System.Drawing.Color]$fg, [bool]$dot) {
  $images = foreach ($sz in $sizes) {
    $bmp = New-IconBitmap $sz $bg $fg $dot
    $ms = New-Object System.IO.MemoryStream
    if ($sz -ge 256) {
      # PNG for the large entry (what Windows expects at 256 px).
      $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    } else {
      # Classic DIB entry: BITMAPINFOHEADER (double height), bottom-up BGRA
      # rows, then an all-zero AND mask (alpha does the masking).
      $w = New-Object System.IO.BinaryWriter $ms
      $w.Write([UInt32]40); $w.Write([Int32]$sz); $w.Write([Int32]($sz * 2))
      $w.Write([UInt16]1); $w.Write([UInt16]32); $w.Write([UInt32]0)
      $w.Write([UInt32]($sz * $sz * 4)); $w.Write([Int32]0); $w.Write([Int32]0)
      $w.Write([UInt32]0); $w.Write([UInt32]0)
      for ($y = $sz - 1; $y -ge 0; $y--) {
        for ($x = 0; $x -lt $sz; $x++) {
          $c = $bmp.GetPixel($x, $y)
          $w.Write([Byte]$c.B); $w.Write([Byte]$c.G); $w.Write([Byte]$c.R); $w.Write([Byte]$c.A)
        }
      }
      $maskRow = [Math]::Ceiling($sz / 32) * 4
      $w.Write((New-Object byte[] ($maskRow * $sz)))
      $w.Flush()
    }
    $bmp.Dispose()
    , @($sz, $ms.ToArray())
  }
  $out = New-Object System.IO.MemoryStream
  $bw = New-Object System.IO.BinaryWriter $out
  $bw.Write([UInt16]0); $bw.Write([UInt16]1); $bw.Write([UInt16]$images.Count)
  $offset = 6 + 16 * $images.Count
  foreach ($img in $images) {
    $sz = $img[0]; $data = $img[1]
    $dim = if ($sz -ge 256) { 0 } else { $sz }
    $bw.Write([Byte]$dim); $bw.Write([Byte]$dim); $bw.Write([Byte]0); $bw.Write([Byte]0)
    $bw.Write([UInt16]1); $bw.Write([UInt16]32)
    $bw.Write([UInt32]$data.Length); $bw.Write([UInt32]$offset)
    $offset += $data.Length
  }
  foreach ($img in $images) { $bw.Write([byte[]]$img[1]) }
  $bw.Flush()
  New-Item -ItemType Directory -Force (Split-Path -Parent $path) | Out-Null
  [System.IO.File]::WriteAllBytes($path, $out.ToArray())
  Write-Host "wrote $path"
}

$moss = [System.Drawing.Color]::FromArgb(255, 63, 125, 88)
$sand = [System.Drawing.Color]::FromArgb(255, 246, 241, 233)
$grey = [System.Drawing.Color]::FromArgb(255, 110, 110, 110)
$bark = [System.Drawing.Color]::FromArgb(255, 46, 38, 32)

Write-Ico (Join-Path $root 'windows\runner\resources\app_icon.ico') @(16, 24, 32, 48, 64, 128, 256) $moss $sand $false
Write-Ico (Join-Path $root 'assets\tray\tray_on.ico') @(16, 20, 24, 32, 48) $moss $sand $false
Write-Ico (Join-Path $root 'assets\tray\tray_off.ico') @(16, 20, 24, 32, 48) $grey $sand $false
