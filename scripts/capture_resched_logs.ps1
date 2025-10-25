param(
  [switch]$Clear,
  [string]$OutFile = '.\resched_filtered.txt',
  [switch]$Copy
)

function Test-ADB {
  try {
    & adb version > $null 2>&1
    return $true
  } catch {
    Write-Error 'adb not found in PATH. Install Android Platform Tools and ensure adb is on PATH.'
    return $false
  }
}

if (-not (Test-ADB)) { exit 2 }

$filter = '\[ReschedDebug\]|\[Notif\]'
$outFull = Resolve-Path -LiteralPath $OutFile -ErrorAction SilentlyContinue
if (-not $outFull) { $outFull = Join-Path (Get-Location) $OutFile }

Write-Host ('Target output file: ' + $outFull)

if ($Clear) {
  Write-Host 'Clearing device logcat (adb logcat -c) ...'
  try {
    & adb logcat -c
    Write-Host 'Cleared logcat. Reproduce the app actions now (Reschedule now (debug), Send test now).'
  } catch {
    Write-Warning ('Failed to clear logcat: ' + $_.Exception.Message)
  }
  Read-Host -Prompt 'When ready, press Enter to capture logs (or Ctrl+C to cancel)'
}

Write-Host ('Capturing filtered logcat output to ' + $outFull + ' ...')
try {
  & adb logcat -d -v time | Select-String -Pattern $filter -AllMatches | ForEach-Object { $_.Line } | Out-File -FilePath $outFull -Encoding utf8
  Write-Host ('Capture complete — wrote filtered lines to ' + $outFull)
  if ($Copy) {
    try {
      Get-Content -LiteralPath $outFull -Raw | Set-Clipboard
      Write-Host 'Copied output to clipboard'
    } catch {
      Write-Warning ('Failed to copy to clipboard: ' + $_.Exception.Message)
    }
  }
} catch {
  Write-Error -Message ('Failed to capture logcat output: ' + $_.Exception.Message)
}

Write-Host 'If the file is empty: ensure the device has the updated debug build installed (run flutter run or install the debug APK).'
Write-Host 'Reproduce the UI actions and run this script again.'
