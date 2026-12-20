<#
ffmpeg-bvc2 CI acceptance suite (pure ASCII, Windows PowerShell 5.1)

Verifies a built ffmpeg.exe / ffprobe.exe WITHOUT needing any real ByteVC2 media:

  1. Capability checks (decoders / encoders / demuxers / muxers / filters / bsfs / protocols)
  2. Generate a 1s H.264 + AAC base clip (PNG via image2 + anullsrc via lavfi)
  3. Synthesize a bvc2 container: rename stsd sample entry avc1 -> bvc2 and avcC -> glbl
  4. Remux to mp4 (-c copy -movflags +faststart -f mp4)  -> requires patch 0002
  5. Remux to mov (-c copy -f mov)                        -> patch 0001 regression
  6. Decode checks with -f null -                         -> requires wrapped_avframe + pcm_s16le
  7. Manager paths: concat merge, silent audio, PNG->JPG cover
  8. Optional real-file checks (-RealFile / -Key): decrypt remux, decode check, hevc_nvenc, libx265

Usage:
  powershell -NoProfile -ExecutionPolicy Bypass -File .\test-bvc2-suite.ps1 -BinDir C:\path\to\bin
  powershell -NoProfile -ExecutionPolicy Bypass -File .\test-bvc2-suite.ps1 -BinDir .\bin -RealFile X:\input.enc.mp4 -Key 0123456789abcdef0123456789abcdef

Exit code: 0 = no FAIL, 1 = at least one FAIL.
#>
param(
    [string]$BinDir = '',
    [string]$Ffmpeg = '',
    [string]$Ffprobe = '',
    [string]$WorkDir = '',
    [string]$RealFile = '',
    [string]$Key = '',
    [int]$DecodeSeconds = 2,
    [int]$TimeoutSec = 600,
    [switch]$NoNvenc,
    [switch]$NoX265,
    [switch]$Keep
)

$ErrorActionPreference = 'Continue'
$script:pass = 0; $script:fail = 0; $script:skip = 0; $script:warn = 0

function Write-Result([string]$tag, [string]$name, [string]$detail) {
    $color = 'Gray'
    if ($tag -eq 'PASS') { $color = 'Green' }
    elseif ($tag -eq 'FAIL') { $color = 'Red' }
    elseif ($tag -eq 'SKIP') { $color = 'Yellow' }
    elseif ($tag -eq 'WARN') { $color = 'DarkYellow' }
    Write-Host ("[{0}] {1}" -f $tag, $name) -ForegroundColor $color -NoNewline
    if ($detail) { Write-Host (" - " + $detail) } else { Write-Host '' }
}
function Add-Pass([string]$name, [string]$detail) { $script:pass++; Write-Result 'PASS' $name $detail }
function Add-Fail([string]$name, [string]$detail) { $script:fail++; Write-Result 'FAIL' $name $detail }
function Add-Skip([string]$name, [string]$detail) { $script:skip++; Write-Result 'SKIP' $name $detail }
function Add-Warn([string]$name, [string]$detail) { $script:warn++; Write-Result 'WARN' $name $detail }
function Add-Info([string]$msg) { Write-Host ("[INFO] " + $msg) -ForegroundColor Gray }

