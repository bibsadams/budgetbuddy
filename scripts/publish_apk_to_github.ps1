<#
Builds a release APK and uploads it to GitHub Releases using the GitHub CLI (gh).

Prerequisites:
- Flutter SDK in PATH
- GitHub CLI (gh) installed and authenticated (run `gh auth login` once)
- From the repo root when running this script

Usage:
  # Use an auto-generated tag
  .\scripts\publish_apk_to_github.ps1

  # Provide a tag name (e.g. v1.2.0 or apk-20251024)
  .\scripts\publish_apk_to_github.ps1 -Tag "v1.2.0"

Outputs:
- Creates a GitHub Release with the tag and uploads the APK as an asset.
- Prints the Release and APK download URLs.
#>
param(
    [string]$Tag = "",
    [switch]$Debug,
    [string]$StableName = "",
    [switch]$UpdateLatest
)

function Fail($msg) {
    Write-Error $msg
    exit 1
}

# Ensure we're in repo root (simple check)
if (-not (Test-Path -Path "pubspec.yaml")) {
    Fail "Cannot find pubspec.yaml. Run this script from the repository root."
}

# Determine tag name
if ([string]::IsNullOrWhiteSpace($Tag)) {
    $Tag = "apk-$(Get-Date -Format yyyyMMddHHmmss)"
}

Write-Host "Using tag: $Tag"

# Build the release APK
Write-Host "Running flutter pub get..."
$pub = flutter pub get
if ($LASTEXITCODE -ne 0) { Fail "flutter pub get failed" }

if ($Debug) {
    Write-Host "Building debug APK... (faster)"
    $build = flutter build apk --debug
    if ($LASTEXITCODE -ne 0) { Fail "flutter build apk (debug) failed" }
    $apkPath = Join-Path -Path (Get-Location) -ChildPath "build\app\outputs\flutter-apk\app-debug.apk"
} else {
    Write-Host "Building release APK... (this may take a few minutes)"
    $build = flutter build apk --release --no-shrink
    if ($LASTEXITCODE -ne 0) { Fail "flutter build apk failed" }
    $apkPath = Join-Path -Path (Get-Location) -ChildPath "build\app\outputs\flutter-apk\app-release.apk"
}
if (-not (Test-Path -Path $apkPath)) {
    Fail "APK not found at expected path: $apkPath"
}

# Check gh is installed
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Fail "GitHub CLI 'gh' is not installed or not on PATH. Install it from https://cli.github.com/ and run 'gh auth login' to authenticate."
}

# Prepare upload path (optionally rename for stable filename)
Write-Host "Preparing APK for upload..."
if (-not [string]::IsNullOrWhiteSpace($StableName)) {
    $tempDir = Join-Path -Path (Get-Location) -ChildPath "build\release_upload"
    if (-not (Test-Path -Path $tempDir)) { New-Item -ItemType Directory -Path $tempDir | Out-Null }
    $destApk = Join-Path -Path $tempDir -ChildPath $StableName
    Copy-Item -Path $apkPath -Destination $destApk -Force
    $uploadPath = $destApk
} else {
    $uploadPath = $apkPath
}

# If UpdateLatest is requested, upload/replace asset on the latest release
if ($UpdateLatest) {
    Write-Host "Attempting to update the latest release with the APK asset..."
    # Try to get the most recent release tag
    try {
        $latestTag = gh release list --limit 1 --json tagName -q ".[0].tagName" 2>$null
    } catch {
        $latestTag = $null
    }
    if (-not [string]::IsNullOrWhiteSpace($latestTag)) {
        Write-Host "Latest release tag found: $latestTag"
    Write-Host "Uploading APK to release: $latestTag"
    & gh release upload $latestTag $uploadPath --clobber
    if ($LASTEXITCODE -ne 0) { Fail "gh release upload failed" }
    Write-Host "Updated release: https://github.com/<owner>/<repo>/releases/tag/$latestTag (verify in your repo)"
    } else {
        Write-Warning "No existing release found — creating a new release with tag: $Tag"
        if ([string]::IsNullOrWhiteSpace($Tag)) { $Tag = "apk-$(Get-Date -Format yyyyMMddHHmmss)" }
    Write-Host "Creating release: $Tag"
    & gh release create $Tag $uploadPath --title $Tag --notes 'Automated APK build uploaded by script'
    if ($LASTEXITCODE -ne 0) { Fail "gh release create failed" }
    }
} else {
    # Default behavior: create a new release with the built APK
    Write-Host "Creating GitHub release '$Tag' and uploading APK..."
    if ([string]::IsNullOrWhiteSpace($Tag)) { $Tag = "apk-$(Get-Date -Format yyyyMMddHHmmss)" }
    Write-Host "Creating release: $Tag"
    & gh release create $Tag $uploadPath --title $Tag --notes 'Automated APK build uploaded by script'
    if ($LASTEXITCODE -ne 0) { Fail "gh release create failed" }
}

# Get repo owner/name
$remoteUrl = git config --get remote.origin.url
if (-not $remoteUrl) {
    Write-Warning "Could not read remote.origin.url; constructing URLs without owner/repo."
    $repoPart = ""
} else {
    # remote could be git@github.com:owner/repo.git or https://github.com/owner/repo.git
    if ($remoteUrl -match ":(?<owner>[^/]+)/(?<repo>[^.]+)\.git$") {
        $owner = $matches['owner']; $repo = $matches['repo'];
    } elseif ($remoteUrl -match "/(?<owner>[^/]+)/(?<repo>[^.]+)\.git$") {
        $owner = $matches['owner']; $repo = $matches['repo'];
    } else {
        $owner = ""; $repo = ""
    }
    if ($owner -and $repo) { $repoPart = "$owner/$repo" } else { $repoPart = "" }
}

# Print expected URLs
if ($repoPart) {
    $assetName = (Split-Path -Path $apkPath -Leaf)
    $releaseUrl = "https://github.com/$repoPart/releases/tag/$Tag"
    $assetUrl = "https://github.com/$repoPart/releases/download/$Tag/$assetName"
    Write-Host "Release: $releaseUrl"
    Write-Host "APK asset: $assetUrl"
    } else {
    Write-Host "Created release: $Tag. Open the Releases page for your repository to find the APK asset."
}

Write-Host "Done."
