<#
.SYNOPSIS
    One-click build, live openlist.exe verification, and installer packaging script for OpenList Drive (Windows).
.EXAMPLE
    .\scripts\build-windows.ps1
    .\scripts\build-windows.ps1 -Arch arm64 -SkipTests
#>
param(
    [ValidateSet("x64", "arm64")]
    [string]$Arch = "x64",
    [string]$Configuration = "Release",
    [string]$Version = "1.0.0",
    [switch]$SkipTests,
    [switch]$SkipInstaller
)

$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$ManifestPath = Join-Path $RepoRoot "shared\openlist-core-manifest.json"
$Manifest = Get-Content $ManifestPath -Raw | ConvertFrom-Json

$PlatformKey = if ($Arch -eq "arm64") { "windows-arm64" } else { "windows-amd64" }
$Rid = if ($Arch -eq "arm64") { "win-arm64" } else { "win-x64" }
$MsBuildPlatform = if ($Arch -eq "arm64") { "ARM64" } else { "x64" }

$ArtifactInfo = $Manifest.assets.$PlatformKey
$VendorDir = Join-Path $RepoRoot "Vendor\openlist-win"
$OpenListExe = Join-Path $VendorDir "openlist.exe"

Write-Host "=== [1/5] Preparing OpenList Core $($Manifest.version) & rclone ($PlatformKey) ===" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $VendorDir | Out-Null
if (-not (Test-Path $OpenListExe)) {
    $ZipPath = Join-Path $VendorDir $ArtifactInfo.fileName
    Write-Host "Downloading $($ArtifactInfo.url) ..."
    Invoke-WebRequest -Uri $ArtifactInfo.url -OutFile $ZipPath -UseBasicParsing
    $ActualHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ActualHash -ne $ArtifactInfo.sha256.ToLowerInvariant()) {
        Remove-Item -Force $ZipPath
        throw "SHA-256 mismatch for $($ArtifactInfo.fileName)! Expected $($ArtifactInfo.sha256), got $ActualHash"
    }
    Write-Host "SHA-256 verified: $ActualHash" -ForegroundColor Green
    Expand-Archive -Path $ZipPath -DestinationPath $VendorDir -Force
    Remove-Item -Force $ZipPath
}

