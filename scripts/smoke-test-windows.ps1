#Requires -Version 5.1
<#
.SYNOPSIS
    GitHub Actions Windows CI 自動冒煙測試（僅測軟體路徑，不測 NVENC / QSV）。
.DESCRIPTION
    以 System.Drawing 現場繪製測試 PNG，驗證精簡版 ffmpeg.exe 與 ffprobe.exe 的核心軟體管線：
    補靜音、封面轉檔（含無副檔名 png_pipe）、concat 合併、libx265 軟編轉檔、ffprobe 探測。
    所有測試暫存檔皆置於 $WorkDir（預設位於 $env:RUNNER_TEMP 下），絕不寫入 dist/。
#>
param(
    [string]$BinDir = '',
    [string]$WorkDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName System.Drawing

if ([string]::IsNullOrWhiteSpace($BinDir)) {
    if ([string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) { throw '必須指定 -BinDir 或設定 RUNNER_TEMP 環境變數。' }
    $BinDir = Join-Path $env:RUNNER_TEMP 'dist\bin'
}
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    if ([string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) { throw '必須指定 -WorkDir 或設定 RUNNER_TEMP 環境變數。' }
    $WorkDir = Join-Path $env:RUNNER_TEMP 'smoke-test'
}

$BinFull = [System.IO.Path]::GetFullPath($BinDir)
$DistFull = [System.IO.Path]::GetFullPath((Split-Path -Parent $BinFull))
$WorkFull = [System.IO.Path]::GetFullPath($WorkDir)

# 防止測試暫存檔意外寫入 dist/ 導致被打包進發行檔
$distPrefix = $DistFull.TrimEnd('\') + '\'
if ($WorkFull.Equals($DistFull, [System.StringComparison]::OrdinalIgnoreCase) -or
    $WorkFull.StartsWith($distPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "WorkDir ($WorkFull) 不可位於 dist 目錄 ($DistFull) 內。"
}

$FfmpegExe = Join-Path $BinFull 'ffmpeg.exe'
$FfprobeExe = Join-Path $BinFull 'ffprobe.exe'
if (-not (Test-Path -LiteralPath $FfmpegExe)) { throw "找不到 $FfmpegExe" }
if (-not (Test-Path -LiteralPath $FfprobeExe)) { throw "找不到 $FfprobeExe" }

function Format-WinArg {
    param([string]$Arg)
    if ($null -eq $Arg -or $Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = [regex]::Replace($Arg, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Invoke-NativeTool {
    param(
        [Parameter(Mandatory = $true)][string]$ExePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )
    $argLine = ($Arguments | ForEach-Object { Format-WinArg $_ }) -join ' '

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdoutTask.GetAwaiter().GetResult()
            StdErr   = $stderrTask.GetAwaiter().GetResult()
        }
    }
    finally {
        $proc.Dispose()
    }
}

function New-TestPng {
    param(
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][string]$Label,
        [System.Drawing.Color]$BgColor = [System.Drawing.Color]::FromArgb(30, 60, 114),
        [System.Drawing.Color]$AccentColor = [System.Drawing.Color]::FromArgb(42, 157, 143)
    )
    $bmp = New-Object System.Drawing.Bitmap(640, 480, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = $null
    $accentBrush = $null
    $textBrush = $null
    $pen = $null
    $font = $null
    try {
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.Clear($BgColor)
        $accentBrush = New-Object System.Drawing.SolidBrush($AccentColor)
        $g.FillRectangle($accentBrush, 40, 40, 560, 120)
        $g.FillEllipse($accentBrush, 220, 200, 200, 200)
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 4)
        $g.DrawRectangle($pen, 20, 20, 600, 440)
        $textBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $font = New-Object System.Drawing.Font('Arial', 28, [System.Drawing.FontStyle]::Bold)
        $g.DrawString($Label, $font, $textBrush, 70, 78)
        $bmp.Save($OutputPath, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        if ($font) { $font.Dispose() }
        if ($pen) { $pen.Dispose() }
        if ($textBrush) { $textBrush.Dispose() }
        if ($accentBrush) { $accentBrush.Dispose() }
        if ($g) { $g.Dispose() }
        $bmp.Dispose()
    }
}

function Get-TailText {
    param([string]$Text, [int]$MaxLines = 10)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $arr = @($Text -split "\r?\n" | Where-Object { $_.Trim() -ne '' })
    if ($arr.Count -le $MaxLines) { return ($arr -join "`n") }
    return (($arr[($arr.Count - $MaxLines)..($arr.Count - 1)]) -join "`n")
}

function Assert-ToolSuccess {
    param(
        [Parameter(Mandatory = $true)]$RunResult,
        [string]$ExpectedOutputFile = ''
    )
    if ($RunResult.ExitCode -ne 0) {
        throw "ExitCode=$($RunResult.ExitCode)`n$(Get-TailText $RunResult.StdErr 12)"
    }
    if ($ExpectedOutputFile -ne '') {
        if (-not (Test-Path -LiteralPath $ExpectedOutputFile)) {
            throw "未產生預期輸出檔：$ExpectedOutputFile"
        }
        $size = (Get-Item -LiteralPath $ExpectedOutputFile).Length
        if ($size -le 0) {
            throw "輸出檔大小為 0：$ExpectedOutputFile"
        }
        return $size
    }
    return 0
}

function Invoke-ProbeJson {
    param([Parameter(Mandatory = $true)][string]$TargetFile)
    $res = Invoke-NativeTool -ExePath $FfprobeExe -Arguments @(
        '-hide_banner', '-v', 'error',
        '-print_format', 'json',
        '-show_format', '-show_streams',
        $TargetFile
    )
    [void](Assert-ToolSuccess -RunResult $res)
    if ([string]::IsNullOrWhiteSpace($res.StdOut)) {
        throw "ffprobe 未輸出 JSON：$TargetFile"
    }
    return ($res.StdOut | ConvertFrom-Json)
}

$PassCount = 0
$FailCount = 0

function Invoke-SmokeStep {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $detail = & $Action
        $sw.Stop()
        $script:PassCount++
        Write-Host ("[PASS] {0} ({1:F2}s) - {2}" -f $Name, $sw.Elapsed.TotalSeconds, $detail)
        return $true
    }
    catch {
        $sw.Stop()
        $script:FailCount++
        Write-Host ("[FAIL] {0} ({1:F2}s) - {2}" -f $Name, $sw.Elapsed.TotalSeconds, $_.Exception.Message)
        return $false
    }
}

Write-Host "=== Windows CI 冒煙測試開始 ==="
Write-Host "BinDir : $BinFull"
Write-Host "WorkDir: $WorkFull"

if (Test-Path -LiteralPath $WorkFull) {
    Remove-Item -LiteralPath $WorkFull -Recurse -Force
}
New-Item -ItemType Directory -Path $WorkFull -Force | Out-Null

try {
    $TestPng1 = Join-Path $WorkFull 'test_1.png'
    $TestPng2 = Join-Path $WorkFull 'test_2.png'
    $CoverNoExt = Join-Path $WorkFull 'cover_noext'
    New-TestPng -OutputPath $TestPng1 -Label 'CI SMOKE #1'
    New-TestPng -OutputPath $TestPng2 -Label 'CI SMOKE #2' `
        -BgColor ([System.Drawing.Color]::FromArgb(74, 40, 102)) `
        -AccentColor ([System.Drawing.Color]::FromArgb(231, 111, 81))
    Copy-Item -LiteralPath $TestPng1 -Destination $CoverNoExt -Force

    # 1. 補靜音：lavfi/anullsrc + aac -> silent.mp4
    $SilentMp4 = Join-Path $WorkFull 'silent.mp4'
    [void](Invoke-SmokeStep -Name '1. 補靜音 (lavfi/anullsrc + aac)' -Action {
        $res = Invoke-NativeTool -ExePath $FfmpegExe -Arguments @(
            '-hide_banner', '-y',
            '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo',
            '-t', '1', '-c:a', 'aac', '-f', 'mp4', $SilentMp4
        )
        $bytes = Assert-ToolSuccess -RunResult $res -ExpectedOutputFile $SilentMp4
        return "silent.mp4 ($bytes bytes)"
    })

    # 2. 封面轉檔：同時驗證 .png（image2）與無副檔名（png_pipe）縮放至 400x300 JPEG
    $CoverJpg = Join-Path $WorkFull 'out_cover.jpg'
    $CoverPipeJpg = Join-Path $WorkFull 'out_cover_pipe.jpg'
    [void](Invoke-SmokeStep -Name '2. 封面轉檔 (PNG + png_pipe, scale=400:-1 -> JPEG)' -Action {
        $res1 = Invoke-NativeTool -ExePath $FfmpegExe -Arguments @(
            '-hide_banner', '-y', '-i', $TestPng1, '-frames:v', '1', '-vf', 'scale=400:-1', $CoverJpg
        )
        $b1 = Assert-ToolSuccess -RunResult $res1 -ExpectedOutputFile $CoverJpg

        $res2 = Invoke-NativeTool -ExePath $FfmpegExe -Arguments @(
            '-hide_banner', '-y', '-i', $CoverNoExt, '-frames:v', '1', '-vf', 'scale=400:-1', $CoverPipeJpg
        )
        $b2 = Assert-ToolSuccess -RunResult $res2 -ExpectedOutputFile $CoverPipeJpg

        $p = Invoke-ProbeJson -TargetFile $CoverPipeJpg
        $v = @($p.streams | Where-Object { $_.codec_type -eq 'video' })
        if ($v.Count -eq 0 -or $v[0].codec_name -ne 'mjpeg' -or $v[0].width -ne 400 -or $v[0].height -ne 300) {
            throw "封面輸出規格不符預期：$($p.streams | ConvertTo-Json -Compress)"
        }
        return "out_cover.jpg ($b1 bytes), out_cover_pipe.jpg ($b2 bytes, mjpeg 400x300)"
    })

    # 3. 合併：兩段 1 秒 H.264/AAC MP4 -> concat -c copy +faststart
    $Seg1Mp4 = Join-Path $WorkFull 'seg1.mp4'
    $Seg2Mp4 = Join-Path $WorkFull 'seg2.mp4'
    $ConcatList = Join-Path $WorkFull 'list.ffconcat'
    $ConcatMp4 = Join-Path $WorkFull 'out_concat.mp4'
    $ConcatOk = Invoke-SmokeStep -Name '3. concat 合併 (雙段 MP4 + -c copy +faststart)' -Action {
        foreach ($pair in @(
            @{ Png = $TestPng1; Out = $Seg1Mp4 },
            @{ Png = $TestPng2; Out = $Seg2Mp4 }
        )) {
            $segRes = Invoke-NativeTool -ExePath $FfmpegExe -Arguments @(
                '-hide_banner', '-y',
                '-loop', '1', '-framerate', '30', '-i', $pair.Png,
                '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo',
                '-t', '1',
                '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
                '-c:a', 'aac', '-shortest',
                '-movflags', '+faststart', '-f', 'mp4', $pair.Out
            )
            [void](Assert-ToolSuccess -RunResult $segRes -ExpectedOutputFile $pair.Out)
        }

        $listContent = "ffconcat version 1.0`nfile 'seg1.mp4'`nfile 'seg2.mp4'`n"
        [System.IO.File]::WriteAllText($ConcatList, $listContent, (New-Object System.Text.UTF8Encoding($false)))

        $concatRes = Invoke-NativeTool -ExePath $FfmpegExe -Arguments @(
            '-hide_banner', '-y',
            '-f', 'concat', '-safe', '0', '-i', $ConcatList,
            '-c', 'copy', '-movflags', '+faststart', '-f', 'mp4', $ConcatMp4
        )
        $bytes = Assert-ToolSuccess -RunResult $concatRes -ExpectedOutputFile $ConcatMp4
        return "out_concat.mp4 ($bytes bytes)"
    }

    # 4. libx265 軟編轉檔（不測 NVENC / QSV）
    $OutX265 = Join-Path $WorkFull 'out_x265.mp4'
    [void](Invoke-SmokeStep -Name '4. libx265 軟編轉檔' -Action {
        if (-not $ConcatOk) { throw '前置 concat 合併失敗，無法執行 libx265 轉檔測試。' }
        $res = Invoke-NativeTool -ExePath $FfmpegExe -Arguments @(
            '-hide_banner', '-y',
            '-i', $ConcatMp4,
            '-c:v', 'libx265', '-preset', 'ultrafast', '-crf', '28',
            '-c:a', 'copy', '-f', 'mp4', $OutX265
        )
        $bytes = Assert-ToolSuccess -RunResult $res -ExpectedOutputFile $OutX265
        $p = Invoke-ProbeJson -TargetFile $OutX265
        $v = @($p.streams | Where-Object { $_.codec_type -eq 'video' })
        if ($v.Count -eq 0 -or $v[0].codec_name -ne 'hevc') {
            throw "預期輸出 hevc 視訊串流，實際探測不符。"
        }
        return "out_x265.mp4 ($bytes bytes, codec=hevc)"
    })

    # 5. ffprobe 探測合併後影片資訊
    [void](Invoke-SmokeStep -Name '5. ffprobe 探測 (out_concat.mp4)' -Action {
        if (-not $ConcatOk) { throw '前置 concat 合併失敗，無法執行 ffprobe 探測。' }
        $p = Invoke-ProbeJson -TargetFile $ConcatMp4
        $v = @($p.streams | Where-Object { $_.codec_type -eq 'video' })
        $a = @($p.streams | Where-Object { $_.codec_type -eq 'audio' })
        if ($v.Count -eq 0) { throw '未偵測到視訊串流。' }
        if ($a.Count -eq 0) { throw '未偵測到音訊串流。' }
        $dur = [double]$p.format.duration
        if ($dur -lt 1.5) { throw ("合併後長度異常：{0:F2}s" -f $dur) }
        if ($v[0].codec_name -ne 'h264' -or $v[0].width -ne 640 -or $v[0].height -ne 480) {
            throw "視訊串流規格不符：$($v[0].codec_name) $($v[0].width)x$($v[0].height)"
        }
        if ($a[0].codec_name -ne 'aac') {
            throw "音訊串流規格不符：$($a[0].codec_name)"
        }
        return ("format={0} duration={1:F2}s video={2}({3}x{4}) audio={5}({6}Hz)" -f `
            $p.format.format_name, $dur, $v[0].codec_name, $v[0].width, $v[0].height, $a[0].codec_name, $a[0].sample_rate)
    })
}
finally {
    if (Test-Path -LiteralPath $WorkFull) {
        Remove-Item -LiteralPath $WorkFull -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "=== Windows CI 冒煙測試完成：PASS=$PassCount / FAIL=$FailCount ==="
if ($FailCount -gt 0) { exit 1 }
exit 0