function Quote-Arg([string]$a) {
    if ($null -eq $a) { $a = '' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $sl = 0
    foreach ($c in $a.ToCharArray()) {
        if ($c -eq '\') { $sl++; continue }
        if ($c -eq '"') {
            [void]$sb.Append([char]'\', $sl * 2 + 1)
            [void]$sb.Append('"')
        } else {
            [void]$sb.Append([char]'\', $sl)
            [void]$sb.Append($c)
        }
        $sl = 0
    }
    [void]$sb.Append([char]'\', $sl * 2)
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-Tool([string]$exe, [string[]]$argList, [int]$timeout = 60) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = (($argList | ForEach-Object { Quote-Arg ([string]$_) }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try { [void]$p.Start() }
    catch {
        return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = $_.Exception.Message; TimedOut = $false }
    }
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $timedOut = $false
    if (-not $p.WaitForExit($timeout * 1000)) {
        $timedOut = $true
        try { $p.Kill() } catch { }
    }
    try { $p.WaitForExit() } catch { }
    $out = ''; $err = ''
    try { $out = $outTask.Result } catch { }
    try { $err = $errTask.Result } catch { }
    $code = -1
    try { $code = $p.ExitCode } catch { }
    return [pscustomobject]@{ ExitCode = $code; StdOut = $out; StdErr = $err; TimedOut = $timedOut }
}

function Brief([string]$text) {
    if (-not $text) { return '' }
    $lines = @($text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 3)
    $s = ($lines | ForEach-Object { $_.Trim() }) -join ' / '
    if ($s.Length -gt 300) { $s = $s.Substring(0, 300) + '...' }
    return $s
}

function ToDouble([string]$s) {
    $d = 0.0
    [void][double]::TryParse($s, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)
    return $d
}

# ---------------- MP4 box helpers (big-endian uint32) ----------------

function Read-U32 {
    param([byte[]]$b, [int]$o)
    $r = [uint64]$b[$o]
    $r = $r * 256 + [uint64]$b[$o + 1]
    $r = $r * 256 + [uint64]$b[$o + 2]
    $r = $r * 256 + [uint64]$b[$o + 3]
    return [int]$r
}

function Find-BoxIn {
    param([byte[]]$b, [int]$start, [int]$end, [string]$name)
    $pos = $start
    while ($pos + 8 -le $end) {
        $size = Read-U32 $b $pos
        $type = [System.Text.Encoding]::ASCII.GetString($b, $pos + 4, 4)
        $hdr = 8
        if ($size -eq 1) {
            if ($pos + 16 -gt $end) { break }
            $hi = Read-U32 $b ($pos + 8)
            $lo = Read-U32 $b ($pos + 12)
            if ($hi -ne 0) { break }
            $size = $lo; $hdr = 16
        } elseif ($size -eq 0) {
            $size = $end - $pos
        }
        if ($size -lt $hdr) { break }
        if ($type -eq $name) {
            return @{ Start = $pos; Size = $size; Header = $hdr; Type = $type }
        }
        $pos += $size
    }
    return $null
}

function Find-VideoStsd {
    param([byte[]]$b)
    $moov = Find-BoxIn $b 0 $b.Length 'moov'
    if (-not $moov) { return $null }
    $pos = $moov.Start + $moov.Header
    $end = $moov.Start + $moov.Size
    $videoTypes = @('avc1', 'avc3', 'hvc1', 'hev1', 'bvc2', 'vp09', 'av01')
    while ($pos + 8 -le $end) {
        $trak = Find-BoxIn $b $pos $end 'trak'
        if (-not $trak) { break }
        $tEnd = $trak.Start + $trak.Size
        $mdia = Find-BoxIn $b ($trak.Start + $trak.Header) $tEnd 'mdia'
        if ($mdia) {
            $minf = Find-BoxIn $b ($mdia.Start + $mdia.Header) ($mdia.Start + $mdia.Size) 'minf'
            if ($minf) {
                $stbl = Find-BoxIn $b ($minf.Start + $minf.Header) ($minf.Start + $minf.Size) 'stbl'
                if ($stbl) {
                    $stsd = Find-BoxIn $b ($stbl.Start + $stbl.Header) ($stbl.Start + $stbl.Size) 'stsd'
                    if ($stsd -and $stsd.Size -ge 24) {
                        $entryStart = $stsd.Start + $stsd.Header + 8
                        if ($entryStart + 8 -le $b.Length) {
                            $et = [System.Text.Encoding]::ASCII.GetString($b, $entryStart + 4, 4)
                            if ($videoTypes -contains $et) {
                                return @{ EntryStart = $entryStart; EntryType = $et; EntrySize = (Read-U32 $b $entryStart) }
                            }
                        }
                    }
                }
            }
        }
        $pos = $tEnd
    }
    return $null
}

function Set-Ascii4 {
    param([byte[]]$b, [int]$off, [string]$ascii)
    $a = [System.Text.Encoding]::ASCII.GetBytes($ascii)
    [Array]::Copy($a, 0, $b, $off, 4)
}

function Get-StsdSummary([string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $b = [System.IO.File]::ReadAllBytes($path)
    $i = Find-VideoStsd $b
    if (-not $i) { return $null }
    $entryEnd = $i.EntryStart + $i.EntrySize
    $glbl = Find-BoxIn $b ($i.EntryStart + 86) $entryEnd 'glbl'
    return @{ EntryType = $i.EntryType; HasGlbl = [bool]$glbl }
}

# ---------------- Tool resolution ----------------

function Resolve-Tool([string]$explicit, [string]$name) {
    $cands = @()
    if ($explicit) { $cands += $explicit }
    if ($BinDir) { $cands += (Join-Path $BinDir ($name + '.exe')) }
    foreach ($d in @($env:PATH -split ';')) { if ($d) { $cands += (Join-Path $d ($name + '.exe')) } }
    foreach ($f in $cands) {
        if ($f -and (Test-Path -LiteralPath $f -PathType Leaf)) { return (Resolve-Path -LiteralPath $f).Path }
    }
    return ''
}

$ffmpeg = Resolve-Tool $Ffmpeg 'ffmpeg'
$ffprobe = Resolve-Tool $Ffprobe 'ffprobe'
if (-not $ffmpeg) { Add-Fail 'environment' 'ffmpeg.exe not found (use -BinDir or -Ffmpeg)'; exit 1 }
if (-not $ffprobe) {
    $dir = Split-Path -Parent $ffmpeg
    $sib = Join-Path $dir 'ffprobe.exe'
    if (Test-Path -LiteralPath $sib -PathType Leaf) { $ffprobe = $sib }
}
if (-not $ffprobe) { Add-Fail 'environment' 'ffprobe.exe not found'; exit 1 }

if (-not $WorkDir) {
    $WorkDir = Join-Path $env:TEMP ('bvc2-suite-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}
if (-not (Test-Path -LiteralPath $WorkDir)) { [void](New-Item -ItemType Directory -Path $WorkDir -Force) }
$WorkDir = (Resolve-Path -LiteralPath $WorkDir).Path

Write-Host '--- environment ---' -ForegroundColor Cyan
Write-Host ("ffmpeg : " + $ffmpeg)
Write-Host ("ffprobe: " + $ffprobe)
Write-Host ("workdir: " + $WorkDir)
$ver = Invoke-Tool $ffmpeg @('-hide_banner', '-version') 30
if ($ver.StdOut) { Write-Host ("version: " + (@($ver.StdOut -split "`r?`n")[0]).Trim()) }
Write-Host ''

# ---------------- 1. Capabilities ----------------

Write-Host '--- 1. capability check ---' -ForegroundColor Cyan

$decOut = (Invoke-Tool $ffmpeg @('-hide_banner', '-decoders') 30).StdOut
$encOut = (Invoke-Tool $ffmpeg @('-hide_banner', '-encoders') 30).StdOut
$demOut = (Invoke-Tool $ffmpeg @('-hide_banner', '-demuxers') 30).StdOut
$muxOut = (Invoke-Tool $ffmpeg @('-hide_banner', '-muxers') 30).StdOut
$fltOut = (Invoke-Tool $ffmpeg @('-hide_banner', '-filters') 30).StdOut
$bsfOut = (Invoke-Tool $ffmpeg @('-hide_banner', '-bsfs') 30).StdOut
$proOut = (Invoke-Tool $ffmpeg @('-hide_banner', '-protocols') 30).StdOut

function Has-Codec([string]$text, [string]$name) {
    return [regex]::IsMatch($text, '(?m)^\s*[VAS][.A-Za-z]{5}\s+' + [regex]::Escape($name) + '\b')
}
function Has-Format([string]$text, [string]$name) {
    # -demuxers/-muxers lines look like: " D  mov,mp4,m4a,3gp,3g2,mj2  QuickTime / MOV"
    foreach ($line in ($text -split "`r?`n")) {
        $m = [regex]::Match($line, '^\s*[DE.]{1,2}\s+(\S+)')
        if ($m.Success) {
            $names = $m.Groups[1].Value -split ','
            if ($names -contains $name) { return $true }
        }
    }
    return $false
}
function Has-Filter([string]$text, [string]$name) {
    return [regex]::IsMatch($text, '(?m)^\s*(?:\S{1,4}\s+)?' + [regex]::Escape($name) + '\s')
}
function Has-Plain([string]$text, [string]$name) {
    return [regex]::IsMatch($text, '(?m)^\s*' + [regex]::Escape($name) + '\s*$')
}

function Check-Group([string]$title, [string]$text, [string]$kind, [string[]]$names) {
    $missing = @()
    foreach ($n in $names) {
        $ok = $false
        if ($kind -eq 'codec') { $ok = Has-Codec $text $n }
        elseif ($kind -eq 'format') { $ok = Has-Format $text $n }
        elseif ($kind -eq 'filter') { $ok = Has-Filter $text $n }
        elseif ($kind -eq 'plain') { $ok = Has-Plain $text $n }
        if (-not $ok) { $missing += $n }
    }
    if ($missing.Count -eq 0) { Add-Pass $title (($names -join ', ') + ' present') }
    else { Add-Fail $title ('missing: ' + ($missing -join ', ')) }
}

Check-Group 'decoders' $decOut 'codec' @('bvc2', 'h264', 'hevc', 'vvc', 'aac', 'png', 'mjpeg', 'webp')
Check-Group 'encoders (required)' $encOut 'codec' @('libx264', 'aac', 'mjpeg', 'wrapped_avframe', 'pcm_s16le')
foreach ($optEnc in @('libx265', 'hevc_nvenc', 'h264_nvenc')) {
    if (Has-Codec $encOut $optEnc) { Add-Pass ('encoder ' + $optEnc) 'present' }
    else { Add-Warn ('encoder ' + $optEnc) 'absent (manager transcode falls back to other encoders)' }
}
Check-Group 'demuxers' $demOut 'format' @('mov', 'concat', 'image2', 'hls', 'matroska', 'mpegts')
Check-Group 'muxers' $muxOut 'format' @('mp4', 'null', 'image2', 'matroska', 'mpegts')
Check-Group 'filters' $fltOut 'filter' @('scale', 'format', 'aformat', 'aresample', 'apad', 'anullsrc', 'atrim', 'trim', 'crop', 'transpose')
Check-Group 'bsfs' $bsfOut 'plain' @('h264_mp4toannexb', 'hevc_mp4toannexb', 'vvc_mp4toannexb', 'aac_adtstoasc')
Check-Group 'protocols' $proOut 'plain' @('file', 'pipe', 'http', 'https', 'tcp', 'tls', 'crypto', 'data')

if (Has-Format $demOut 'dash') { Add-Pass 'demuxer dash (optional)' 'present' }
else { Add-Warn 'demuxer dash (optional)' 'absent (needs libxml2; manager defaults dash:false, not required)' }

$hasQsv = (Has-Codec $encOut 'hevc_qsv') -or (Has-Codec $encOut 'h264_qsv')
if ($hasQsv) { Add-Pass 'encoders QSV (optional)' 'present' }
else { Add-Warn 'encoders QSV (optional)' 'absent (needs libvpl; not required on NVIDIA machines)' }
Write-Host ''

# ---------------- 2. Base clip ----------------

Write-Host '--- 2. base clip (H.264 + AAC) ---' -ForegroundColor Cyan

$pngPath = Join-Path $WorkDir 'frame.png'
$basePath = Join-Path $WorkDir 'base_h264.mp4'

try {
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object System.Drawing.Bitmap 320, 180
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.Clear([System.Drawing.Color]::FromArgb(40, 90, 160))
    $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(220, 180, 60))
    $g.FillRectangle($brush, 60, 40, 200, 100)
    $g.Dispose(); $brush.Dispose()
    $bmp.Save($pngPath, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
} catch {
    Add-Fail 'create PNG frame' (Brief $_.Exception.Message)
}

if (Test-Path -LiteralPath $pngPath -PathType Leaf) {
    $r = Invoke-Tool $ffmpeg @('-y', '-hide_banner', '-v', 'error',
        '-loop', '1', '-framerate', '25', '-i', $pngPath,
        '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo',
        '-t', '1', '-c:v', 'libx264', '-preset', 'veryfast', '-pix_fmt', 'yuv420p',
        '-c:a', 'aac', '-b:a', '64k', '-f', 'mp4', $basePath) 120
    if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $basePath)) { Add-Pass 'create base_h264.mp4' '' }
    else { Add-Fail 'create base_h264.mp4' (Brief $r.StdErr) }
} else {
    Add-Fail 'create base_h264.mp4' 'PNG frame missing'
}

if (-not (Test-Path -LiteralPath $basePath -PathType Leaf)) {
    Add-Fail 'suite' 'base clip missing, cannot continue'
    Write-Host ("RESULT: pass=" + $script:pass + " fail=" + $script:fail + " skip=" + $script:skip + " warn=" + $script:warn)
    exit 1
}

# ---------------- 3. Synthesize bvc2 container ----------------

Write-Host '--- 3. synthesize bvc2 container ---' -ForegroundColor Cyan

$synPath = Join-Path $WorkDir 'bvc2_syn.mp4'
$synOk = $false

$bytes = [System.IO.File]::ReadAllBytes($basePath)
$info = Find-VideoStsd $bytes
if (-not $info) {
    Add-Fail 'locate stsd sample entry' 'no video sample entry found'
} elseif ($info.EntryType -ne 'avc1') {
    Add-Fail 'locate stsd sample entry' ('unexpected entry type: ' + $info.EntryType)
} else {
    $entryEnd = $info.EntryStart + $info.EntrySize
    Set-Ascii4 $bytes ($info.EntryStart + 4) 'bvc2'
    $found = $false
    $p = $info.EntryStart + 86
    while ($p + 8 -le $entryEnd) {
        $sz = Read-U32 $bytes $p
        if ($sz -lt 8) { break }
        $ty = [System.Text.Encoding]::ASCII.GetString($bytes, $p + 4, 4)
        if ($ty -eq 'avcC') {
            Set-Ascii4 $bytes ($p + 4) 'glbl'
            # Replace avcC payload with a valid 4-byte length-prefixed VVC Filler Data (VVC_FD_NUT=25) NAL
            # so vvc_decode_init -> cbs_bvc2_split_fragment accepts extradata cleanly without changing box size.
            $payloadLen = $sz - 8
            if ($payloadLen -ge 7) {
                $nalLen = $payloadLen - 4
                $off = $p + 8
                $bytes[$off]     = [byte](($nalLen -shr 24) -band 0xFF)
                $bytes[$off + 1] = [byte](($nalLen -shr 16) -band 0xFF)
                $bytes[$off + 2] = [byte](($nalLen -shr 8)  -band 0xFF)
                $bytes[$off + 3] = [byte]($nalLen -band 0xFF)
                $bytes[$off + 4] = [byte]0x00
                $bytes[$off + 5] = [byte]0xC9
                for ($k = 6; $k -lt ($payloadLen - 1); $k++) { $bytes[$off + $k] = [byte]0xFF }
                $bytes[$off + $payloadLen - 1] = [byte]0x80
            }
            $found = $true
            break
        }
        $p += $sz
    }
    if (-not $found) {
        Add-Fail 'rename avcC -> glbl' 'avcC box not found inside avc1 sample entry'
    } else {
        [System.IO.File]::WriteAllBytes($synPath, $bytes)
        $pr = Invoke-Tool $ffprobe @('-v', 'error', '-show_entries', 'stream=codec_name,codec_tag_string,width,height:format=duration', '-of', 'json', $synPath) 60
        $okName = [regex]::IsMatch($pr.StdOut, '"codec_name"\s*:\s*"bvc2"')
        $okTag = [regex]::IsMatch($pr.StdOut, '"codec_tag_string"\s*:\s*"bvc2"')
        if ($okName -and $okTag) {
            Add-Pass 'ffprobe reports bvc2' ('codec_name=bvc2 codec_tag_string=bvc2 (patch 0001 regression)')
            $synOk = $true
        } else {
            Add-Fail 'ffprobe reports bvc2' ('stdout=' + (Brief $pr.StdOut) + ' stderr=' + (Brief $pr.StdErr))
        }
    }
}

# ---------------- 4. mp4 remux (patch 0002) ----------------

Write-Host '--- 4. mp4 remux (patch 0002) ---' -ForegroundColor Cyan

if (-not $synOk) {
    Add-Skip 'remux -f mp4' 'synthesized bvc2 container not available'
} else {
$outMp4 = Join-Path $WorkDir 'remux_mp4.mp4'
$remuxArgs = @('-y', '-hide_banner', '-v', 'error', '-i', $synPath,
    '-map', '0:v:0', '-map', '0:a:0?', '-c', 'copy',
    '-movflags', '+faststart', '-f', 'mp4', $outMp4)
$rm = Invoke-Tool $ffmpeg $remuxArgs 120
if ($rm.ExitCode -eq 0 -and (Test-Path -LiteralPath $outMp4)) {
    Add-Pass 'remux -f mp4' 'exit 0'
    $pr = Invoke-Tool $ffprobe @('-v', 'error', '-show_entries', 'stream=codec_name,codec_tag_string,width,height:format=duration', '-of', 'json', $outMp4) 60
    if ([regex]::IsMatch($pr.StdOut, '"codec_name"\s*:\s*"bvc2"')) { Add-Pass 'mp4 output is bvc2' '' }
    else { Add-Fail 'mp4 output is bvc2' (Brief ($pr.StdOut + ' ' + $pr.StdErr)) }
    $sum = Get-StsdSummary $outMp4
    if ($sum -and $sum.EntryType -eq 'bvc2' -and $sum.HasGlbl) { Add-Pass 'mp4 output has bvc2 entry + glbl box' '' }
    elseif ($sum) { Add-Fail 'mp4 output has bvc2 entry + glbl box' ('entry=' + $sum.EntryType + ' glbl=' + $sum.HasGlbl) }
    else { Add-Fail 'mp4 output has bvc2 entry + glbl box' 'no video sample entry found in output' }
} else {
    Add-Fail 'remux -f mp4' (Brief $rm.StdErr)
    if ($rm.StdErr -match 'Could not find tag for codec bvc2') {
        Add-Info 'patch 0002-bvc2-mp4-tag.patch is missing from the build'
    }
}
}

# ---------------- 5. mov remux (patch 0001 regression) ----------------

Write-Host '--- 5. mov remux (patch 0001 regression) ---' -ForegroundColor Cyan

if (-not $synOk) {
    Add-Skip 'remux -f mov' 'synthesized bvc2 container not available'
} else {
$outMov = Join-Path $WorkDir 'remux_mov.mov'
$mm = Invoke-Tool $ffmpeg @('-y', '-hide_banner', '-v', 'error', '-i', $synPath,
    '-map', '0:v:0', '-map', '0:a:0?', '-c', 'copy',
    '-movflags', '+faststart', '-f', 'mov', $outMov) 120
if ($mm.ExitCode -eq 0 -and (Test-Path -LiteralPath $outMov)) {
    Add-Pass 'remux -f mov' 'exit 0'
    $pr = Invoke-Tool $ffprobe @('-v', 'error', '-show_entries', 'stream=codec_name,codec_tag_string:format=duration', '-of', 'json', $outMov) 60
    if ([regex]::IsMatch($pr.StdOut, '"codec_name"\s*:\s*"bvc2"')) { Add-Pass 'mov output is bvc2' '' }
    else { Add-Fail 'mov output is bvc2' (Brief ($pr.StdOut + ' ' + $pr.StdErr)) }
} else {
    Add-Fail 'remux -f mov' (Brief $mm.StdErr)
}
}

# ---------------- 6. -f null decode checks (wrapped_avframe / pcm_s16le) ----------------

Write-Host '--- 6. null decode checks ---' -ForegroundColor Cyan

function Test-NullDecode([string]$title, [string[]]$extraArgs) {
    $nullArgs = @('-hide_banner', '-v', 'error', '-xerror', '-i', $basePath) + $extraArgs + @('-t', '2', '-f', 'null', '-')
    $r = Invoke-Tool $ffmpeg $nullArgs 120
    if ($r.ExitCode -eq 0) { Add-Pass $title 'exit 0' }
    elseif ($r.StdErr -match 'Default encoder for format null') {
        Add-Fail $title ('missing wrapped_avframe/pcm_s16le encoder: ' + (Brief $r.StdErr))
    } else {
        Add-Fail $title (Brief $r.StdErr)
    }
}

Test-NullDecode 'null decode video+audio' @('-map', '0:v:0', '-map', '0:a:0?')
Test-NullDecode 'null decode video only' @('-map', '0:v:0', '-an')
Test-NullDecode 'null decode audio only' @('-vn', '-map', '0:a:0')

# ---------------- 7. Manager paths ----------------

Write-Host '--- 7. manager paths ---' -ForegroundColor Cyan

# 7a. concat merge
$listPath = Join-Path $WorkDir 'list.ffconcat'
$concatOut = Join-Path $WorkDir 'concat_out.mp4'
$baseFwd = $basePath.Replace('\', '/')
$listText = "ffconcat version 1.0`nfile '" + $baseFwd + "'`nfile '" + $baseFwd + "'`n"
[System.IO.File]::WriteAllText($listPath, $listText, (New-Object System.Text.UTF8Encoding($false)))
$cm = Invoke-Tool $ffmpeg @('-y', '-hide_banner', '-v', 'error', '-f', 'concat', '-safe', '0', '-i', $listPath,
    '-c', 'copy', '-movflags', '+faststart', '-f', 'mp4', $concatOut) 120
if ($cm.ExitCode -eq 0 -and (Test-Path -LiteralPath $concatOut)) {
    $pr = Invoke-Tool $ffprobe @('-v', 'error', '-show_entries', 'format=duration', '-of', 'json', $concatOut) 60
    $m = [regex]::Match($pr.StdOut, '"duration"\s*:\s*"([0-9.]+)"')
    $dur = 0.0
    if ($m.Success) { $dur = ToDouble $m.Groups[1].Value }
    if ($dur -ge 1.5) { Add-Pass 'concat merge' ('duration=' + $dur) }
    else { Add-Fail 'concat merge' ('unexpected duration=' + $dur) }
} else {
    Add-Fail 'concat merge' (Brief $cm.StdErr)
}

# 7b. silent audio (anullsrc + lavfi indev)
$silentPath = Join-Path $WorkDir 'silent.mp4'
$sm = Invoke-Tool $ffmpeg @('-y', '-hide_banner', '-v', 'error', '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo',
    '-t', '1', '-c:a', 'aac', '-f', 'mp4', $silentPath) 120
if ($sm.ExitCode -eq 0 -and (Test-Path -LiteralPath $silentPath)) { Add-Pass 'silent audio (lavfi/anullsrc)' '' }
else { Add-Fail 'silent audio (lavfi/anullsrc)' (Brief $sm.StdErr) }

# 7c. cover PNG -> JPG (image2 + scale + mjpeg)
$coverPath = Join-Path $WorkDir 'cover.jpg'
$cv = Invoke-Tool $ffmpeg @('-y', '-hide_banner', '-v', 'error', '-i', $pngPath,
    '-frames:v', '1', '-vf', 'scale=200:-1', '-q:v', '3', $coverPath) 120
if ($cv.ExitCode -eq 0 -and (Test-Path -LiteralPath $coverPath)) {
    $len = (Get-Item -LiteralPath $coverPath).Length
    if ($len -gt 1000) { Add-Pass 'cover PNG -> JPG' ('bytes=' + $len) }
    else { Add-Fail 'cover PNG -> JPG' ('output too small: ' + $len) }
} else {
    Add-Fail 'cover PNG -> JPG' (Brief $cv.StdErr)
}

# ---------------- 8. optional real file ----------------

Write-Host '--- 8. real file checks (optional) ---' -ForegroundColor Cyan

if (-not $RealFile) {
    Add-Skip 'real file checks' 'no -RealFile given'
} elseif (-not (Test-Path -LiteralPath $RealFile -PathType Leaf)) {
    Add-Fail 'real file' ('not found: ' + $RealFile)
} else {
    $realRemux = Join-Path $WorkDir 'real_remux.mp4'
    $inArgs = @('-y', '-hide_banner', '-v', 'error')
    if ($Key) { $inArgs += @('-decryption_key', $Key) }
    $inArgs += @('-i', $RealFile, '-map', '0:v:0', '-map', '0:a:0?', '-c', 'copy', '-movflags', '+faststart', '-f', 'mp4', $realRemux)
    $rr = Invoke-Tool $ffmpeg $inArgs 300
    if ($rr.ExitCode -eq 0 -and (Test-Path -LiteralPath $realRemux)) {
        Add-Pass 'real decrypt remux (-f mp4)' 'exit 0'
        $pr = Invoke-Tool $ffprobe @('-v', 'error', '-show_entries', 'stream=codec_name,codec_tag_string,width,height:format=duration', '-of', 'json', $realRemux) 60
        $m = [regex]::Match($pr.StdOut, '"codec_name"\s*:\s*"([^"]+)"')
        $vcodec = ''
        if ($m.Success) { $vcodec = $m.Groups[1].Value }
        Add-Info ('real file video codec: ' + $vcodec)
        $dn = Invoke-Tool $ffmpeg @('-hide_banner', '-v', 'error', '-xerror', '-i', $realRemux, '-map', '0:v:0', '-an', '-t', $DecodeSeconds, '-f', 'null', '-') 180
        if ($dn.ExitCode -eq 0) { Add-Pass 'real decode check (null)' ('seconds=' + $DecodeSeconds) }
        else { Add-Fail 'real decode check (null)' (Brief $dn.StdErr) }

        if (-not $NoNvenc) {
            $nvOut = Join-Path $WorkDir 'real_hevc_nvenc.mp4'
            $nv = Invoke-Tool $ffmpeg @('-y', '-hide_banner', '-v', 'error', '-i', $realRemux,
                '-map', '0:v:0', '-map', '0:a:0?', '-c:v', 'hevc_nvenc', '-c:a', 'copy', '-f', 'mp4', $nvOut) 300
            if ($nv.ExitCode -eq 0 -and (Test-Path -LiteralPath $nvOut)) {
                Add-Pass 'transcode hevc_nvenc' 'exit 0'
                $pr2 = Invoke-Tool $ffprobe @('-v', 'error', '-show_entries', 'stream=codec_name', '-of', 'json', $nvOut) 60
                if ([regex]::IsMatch($pr2.StdOut, '"codec_name"\s*:\s*"hevc"')) { Add-Pass 'hevc_nvenc output is hevc' '' }
                else { Add-Fail 'hevc_nvenc output is hevc' (Brief $pr2.StdOut) }
                $dn2 = Invoke-Tool $ffmpeg @('-hide_banner', '-v', 'error', '-xerror', '-i', $nvOut, '-map', '0:v:0', '-an', '-t', $DecodeSeconds, '-f', 'null', '-') 180
                if ($dn2.ExitCode -eq 0) { Add-Pass 'hevc_nvenc output decode check' '' } else { Add-Fail 'hevc_nvenc output decode check' (Brief $dn2.StdErr) }
            } else {
                Add-Fail 'transcode hevc_nvenc' (Brief $nv.StdErr)
            }
        } else {
            Add-Skip 'transcode hevc_nvenc' '-NoNvenc'
        }

        if (-not $NoX265) {
            $x265Out = Join-Path $WorkDir 'real_libx265.mp4'
            $x5 = Invoke-Tool $ffmpeg @('-y', '-hide_banner', '-v', 'error', '-i', $realRemux,
                '-map', '0:v:0', '-map', '0:a:0?', '-c:v', 'libx265', '-preset', 'ultrafast', '-c:a', 'copy', '-f', 'mp4', $x265Out) 600
            if ($x5.ExitCode -eq 0 -and (Test-Path -LiteralPath $x265Out)) {
                Add-Pass 'transcode libx265' 'exit 0'
                $pr3 = Invoke-Tool $ffprobe @('-v', 'error', '-show_entries', 'stream=codec_name', '-of', 'json', $x265Out) 60
                if ([regex]::IsMatch($pr3.StdOut, '"codec_name"\s*:\s*"hevc"')) { Add-Pass 'libx265 output is hevc' '' }
                else { Add-Fail 'libx265 output is hevc' (Brief $pr3.StdOut) }
            } else {
                Add-Fail 'transcode libx265' (Brief $x5.StdErr)
            }
        } else {
            Add-Skip 'transcode libx265' '-NoX265'
        }
    } else {
        Add-Fail 'real decrypt remux (-f mp4)' (Brief $rr.StdErr)
    }
}

Write-Host ''
Write-Host ("RESULT: pass=" + $script:pass + " fail=" + $script:fail + " skip=" + $script:skip + " warn=" + $script:warn)
if (-not $Keep) {
    try { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
} else {
    Add-Info ('workdir kept: ' + $WorkDir)
}
if ($script:fail -gt 0) { exit 1 }
exit 0