$RcloneManifestPath = Join-Path $RepoRoot "shared\rclone-manifest.json"
$RcloneManifest = Get-Content $RcloneManifestPath -Raw | ConvertFrom-Json
$RcloneArt = $RcloneManifest.assets.$Rid
$RcloneVendorDir = Join-Path $RepoRoot "Vendor\rclone-$Rid"
$RcloneExe = Join-Path $RcloneVendorDir "rclone.exe"
New-Item -ItemType Directory -Force -Path $RcloneVendorDir | Out-Null
if (-not (Test-Path $RcloneExe)) {
    $RcloneZip = Join-Path $RcloneVendorDir $RcloneArt.fileName
    Write-Host "Downloading rclone $($RcloneManifest.version) ($Rid): $($RcloneArt.url) ..."
    Invoke-WebRequest -Uri $RcloneArt.url -OutFile $RcloneZip -UseBasicParsing
    $RcloneHash = (Get-FileHash -Path $RcloneZip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($RcloneHash -ne $RcloneArt.sha256.ToLowerInvariant()) {
        Remove-Item -Force $RcloneZip
        throw "SHA-256 mismatch for $($RcloneArt.fileName)! Expected $($RcloneArt.sha256), got $RcloneHash"
    }
    Write-Host "rclone SHA-256 verified: $RcloneHash" -ForegroundColor Green
    $ExtractTmp = Join-Path $RcloneVendorDir "_extract"
    if (Test-Path $ExtractTmp) { Remove-Item -Recurse -Force $ExtractTmp }
    Expand-Archive -Path $RcloneZip -DestinationPath $ExtractTmp -Force
    $ExtractedExe = Join-Path $ExtractTmp $RcloneArt.binaryInsideZip
    if (-not (Test-Path $ExtractedExe)) { throw "Missing extracted rclone binary at $ExtractedExe" }
    Copy-Item $ExtractedExe $RcloneExe -Force
    Remove-Item -Recurse -Force $ExtractTmp
    Remove-Item -Force $RcloneZip
}
if ($Arch -eq "x64") {
    $rcloneVerOut = & $RcloneExe version
    if ($LASTEXITCODE -ne 0) { throw "rclone.exe version smoke test failed" }
    $rcloneVerOut | Select-Object -First 2
}

$SlnPath = Join-Path $RepoRoot "windows\OpenListDrive.Windows.sln"
Write-Host "=== [2/5] Building Windows Solution ($Configuration | $MsBuildPlatform) ===" -ForegroundColor Cyan
dotnet restore $SlnPath -p:Platform=$MsBuildPlatform
if ($LASTEXITCODE -ne 0) { throw "dotnet restore failed" }
dotnet build $SlnPath -c $Configuration -p:Platform=$MsBuildPlatform --no-restore
if ($LASTEXITCODE -ne 0) { throw "dotnet build failed" }

if (-not $SkipTests -and $Arch -eq "x64") {
    Write-Host "=== [3/5] Running Live xUnit Tests against Real Windows openlist.exe ===" -ForegroundColor Cyan
    $env:OPENLIST_WIN_EXE = $OpenListExe
    dotnet test (Join-Path $RepoRoot "windows\tests\OpenListDrive.Core.Tests\OpenListDrive.Core.Tests.csproj") -c $Configuration --verbosity normal
    if ($LASTEXITCODE -ne 0) { throw "dotnet test failed" }
    dotnet test (Join-Path $RepoRoot "windows\tests\OpenListDrive.SDK.Tests\OpenListDrive.SDK.Tests.csproj") -c $Configuration --verbosity normal
    if ($LASTEXITCODE -ne 0) { throw "dotnet test failed" }
    dotnet test (Join-Path $RepoRoot "windows\tests\OpenListDrive.SyncEngine.Tests\OpenListDrive.SyncEngine.Tests.csproj") -c $Configuration --verbosity normal
    if ($LASTEXITCODE -ne 0) { throw "dotnet test failed" }
}

Write-Host "=== [4/5] Publishing Self-Contained WinUI 3 App ($Rid) ===" -ForegroundColor Cyan
$DistDir = Join-Path $RepoRoot "dist\$Rid"
$AppOutDir = Join-Path $DistDir "app"
if (Test-Path $DistDir) { Remove-Item -Recurse -Force $DistDir }
New-Item -ItemType Directory -Force -Path $AppOutDir | Out-Null

dotnet publish (Join-Path $RepoRoot "windows\src\OpenListDrive.App\OpenListDrive.App.csproj") `
    -c $Configuration `
    -r $Rid `
    -p:Platform=$MsBuildPlatform `
    --self-contained true `
    -p:WindowsPackageType=None `
    -p:EnableMsixTooling=true `
    -p:WindowsAppSDKSelfContained=true `
    -o $AppOutDir
if ($LASTEXITCODE -ne 0 -or -not (Test-Path "$AppOutDir/OpenListDrive.exe")) { throw "Missing published OpenListDrive.exe" }

python "$RepoRoot/scripts/check-reader-package.py" "$AppOutDir/Assets/BookReader"
if ($LASTEXITCODE -ne 0) { throw "Invalid published reader assets" }

python "$RepoRoot/scripts/package-cinema.py" "$AppOutDir" "$Arch"
if ($LASTEXITCODE -ne 0) { throw "Cinema verification failed" }

Copy-Item $OpenListExe (Join-Path $AppOutDir "openlist.exe") -Force
Copy-Item $RcloneExe (Join-Path $AppOutDir "rclone.exe") -Force
$GlassEngineVendor = Join-Path $RepoRoot "Vendor\glass-engine-$Rid\glass-engine.exe"
if (-not (Test-Path $GlassEngineVendor) -and (Get-Command go -ErrorAction SilentlyContinue)) {
    Write-Host "Building unified Go Glass Engine ($Rid)..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path (Split-Path $GlassEngineVendor) | Out-Null
    Push-Location (Join-Path $RepoRoot "engine-go")
    $env:CGO_ENABLED = "0"
    $env:GOOS = "windows"
    $env:GOARCH = if ($Arch -eq "arm64") { "arm64" } else { "amd64" }
    go build -trimpath -ldflags="-s -w" -o $GlassEngineVendor ./cmd/glass-engine
    Pop-Location
}
if (Test-Path $GlassEngineVendor) {
    $BinOut = Join-Path $AppOutDir "Binaries"
    New-Item -ItemType Directory -Force -Path $BinOut | Out-Null
    Copy-Item $GlassEngineVendor (Join-Path $BinOut "glass-engine.exe") -Force
    Write-Host "Bundled unified Go backend: Binaries\glass-engine.exe" -ForegroundColor Green
}
$KmpDll = Join-Path $RepoRoot "shared-core\build\bin\mingwX64\releaseShared\openlist_shared_core.dll"
if ($Arch -eq "x64" -and (Test-Path $KmpDll)) {
    Copy-Item $KmpDll (Join-Path $AppOutDir "openlist_shared_core.dll") -Force
    Write-Host "Bundled KMP shared-core native DLL: openlist_shared_core.dll" -ForegroundColor Green
}
if (-not (Test-Path (Join-Path $AppOutDir "Assets\OpenListDrive.ico"))) { throw "Missing bundled Windows icon Assets\OpenListDrive.ico" }
Copy-Item (Join-Path $RepoRoot "LICENSE") (Join-Path $AppOutDir "LICENSE") -Force
Copy-Item (Join-Path $RepoRoot "THIRD_PARTY_NOTICES.md") (Join-Path $AppOutDir "THIRD_PARTY_NOTICES.md") -Force

Write-Host "=== [5/5] Packaging Portable ZIP & Setup.exe Installer ===" -ForegroundColor Cyan
$PortableZip = Join-Path $DistDir "OpenListDrive-$Version-$Rid-Portable.zip"
Compress-Archive -Path "$AppOutDir\*" -DestinationPath $PortableZip -Force
Write-Host "Portable archive created: $PortableZip" -ForegroundColor Green

if (-not $SkipInstaller -and $Arch -eq "x64") {
    $Iscc = Get-Command iscc.exe -ErrorAction SilentlyContinue
    if (-not $Iscc) {
        $Candidate = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
        if (Test-Path $Candidate) { $Iscc = $Candidate }
    }
    if ($Iscc) {
        $IssPath = Join-Path $RepoRoot "windows\installer\OpenListDrive.iss"
        & $Iscc "/DAppVersion=$Version" "/DAppArch=$Arch" "/DPublishDir=$AppOutDir" "/DOutputDir=$DistDir" $IssPath
        Write-Host "Setup.exe created in $DistDir" -ForegroundColor Green
    } else {
        Write-Warning "Inno Setup (ISCC.exe) not found; skipped Setup.exe creation (Portable ZIP is ready)."
    }
}

if (-not $SkipInstaller -and $Arch -eq "x64" -and -not (Test-Path "$DistDir/OpenListDrive-$Version-$Rid-Setup.exe")) { throw "Missing Setup.exe" }

$SumsFile = Join-Path $DistDir "SHA256SUMS.txt"
Get-ChildItem $DistDir -File | Where-Object { $_.Extension -in ".exe", ".zip" } | ForEach-Object {
    $h = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "$h  $($_.Name)"
} | Set-Content $SumsFile -Encoding UTF8

Write-Host "Build completed successfully! Artifacts in: $DistDir" -ForegroundColor Green
