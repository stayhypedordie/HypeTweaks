# Draws the Hype Tweaks logo (white H, red T on a black tile) and writes hypetweaks.ico (exe + tray) and discord-logo.png.
# Run: powershell -STA -File assets\make-icon.ps1. The same letter shapes are inline in HypeTweaks.ps1 (search "HT logo").
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$tile = @'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Width="256" Height="256">
  <Border CornerRadius="58" BorderThickness="3">
    <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#1C1C20" Offset="0"/><GradientStop Color="#070708" Offset="1"/></LinearGradientBrush></Border.Background>
    <Border.BorderBrush><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#26FF2E4A" Offset="0"/><GradientStop Color="#B3FF2E4A" Offset="1"/></LinearGradientBrush></Border.BorderBrush>
  </Border>
  <Border CornerRadius="58" Margin="3" ClipToBounds="True"><Border.Background>
    <RadialGradientBrush Center="0.5,1.05" GradientOrigin="0.5,1.05" RadiusX="0.75" RadiusY="0.55"><GradientStop Color="#66FF2E4A" Offset="0"/><GradientStop Color="#00FF2E4A" Offset="1"/></RadialGradientBrush></Border.Background></Border>
  <Viewbox Margin="{MARGIN}">LOGO</Viewbox>
</Grid>
'@
# HT logo: white H, red T whose bar reaches back over the H
$logo = "<Canvas xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Width='24' Height='24'><Rectangle Canvas.Left='1' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='5' Canvas.Top='12.4' Width='5' Height='3.6' Fill='White'/><Rectangle Canvas.Left='9.6' Canvas.Top='8.6' Width='4.4' Height='11.4' RadiusX='1.2' RadiusY='1.2' Fill='White'/><Rectangle Canvas.Left='8.4' Canvas.Top='4' Width='14.6' Height='3.6' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/><Rectangle Canvas.Left='15.6' Canvas.Top='4' Width='4.4' Height='16' RadiusX='1.2' RadiusY='1.2' Fill='#FF2E4A'/></Canvas>"
function Get-Png([int]$Size, [string]$Margin = '46') {
    $g = [Windows.Markup.XamlReader]::Parse($tile.Replace('LOGO', $logo).Replace('{MARGIN}', $Margin))
    $box = New-Object Windows.Controls.Viewbox; $box.Width = $Size; $box.Height = $Size; $box.Child = $g
    $box.Measure([Windows.Size]::new($Size, $Size)); $box.Arrange([Windows.Rect]::new(0, 0, $Size, $Size)); $box.UpdateLayout()
    $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap $Size, $Size, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32); $bmp.Render($box)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $ms = New-Object IO.MemoryStream; $enc.Save($ms); $ms.ToArray()
}
$dir = $PSScriptRoot
[IO.File]::WriteAllBytes((Join-Path $dir 'discord-logo.png'), (Get-Png 512))
# .ico with PNG frames (Vista+); small sizes get bigger letters so they stay readable
$sizes = 16, 24, 32, 48, 64, 128, 256
$pngs = foreach ($s in $sizes) { , (Get-Png $s $(if ($s -le 32) { '26' } else { '46' })) }
$ms = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter $ms
$w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
$off = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $s = $sizes[$i]; $b = [byte]$(if ($s -ge 256) { 0 } else { $s })
    $w.Write($b); $w.Write($b); $w.Write([byte]0); $w.Write([byte]0); $w.Write([uint16]1); $w.Write([uint16]32)
    $w.Write([uint32]$pngs[$i].Length); $w.Write([uint32]$off); $off += $pngs[$i].Length
}
foreach ($p in $pngs) { $w.Write([byte[]]$p) }
$w.Flush(); [IO.File]::WriteAllBytes((Join-Path $dir 'hypetweaks.ico'), $ms.ToArray())
if ((Get-Item (Join-Path $dir 'hypetweaks.ico')).Length -lt 2000) { throw 'icon not written' }
'icon written'
