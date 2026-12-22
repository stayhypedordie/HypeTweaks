# Brings the website (docs\) in line with the app: new pictures, and the tweak and page counts. release.ps1 runs this for every
# release; it publishes nothing by itself. The words on the page stay hand-written: edit docs\index.html for new features.
$ErrorActionPreference = 'Stop'
$tmp = Join-Path $env:TEMP "ht-website-$PID"; $img = Join-Path $PSScriptRoot 'docs\img'
New-Item "$tmp\shots" -ItemType Directory -Force | Out-Null
try {
    Copy-Item "$PSScriptRoot\assets" $tmp -Recurse
    # clean default settings: your notes, widgets, accent and hidden pages must not end up on a public page. Only the real part names stay.
    $own = try { Get-Content "$env:ProgramData\Hype Tweaks\settings.json" -Raw | ConvertFrom-Json } catch { $null }
    $set = @{ Restore = $false }; foreach ($k in 'SpecOrig', 'SpecCpu', 'NativeMode') { if ($own.$k) { $set[$k] = $own.$k } }
    ConvertTo-Json $set -Depth 6 | Set-Content "$tmp\settings.json" -Encoding UTF8

    # a copy of the app that draws only these pages, at twice the size
    $src = [IO.File]::ReadAllText("$PSScriptRoot\HypeTweaks.ps1")
    foreach ($r in @(
        @("(Join-Path `$DataDir 'settings.json')", "'$tmp\settings.json'"),
        @("`$SettingsFile = Join-Path `$DataDir 'settings.json'", "`$SettingsFile = '$tmp\settings.json'"),
        @("'Processor' `"`$(`$cpu.Name.Trim())", "'Processor' `"`$(Get-RealCpu `$cpu.Name.Trim())"),   # not the LARP Specs name
        # no restore point from here: without administrator rights it fails, and the picture would show the warning
        @("`$ui.TxtSafety.Text = 'Safety: daily restore point is off (Settings). Tweak backups and Undo still work.'", "`$ui.TxtSafety.Visibility = `$ui.IcoSafety.Visibility = 'Collapsed'"),
        @('if ($script:ShotIdx -ge 0) {', 'if ($script:Shots[$script:ShotIdx] -eq ''NavClean'' -and $script:CleanBusyNow) { return }; if ($script:ShotIdx -ge 0) {'),   # wait for the sizes
        @('RenderTargetBitmap([int]$r.ActualWidth, [int]$r.ActualHeight, 96, 96,', 'RenderTargetBitmap([int]($r.ActualWidth * 2), [int]($r.ActualHeight * 2), 192, 192,'),
        @('$script:ShotIdx = -1', "`$script:Shots = 'NavDash', 'NavNet', 'NavRec', 'NavPerf', 'NavMouse', 'NavClean'; Set-Content '$tmp\counts.txt' `"`$(`$Cards.Count) `$(`$Pages.Count)`"; `$script:ShotIdx = -1"))) {
        if (($src -split [regex]::Escape($r[0])).Count -ne 2) { throw "website.ps1 no longer matches HypeTweaks.ps1: $($r[0])" }
        $src = $src.Replace($r[0], $r[1])
    }
    [IO.File]::WriteAllText("$tmp\HypeTweaks.ps1", $src, (New-Object Text.UTF8Encoding $true))
    $p = Start-Process powershell.exe "-NoProfile -ExecutionPolicy Bypass -STA -File `"$tmp\HypeTweaks.ps1`" -ScreenshotDir `"$tmp\shots`"" -WindowStyle Hidden -PassThru
    [void]$p.Handle; if (-not $p.WaitForExit(180000)) { $p.Kill(); throw 'drawing the website pictures took too long' }
    if ($p.ExitCode) { throw "drawing the website pictures failed ($($p.ExitCode))" }

    # shortcut: the phone crops (top, width, height in pixels) are fixed, adjust them if these pages change shape
    Add-Type -AssemblyName System.Drawing
    $pages = @(@('NavDash', 'dashboard', 386, 1100, 680), @('NavNet', 'network', 386, 1100, 830), @('NavRec', 'recommended', 374, 1100, 900),
               @('NavPerf', 'fps', 460, 1670, 1000), @('NavMouse', 'mouse', 386, 1470, 1030), @('NavClean', 'cleaner', 378, 1370, 794))
    foreach ($x in $pages) {
        $b = New-Object Drawing.Bitmap "$tmp\shots\$($x[0]).png"
        try {
            if ($b.Width -ne 2360 -or $b.Height -ne 1560) { throw "$($x[0]) is $($b.Width) x $($b.Height), expected 2360 x 1560" }
            $c = $b.Clone((New-Object Drawing.Rectangle 230, $x[2], $x[3], $x[4]), $b.PixelFormat); $c.Save("$tmp\$($x[1])-m.png", 'Png'); $c.Dispose()
        } finally { $b.Dispose() }
        Copy-Item "$tmp\shots\$($x[0]).png" "$tmp\$($x[1]).png"
    }
    $tweaks, $count = (Get-Content "$tmp\counts.txt") -split ' '
    if ([int]$tweaks -lt 1 -or [int]$count -lt 1) { throw 'no tweak or page count' }
    foreach ($f in 'docs\index.html', 'PRODUCT.md') {
        $f = Join-Path $PSScriptRoot $f; $h = [IO.File]::ReadAllText($f)
        [IO.File]::WriteAllText($f, ($h -replace '\b\d+ tweaks\b', "$tweaks tweaks" -replace '\b\d+ pages\b', "$count pages"), (New-Object Text.UTF8Encoding $false))
    }
    Copy-Item "$tmp\*.png" $img -Force   # last: a failure above leaves the website as it was
    Write-Host "Website updated: 12 pictures, $tweaks tweaks, $count pages."
} finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
