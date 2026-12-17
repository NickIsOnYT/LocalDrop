$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$builds = Join-Path $root 'builds'

function Copy-WindowsRelease {
    param(
        [string]$OutputDirectory,
        [string]$ExecutableName
    )

    $windowsSource = Join-Path $root 'build\windows\x64\runner\Release'
    $windowsExecutable = Join-Path $windowsSource 'localdrop.exe'
    if (-not (Test-Path $windowsExecutable)) {
        throw "Windows executable not found in $windowsSource."
    }

    $windowsOutput = Join-Path $builds $OutputDirectory
    New-Item -ItemType Directory -Path $windowsOutput -Force | Out-Null
    foreach ($previousName in @(
        'localdrop.exe',
        'LocalDrop.exe',
        'LocalDrop-Windows.exe',
        'LocalDrop-Server.exe'
    )) {
        $previousExecutable = Join-Path $windowsOutput $previousName
        if (Test-Path $previousExecutable) {
            Remove-Item -LiteralPath $previousExecutable -Force
        }
    }
    Get-ChildItem -Path $windowsSource -Force |
        Where-Object { $_.Name -ne 'localdrop.exe' } |
        ForEach-Object {
            Copy-Item -Path $_.FullName -Destination $windowsOutput -Recurse -Force
        }
    Copy-Item -Path $windowsExecutable `
        -Destination (Join-Path $windowsOutput $ExecutableName) -Force
}

Push-Location $root
try {
    flutter pub get
    if ($LASTEXITCODE -ne 0) {
        throw 'Dependency resolution failed.'
    }

    Remove-Item Env:LOCALDROP_SERVER_BUILD -ErrorAction SilentlyContinue
    flutter build windows --release --target lib\main.dart
    if ($LASTEXITCODE -ne 0) {
        throw 'Windows x64 build failed.'
    }
    Copy-WindowsRelease -OutputDirectory 'windows-x64' `
        -ExecutableName 'LocalDrop-Windows.exe'
    Copy-Item -Path (Join-Path $root 'allow-firewall.ps1') `
        -Destination (Join-Path $builds 'windows-x64') -Force
    Copy-Item -Path (Join-Path $root 'allow-firewall.cmd') `
        -Destination (Join-Path $builds 'windows-x64') -Force

    $env:LOCALDROP_SERVER_BUILD = '1'
    flutter build windows --release --target lib\server_main.dart
    $serverBuildExitCode = $LASTEXITCODE
    Remove-Item Env:LOCALDROP_SERVER_BUILD -ErrorAction SilentlyContinue
    if ($serverBuildExitCode -ne 0) {
        throw 'Windows server build failed.'
    }
    Copy-WindowsRelease -OutputDirectory 'server-windows-x64' `
        -ExecutableName 'LocalDrop-Server.exe'
    Copy-Item -Path (Join-Path $root 'allow-firewall-server.ps1') `
        -Destination (Join-Path $builds 'server-windows-x64') -Force
    Copy-Item -Path (Join-Path $root 'allow-firewall-server.cmd') `
        -Destination (Join-Path $builds 'server-windows-x64') -Force

    flutter build apk --release --target-platform android-arm,android-arm64,android-x64 --split-per-abi
    if ($LASTEXITCODE -ne 0) {
        throw 'Android APK build failed.'
    }

    $apkSource = Join-Path $root 'build\app\outputs\flutter-apk'
    $androidOutput = Join-Path $builds 'android'
    $apkFiles = @(
        @{
            Source = Join-Path $apkSource 'app-armeabi-v7a-release.apk'
            Name = 'LocalDrop-Android-ARMv7.apk'
        },
        @{
            Source = Join-Path $apkSource 'app-arm64-v8a-release.apk'
            Name = 'LocalDrop-Android-ARM64.apk'
        },
        @{
            Source = Join-Path $apkSource 'app-x86_64-release.apk'
            Name = 'LocalDrop-Android-x86_64.apk'
        }
    )
    New-Item -ItemType Directory -Path $androidOutput -Force | Out-Null
    foreach ($apk in $apkFiles) {
        if (-not (Test-Path $apk.Source)) {
            throw "Android APK not found: $($apk.Source)."
        }
        Copy-Item -Path $apk.Source `
            -Destination (Join-Path $androidOutput $apk.Name) -Force
    }

    Write-Host "Build outputs copied to $builds"
}
finally {
    Pop-Location
}
