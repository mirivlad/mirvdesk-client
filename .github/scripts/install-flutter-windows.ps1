param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('x64', 'arm64')]
    [string]$Arch,
    [Parameter(Mandatory = $true)]
    [string]$Version
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-PeMachine {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Expected binary is missing: $Path"
    }
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $reader = [System.IO.BinaryReader]::new($stream)
        if ($reader.ReadUInt16() -ne 0x5A4D) {
            throw "File is not a PE binary (missing MZ header): $Path"
        }
        $stream.Position = 0x3C
        $peOffset = $reader.ReadInt32()
        if ($peOffset -le 0 -or $peOffset -ge $stream.Length - 6) {
            throw "File has an invalid PE header offset: $Path"
        }
        $stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) {
            throw "File is not a PE binary (missing PE signature): $Path"
        }
        return [int]$reader.ReadUInt16()
    } finally {
        $stream.Dispose()
    }
}

function Assert-PeMachine {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][int]$ExpectedMachine,
        [Parameter(Mandatory = $true)][string]$Label
    )
    $actual = Get-PeMachine -Path $Path
    if ($actual -ne $ExpectedMachine) {
        throw ("{0} has PE machine 0x{1:X4}, expected 0x{2:X4}: {3}" -f $Label, $actual, $ExpectedMachine, $Path)
    }
    Write-Host ("Verified {0} PE machine 0x{1:X4}: {2}" -f $Label, $actual, $Path)
}

$expectedHost = if ($Arch -eq 'arm64') { 'ARM64' } else { 'AMD64' }
$hostArch = $env:PROCESSOR_ARCHITECTURE
if ($hostArch -ne $expectedHost) {
    throw "Host architecture mismatch: $Arch Flutter SDK requires $expectedHost, runner reports $hostArch"
}
$expectedMachine = if ($Arch -eq 'arm64') { 0xAA64 } else { 0x8664 }

$manifestUrl = 'https://storage.googleapis.com/flutter_infra_release/releases/releases_windows.json'
$manifest = Invoke-RestMethod -Uri $manifestUrl
$release = @($manifest.releases | Where-Object {
    $_.version -eq $Version -and $_.channel -eq 'stable'
}) | Select-Object -Last 1
if ($null -eq $release -or -not $release.archive) {
    throw "No stable Windows Flutter archive found for version $Version"
}
if ($release.sha256 -notmatch '^[0-9a-fA-F]{64}$') {
    throw "Flutter release manifest has an invalid SHA-256 for version $Version"
}
$expectedSha256 = $release.sha256.ToLowerInvariant()
$archiveUrl = "https://storage.googleapis.com/flutter_infra_release/releases/$($release.archive)"

$cacheRoot = 'C:\hostedtoolcache\windows\flutter'
$flutterRoot = Join-Path $cacheRoot "stable-$Version-$Arch"
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$tempDir = Join-Path $tempRoot ("flutter-extract-$Version-$Arch-" + [guid]::NewGuid().ToString('N'))
$zipPath = Join-Path $tempRoot "flutter-windows-$Version-$Arch.zip"

Write-Host "Installing Flutter $Version ($Arch) on $hostArch from $archiveUrl"
$curlPath = Join-Path $env:SystemRoot 'System32\curl.exe'
if (-not (Test-Path -LiteralPath $curlPath)) {
    $curlCommand = Get-Command curl.exe -ErrorAction SilentlyContinue
    $curlPath = if ($curlCommand) { $curlCommand.Source } else { '' }
}
if ($curlPath) {
    & $curlPath --fail --location --retry 5 --retry-delay 5 --silent --show-error --output $zipPath $archiveUrl
    if ($LASTEXITCODE -ne 0) {
        throw "curl.exe failed to download Flutter $Version with exit code $LASTEXITCODE"
    }
} else {
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $archiveUrl -OutFile $zipPath
}

$actualSha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualSha256 -ne $expectedSha256) {
    Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
    throw "Flutter archive SHA-256 mismatch: expected $expectedSha256, got $actualSha256"
}
Write-Host "Verified Flutter archive SHA-256: $actualSha256"

New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
try {
    $sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($sevenZip) {
        Write-Host "Extracting Flutter archive with 7z: $($sevenZip.Source)"
        & $sevenZip.Source x $zipPath "-o$tempDir" -y -bd | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "7z.exe extraction failed with exit code $LASTEXITCODE"
        }
    } else {
        Write-Host 'Extracting Flutter archive with PowerShell Expand-Archive'
        Expand-Archive -LiteralPath $zipPath -DestinationPath $tempDir -Force
    }
    $extractedRoot = Join-Path $tempDir 'flutter'
    $extractedFlutter = Join-Path $extractedRoot 'bin\flutter.bat'
    if (-not (Test-Path -LiteralPath $extractedFlutter -PathType Leaf)) {
        throw "Flutter archive extraction did not produce flutter\bin\flutter.bat"
    }
    New-Item -ItemType Directory -Path $cacheRoot -Force | Out-Null
    if (Test-Path -LiteralPath $flutterRoot) {
        Remove-Item -LiteralPath $flutterRoot -Recurse -Force
    }
    Move-Item -LiteralPath $extractedRoot -Destination $flutterRoot
    Write-Host "Installed Flutter SDK at $flutterRoot"
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
}

