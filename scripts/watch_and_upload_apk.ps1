<#
Watch the Flutter APK output path and auto-create a GitHub Release with the APK when it appears/changes.

Usage:
  # Start watcher for debug APK (recommended while running `flutter run` in another terminal)
  .\scripts\watch_and_upload_apk.ps1

  # Provide repo explicitly (owner/repo) and a stable asset name if desired
  .\scripts\watch_and_upload_apk.ps1 -Repo "bibsadams/budgetbuddy" -StableName "app-latest.apk"

Notes:
- Requires GitHub CLI (`gh`) installed and authenticated (`gh auth login`).
- Creates a new Release per upload with tag prefix `apk-<timestamp>` (keeps uploads separate).
- By default watches `build\app\outputs\flutter-apk\app-debug.apk` then falls back to release APK if present.
- Run this in a separate terminal before running `flutter run` so the watcher picks up the first build.
#>
param(
    [string]$Repo = "",
    [string]$StableName = "",
    [int]$DebounceMs = 3000
)

function Fail([string]$msg) {
    Write-Error $msg
    exit 1
}

# Check gh
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Fail "GitHub CLI 'gh' not found. Install it from https://cli.github.com/ and run 'gh auth login'."
}

# Determine repo if not provided
if ([string]::IsNullOrWhiteSpace($Repo)) {
    $remote = git config --get remote.origin.url
    if ($remote -and $remote -match '[:/](?<owner>[^/]+)/(?<repo>[^.]+)\.git$') {
        $Repo = "$($matches.owner)/$($matches.repo)"
        Write-Host "Using repo: $Repo"
        # set default to simplify later gh calls
        gh repo set-default $Repo | Out-Null
    } else {
        Write-Warning "Could not determine remote.origin.url; pass -Repo owner/repo explicitly."
    }
}

# Paths to watch
$debugApk = Join-Path (Get-Location) 'build\app\outputs\flutter-apk\app-debug.apk'
$releaseApk = Join-Path (Get-Location) 'build\app\outputs\flutter-apk\app-release.apk'
$watchPath = Split-Path $debugApk
$filter = '*.apk'

Write-Host "Watching APK folder: $watchPath (debug+release). Will upload when an APK appears or is modified."

# Debounce mechanism
$lastEvent = [datetime]::MinValue
$timer = $null

function OnApkChanged {
    param($fullPath)

    # Wait briefly for file to settle (debounce)
    Start-Sleep -Milliseconds 500

    if (-not (Test-Path $fullPath)) {
        Write-Host "File disappeared before upload: $fullPath"
        return
    }

    $now = Get-Date
    if (($now - $lastEvent).TotalMilliseconds -lt $DebounceMs) {
        # ignore fast repeats
        return
    }
    $lastEvent = $now

    Write-Host "Detected APK: $fullPath"

    # Prepare a temp copy to upload so the watcher can continue
    $timestamp = $now.ToString('yyyyMMddHHmmss')
    if (-not [string]::IsNullOrWhiteSpace($StableName)) {
        $uploadName = $StableName
    } else {
        $uploadName = "$(Split-Path $fullPath -Leaf)"
    }

    $tempDir = Join-Path (Get-Location) "build\release_upload"
    if (-not (Test-Path $tempDir)) { New-Item -ItemType Directory -Path $tempDir | Out-Null }
    $tempApk = Join-Path $tempDir $uploadName

    try {
        Copy-Item -Path $fullPath -Destination $tempApk -Force
    } catch {
        Write-Error "Failed to copy APK: $_"
        return
    }

    $tag = "apk-$timestamp"
    $title = "APK $timestamp"
    Write-Host "Creating release $tag and uploading $uploadName..."

    $cmd = "gh release create $tag `"$tempApk`" --title `"$title`" --notes `"Automated APK upload ($uploadName)`""
    if ($Repo) {
        $cmd += " --repo $Repo"
    }

    Write-Host "Running: $cmd"
    $result = Invoke-Expression $cmd 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Error "gh release create failed: $result"
        return
    }

    # Print asset URL(s)
    try {
        $urls = gh release view $tag --repo $Repo --json assets -q '.assets[] | .browser_download_url' 2>&1
        Write-Host "Uploaded asset URLs:"
        $urls
    } catch {
        Write-Warning "Could not query release assets: $_"
    }
}

# FileSystemWatcher
$fsw = New-Object System.IO.FileSystemWatcher
$fsw.Path = $watchPath
$fsw.Filter = $filter
$fsw.IncludeSubdirectories = $false
$fsw.EnableRaisingEvents = $true

Register-ObjectEvent -InputObject $fsw -EventName Created -Action {
    $name = $Event.SourceEventArgs.Name
    $fullPath = Join-Path $Event.SourceEventArgs.FullPath ''
    # Only respond to debug/release apk names
    if ($name -in @('app-debug.apk','app-release.apk')) {
        OnApkChanged $fullPath
    }
}

Register-ObjectEvent -InputObject $fsw -EventName Changed -Action {
    $name = $Event.SourceEventArgs.Name
    $fullPath = Join-Path $Event.SourceEventArgs.FullPath ''
    if ($name -in @('app-debug.apk','app-release.apk')) {
        OnApkChanged $fullPath
    }
}

Write-Host "Watcher running. Press Ctrl+C to stop. Build your app (flutter run or flutter build apk) to trigger uploads."

# Keep script alive
try {
    while ($true) { Start-Sleep -Seconds 1 }
} finally {
    Unregister-Event -SourceIdentifier * -ErrorAction SilentlyContinue
    $fsw.Dispose()
}
