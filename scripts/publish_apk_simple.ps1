# Simple build-and-upload script
param(
  [switch]$Debug,
  [string]$AssetName = "app-latest.apk"
)

function Fail([string]$msg) { Write-Error $msg; exit 1 }

if (-not (Test-Path -Path "pubspec.yaml")) { Fail "Run this from the repository root" }

Write-Host "Running flutter pub get"
flutter pub get
if ($LASTEXITCODE -ne 0) { Fail "flutter pub get failed" }

if ($Debug) {
  Write-Host "Building debug APK"
  flutter build apk --debug
  if ($LASTEXITCODE -ne 0) { Fail "flutter build apk --debug failed" }
  $apk = Join-Path (Get-Location) "build\app\outputs\flutter-apk\app-debug.apk"
} else {
  Write-Host "Building release APK"
  flutter build apk --release --no-shrink
  if ($LASTEXITCODE -ne 0) { Fail "flutter build apk --release failed" }
  $apk = Join-Path (Get-Location) "build\app\outputs\flutter-apk\app-release.apk"
}

if (-not (Test-Path $apk)) { Fail "APK not found: $apk" }

# Copy to stable name
$destDir = Join-Path (Get-Location) "build\release_upload"
if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir | Out-Null }
$dest = Join-Path $destDir $AssetName
Copy-Item -Path $apk -Destination $dest -Force

# Get latest release tag
try {
  $latest = gh release list --limit 1 --json tagName -q ".[0].tagName" 2>$null
} catch {
  $latest = $null
}
if ([string]::IsNullOrWhiteSpace($latest)) {
  Write-Host "No existing release found; creating new release with generated tag"
  $tag = "apk-$(Get-Date -Format yyyyMMddHHmmss)"
  & gh release create $tag $dest --title $tag --notes "Automated APK upload"
  if ($LASTEXITCODE -ne 0) { Fail "gh release create failed" }
  Write-Host "Created release: $tag"
} else {
  Write-Host "Uploading to latest release: $latest"
  & gh release upload $latest $dest --clobber
  if ($LASTEXITCODE -ne 0) { Fail "gh release upload failed" }
  Write-Host "Uploaded asset to release: $latest"
}

Write-Host "Done."
