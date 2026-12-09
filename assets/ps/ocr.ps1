# dsh-search-out - offline OCR via Windows.Media.Ocr
#
# Called by lib/ocr.js:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File ocr.ps1 -Path FILE.png [-Json] [-Lang zh-Hans-CN]
#
# stdout (UTF-8):
#   default   recognized text, lines separated by \n
#   -Json     {"engine":"zh-Hans-CN","width":..,"height":..,"text":"..","lines":[{"text":"..","x":0,"y":0,"w":0,"h":0}]}
#
# exit codes: 0 ok / 2 bad input / 3 no recognizer installed / 4 recognition failed
#
# Notes (hard-won):
#   1) Do NOT compile C# with Add-Type that does `using Windows.Media.Ocr`:
#      Windows PowerShell 5.1 does not feed WinMD metadata to the C# compiler and
#      fails with "namespace Windows.Graphics does not exist". Use the PowerShell
#      WinRT type projection (ContentType=WindowsRuntime) plus the reflection-based
#      AsTask generic below.
#   2) For CJK, Windows OCR emits one word per glyph, so Line.Text looks like
#      "shijie nihao" with spaces between every glyph. MergeCjkSpaces fixes it.
#   3) Never put the image inside the DSH sandbox workspace: WinRT StorageFile goes
#      through a broker that cannot read sandboxed ACLs (0x80070005). lib/tmp.js
#      always uses %TEMP%.

param(
  [Parameter(Mandatory = $true)][string]$Path,
  [switch]$Json,
  [string]$Lang = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if (-not (Test-Path -LiteralPath $Path)) {
  [Console]::Error.WriteLine('ocr: file not found: ' + $Path)
  exit 2
}

Add-Type -AssemblyName System.Runtime.WindowsRuntime | Out-Null

$asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]

function Await($WinRtTask, $ResultType) {
  $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
  $netTask = $asTask.Invoke($null, @($WinRtTask))
  $netTask.Wait(-1) | Out-Null
  $netTask.Result
}

# Touch each WinRT type once so the projection is loaded for later use.
[Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime] | Out-Null
[Windows.Storage.FileAccessMode, Windows.Storage, ContentType = WindowsRuntime] | Out-Null
[Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime] | Out-Null
[Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime] | Out-Null
[Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime] | Out-Null

# Collapse spaces that sit between two CJK glyphs (and around ASCII punctuation there).
function MergeCjkSpaces([string]$text) {
  if ([string]::IsNullOrEmpty($text)) { return $text }
  $cjk = '[\u3000-\u303F\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uFF00-\uFFEF]'
  $pattern = '(?<=' + $cjk + ')[ \t]+(?=' + $cjk + ')'
  $pattern2 = '(?<=' + $cjk + ')[ \t]+(?=[,.;:!?])|(?<=[,.;:!?])[ \t]+(?=' + $cjk + ')'
  $out = [regex]::Replace($text, $pattern, '')
  return [regex]::Replace($out, $pattern2, '')
}

try {
  $full = (Resolve-Path -LiteralPath $Path).Path
  $file = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync($full)) ([Windows.Storage.StorageFile])
  $stream = Await ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
  $decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
  $bitmap = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
} catch {
  [Console]::Error.WriteLine('ocr: cannot decode image: ' + $_.Exception.Message)
  exit 4
}

$engine = $null
if ($Lang -ne '') {
  try {
    $wanted = New-Object Windows.Globalization.Language $Lang
    if ([Windows.Media.Ocr.OcrEngine]::IsLanguageSupported($wanted)) {
      $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($wanted)
    }
  } catch { }
}
if ($null -eq $engine) {
  foreach ($tag in @('zh-Hans-CN', 'zh-Hans', 'zh-CN')) {
    try {
      $lang = New-Object Windows.Globalization.Language $tag
      if ([Windows.Media.Ocr.OcrEngine]::IsLanguageSupported($lang)) {
        $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($lang)
        if ($null -ne $engine) { break }
      }
    } catch { }
  }
}
if ($null -eq $engine) { $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages() }
if ($null -eq $engine) {
  $available = [Windows.Media.Ocr.OcrEngine]::AvailableRecognizerLanguages
  if ($available.Count -gt 0) { $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($available[0]) }
}
if ($null -eq $engine) {
  [Console]::Error.WriteLine('ocr: no OCR recognizer installed')
  exit 3
}

try {
  $result = Await ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
} catch {
  [Console]::Error.WriteLine('ocr: recognition failed: ' + $_.Exception.Message)
  exit 4
}

$lines = New-Object System.Collections.ArrayList
$textParts = New-Object System.Collections.ArrayList
foreach ($line in $result.Lines) {
  $words = New-Object System.Collections.ArrayList
  $x = [double]::MaxValue
  $y = [double]::MaxValue
  $right = 0.0
  $bottom = 0.0
  foreach ($word in $line.Words) {
    [void]$words.Add($word.Text)
    $r = $word.BoundingRect
    if ($r.X -lt $x) { $x = $r.X }
    if ($r.Y -lt $y) { $y = $r.Y }
    if (($r.X + $r.Width) -gt $right) { $right = $r.X + $r.Width }
    if (($r.Y + $r.Height) -gt $bottom) { $bottom = $r.Y + $r.Height }
  }
  if ($words.Count -eq 0) { continue }
  $merged = MergeCjkSpaces ($words -join ' ')
  [void]$textParts.Add($merged)
  $entry = [pscustomobject]@{
    text = $merged
    x = [int][math]::Round($x)
    y = [int][math]::Round($y)
    w = [int][math]::Round($right - $x)
    h = [int][math]::Round($bottom - $y)
  }
  [void]$lines.Add($entry)
}

$text = ($textParts -join "`n")

if ($Json) {
  $payload = [pscustomobject]@{
    engine = $engine.RecognizerLanguage.LanguageTag
    width = $decoder.PixelWidth
    height = $decoder.PixelHeight
    text = $text
    lines = $lines
  }
  $out = ConvertTo-Json -InputObject $payload -Depth 6 -Compress
} else {
  $out = $text
}

$stdout = [Console]::OpenStandardOutput()
$bytes = [System.Text.Encoding]::UTF8.GetBytes($out + "`n")
$stdout.Write($bytes, 0, $bytes.Length)
$stdout.Flush()