$env:FLUTTER_ROOT = $flutterRoot
$pubCache = Join-Path $flutterRoot '.pub-cache'
New-Item -ItemType Directory -Path (Join-Path $pubCache 'bin') -Force | Out-Null
$env:PUB_CACHE = $pubCache
$env:Path = "$flutterRoot\bin;$pubCache\bin;$env:Path"
Add-Content -LiteralPath $env:GITHUB_ENV -Value "FLUTTER_ROOT=$flutterRoot"
Add-Content -LiteralPath $env:GITHUB_ENV -Value "PUB_CACHE=$pubCache"
Add-Content -LiteralPath $env:GITHUB_PATH -Value (Join-Path $flutterRoot 'bin')
Add-Content -LiteralPath $env:GITHUB_PATH -Value (Join-Path $pubCache 'bin')
Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "flutter-root=$flutterRoot"

$flutterBat = Join-Path $flutterRoot 'bin\flutter.bat'
$dartBat = Join-Path $flutterRoot 'bin\dart.bat'
$updateDartSdk = Join-Path $flutterRoot 'bin\internal\update_dart_sdk.ps1'
foreach ($required in @($flutterBat, $dartBat, $updateDartSdk, (Join-Path $flutterRoot 'bin\cache\engine.stamp'))) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "Flutter installation is incomplete; missing required file: $required"
    }
}

if ($Arch -eq 'arm64') {
    Write-Host 'Replacing bundled x64 Dart SDK with the native Windows ARM64 Dart SDK'
    Remove-Item -LiteralPath (Join-Path $flutterRoot 'bin\cache\engine-dart-sdk.stamp') -Force -ErrorAction SilentlyContinue
    $LASTEXITCODE = 0
    & $updateDartSdk
    if ($LASTEXITCODE -ne 0) {
        throw "update_dart_sdk.ps1 failed with exit code $LASTEXITCODE"
    }
}

$expectedDartMarker = if ($Arch -eq 'arm64') { 'windows_arm64' } else { 'windows_x64' }
$dartExe = Join-Path $flutterRoot 'bin\cache\dart-sdk\bin\dart.exe'
Assert-PeMachine -Path $dartExe -ExpectedMachine $expectedMachine -Label 'Dart SDK dart.exe'

$LASTEXITCODE = 0
$dartVersionOutput = (& $dartBat --version 2>&1 | Out-String).Trim()
Write-Host $dartVersionOutput
if ($LASTEXITCODE -ne 0) {
    throw "dart --version failed with exit code $LASTEXITCODE"
}
if ($dartVersionOutput -notmatch $expectedDartMarker) {
    throw "Unexpected Dart architecture: expected $expectedDartMarker, got: $dartVersionOutput"
}

$LASTEXITCODE = 0
$flutterVersionOutput = (& $flutterBat --version 2>&1 | Out-String)
Write-Host $flutterVersionOutput
if ($LASTEXITCODE -ne 0) {
    throw "flutter --version failed with exit code $LASTEXITCODE"
}
if ($flutterVersionOutput -notmatch ("Flutter\s+" + [regex]::Escape($Version) + "\b")) {
    throw "Unexpected Flutter version: expected $Version, got: $flutterVersionOutput"
}

$LASTEXITCODE = 0
& $flutterBat precache --windows
if ($LASTEXITCODE -ne 0) {
    throw "flutter precache --windows failed with exit code $LASTEXITCODE"
}

$engineFolder = if ($Arch -eq 'arm64') { 'windows-arm64-release' } else { 'windows-x64-release' }
$engineDir = Join-Path $flutterRoot "bin\cache\artifacts\engine\$engineFolder"
$engineDll = Join-Path $engineDir 'flutter_windows.dll'
if (-not (Test-Path -LiteralPath $engineDll -PathType Leaf)) {
    throw "Expected $engineFolder engine artifacts were not installed: $engineDll"
}
Assert-PeMachine -Path $engineDll -ExpectedMachine $expectedMachine -Label "Flutter Windows engine ($engineFolder)"

Write-Host "Flutter $Version ($Arch) verified: host=$hostArch, Dart=$expectedDartMarker, engine=$engineFolder"
