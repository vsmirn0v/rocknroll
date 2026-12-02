<#
.SYNOPSIS
Builds, tests, and packages Rock'n'Roll for Windows (ARM64 and/or x64) inside the Windows 11 ARM64 VM.
#>
param(
    [string]$Version = "0.3.0",
    [ValidateSet("stable", "beta")][string]$Channel = "stable",
    [switch]$SkipTests,
    [switch]$IncludeLiveTests,
    [ValidateSet("arm64", "x64", "all")][string]$Arch = "all",
    [string]$CertSha1 = "",
    [string]$RepoRoot = "C:\rocknroll"
)

$ErrorActionPreference = "Stop"

Write-Host "=== Cleaning macOS AppleDouble (._*) files ==="
Get-ChildItem -Path $RepoRoot -Recurse -Force -Filter "._*" -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue

function Import-CmdEnv {
    param([string]$BatPath)
    if (-not (Test-Path $BatPath)) {
        throw "Batch file not found: $BatPath"
    }
    $out = cmd.exe /c "`"$BatPath`" && set"
    if ($LASTEXITCODE -ne 0) {
        throw "Failed running $BatPath (exit $LASTEXITCODE)"
    }
    foreach ($line in $out) {
        if ($line -match "^([^=]+)=(.*)$") {
            [System.Environment]::SetEnvironmentVariable($matches[1], $matches[2], "Process")
        }
    }
}

function Find-VcvarsBatch {
    param([string]$BatName)
    $candidates = @(
        "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\$BatName",
        "C:\Program Files\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\$BatName",
        "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\$BatName"
    )
    $hit = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($hit) { return $hit }
    $found = Get-ChildItem -Path "C:\Program Files*", "C:\BuildTools*" -Filter $BatName -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $found) { throw "Could not locate $BatName" }
    return $found.FullName
}

function Invoke-Checked {
    param([string]$Label, [scriptblock]$Cmd)
    Write-Host "=== $Label ==="
    & $Cmd
    if ($LASTEXITCODE -ne 0) {
        throw "FAILED ($LASTEXITCODE): $Label"
    }
}

$TargetSpecs = @{
    "arm64" = @{
        VcvarsName       = "vcvarsarm64.bat"
        WebRtcDir        = "C:\webrtc-sdk\win-arm64"
        CargoTargetFlags = @()
        CoreRustOutDir   = ""
        MsbuildPlatform  = "ARM64"
        RuntimeId        = "win-arm64"
        RunTests         = $true
    }
    "x64" = @{
        VcvarsName       = "vcvarsarm64_amd64.bat"
        WebRtcDir        = "C:\webrtc-sdk\win-x64"
        CargoTargetFlags = @("--target", "x86_64-pc-windows-msvc")
        CoreRustOutDir   = "..\..\CoreRust\target\x86_64-pc-windows-msvc\release"
        MsbuildPlatform  = "x64"
        RuntimeId        = "win-x64"
        RunTests         = $false
    }
}

function Invoke-TargetBuild {
    param([string]$TargetName)

    $spec = $TargetSpecs[$TargetName]
    $vcvars = Find-VcvarsBatch $spec.VcvarsName
    Write-Host "Using vcvars ($TargetName): $vcvars"
    Import-CmdEnv $vcvars

    $env:LK_CUSTOM_WEBRTC = $spec.WebRtcDir
    $env:LIBCLANG_PATH = "C:\Program Files\LLVM\bin"
    $dotnetTools = Join-Path $env:USERPROFILE ".dotnet\tools"
    $cargoBin = Join-Path $env:USERPROFILE ".cargo\bin"
    $env:PATH = "$cargoBin;$dotnetTools;$env:PATH"

    $targetArgs = $spec.CargoTargetFlags

    Push-Location (Join-Path $RepoRoot "CoreRust")
    try {
        if (-not $SkipTests -and $spec.RunTests) {
            Invoke-Checked "cargo test default Windows crates ($TargetName)" {
                # `--test-threads=1` keeps debug Argon2id folder-sync tests inside their 5s timeout.
                cargo test -p rocknroll-domain -p rocknroll-library -p rocknroll-media -p rocknroll-providers -p rocknroll-sync -p rocknroll-mcp -p rocknroll-ffi -j 4 -- --test-threads=1
            }
            Invoke-Checked "cargo test rocknroll-media + rocknroll-ffi livekit-webrtc ($TargetName)" {
                cargo test -p rocknroll-media -p rocknroll-ffi --features livekit-webrtc -j 4 -- --test-threads=1
            }
            Invoke-Checked "cargo test rocknroll-providers livekit-webrtc,livekit-native-tls ($TargetName)" {
                cargo test -p rocknroll-providers --features livekit-webrtc,livekit-native-tls -j 4 -- --test-threads=1
            }
            if ($IncludeLiveTests) {
                Invoke-Checked "cargo test live Jitsi discovery/session ($TargetName)" {
                    cargo test -p rocknroll-providers --features livekit-webrtc,livekit-native-tls -- --ignored live_discover_and_connect_jitsi_endpoints live_calendar_resolves_jitsi_links_agnostically
                }
            }
        }

        Invoke-Checked "cargo build --release rocknroll-ffi ($TargetName)" {
            cargo build --release @targetArgs -p rocknroll-ffi --features livekit-webrtc -j 4
        }
        Invoke-Checked "cargo build --release rocknroll-mcp-bin + rock-voice-worker ($TargetName)" {
            cargo build --release @targetArgs -p rocknroll-mcp-bin -p rock-voice-worker -j 4
        }
    }
    finally {
        Pop-Location
    }

    $bridgeProj = Join-Path $RepoRoot "NativeWindowsGuest\RockNRoll.MediaBridge\RockNRoll.MediaBridge.vcxproj"
    Invoke-Checked "MSBuild RockNRoll.MediaBridge Release|$($spec.MsbuildPlatform)" {
        msbuild $bridgeProj /t:Rebuild /p:Configuration=Release /p:Platform=$($spec.MsbuildPlatform) /nologo
    }

    if (-not $SkipTests -and $spec.RunTests) {
        $env:ROCKNROLL_EXPECT_LIVEKIT_WEBRTC = "1"
        $testsProj = Join-Path $RepoRoot "NativeWindowsGuest\RockNRoll.Core.Tests\RockNRoll.Core.Tests.csproj"
        Invoke-Checked "dotnet test RockNRoll.Core.Tests Release|$($spec.MsbuildPlatform)" {
            dotnet test $testsProj -c Release -p:Platform=$($spec.MsbuildPlatform) --nologo
        }
    }

    $rid = $spec.RuntimeId
    $pubDir = "C:\rocknroll-publish\$rid"
    $distDir = "C:\rocknroll-dist\$rid"
    if (Test-Path $pubDir) { Remove-Item $pubDir -Recurse -Force }
    if (Test-Path $distDir) { Remove-Item $distDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $pubDir, $distDir | Out-Null

    $winuiProj = Join-Path $RepoRoot "NativeWindowsGuest\RockNRoll.WinUI\RockNRoll.WinUI.csproj"
    $publishArgs = @(
        "publish", $winuiProj,
        "-c", "Release",
        "-r", $rid,
        "-p:Platform=$($spec.MsbuildPlatform)",
        "--self-contained", "true",
        "-o", $pubDir,
        "--nologo"
    )
    if ($spec.CoreRustOutDir) {
        $publishArgs += "-p:CoreRustOutDir=$($spec.CoreRustOutDir)"
    }
    Invoke-Checked "dotnet publish RockNRoll.WinUI $rid" {
        & dotnet @publishArgs
    }

    foreach ($bin in @("RockNRoll.exe", "rocknroll_core.dll", "RockNRoll.MediaBridge.dll", "rocknroll-mcp.exe", "rock-voice-worker.exe")) {
        $p = Join-Path $pubDir $bin
        if (-not (Test-Path $p)) {
            throw "Missing published binary: $p"
        }
    }

    $vpkChannel = "$Channel-$rid"
    $vpkArgs = @(
        "pack",
        "--packId", "RockNRoll",
        "--packVersion", $Version,
        "--packDir", $pubDir,
        "--mainExe", "RockNRoll.exe",
        "--channel", $vpkChannel,
        "--runtime", $rid,
        "--outputDir", $distDir
    )
    if ($CertSha1) {
        $vpkArgs += @("--signParams", "/sha1 $CertSha1 /fd SHA256 /tr http://timestamp.digicert.com /td SHA256")
    }
    Invoke-Checked "vpk pack $vpkChannel ($Version)" {
        & vpk @vpkArgs
    }

    Write-Host "=== Dist output ($rid) ==="
    Get-ChildItem $distDir | Select-Object Name, Length
}

$arches = if ($Arch -eq "all") { @("arm64", "x64") } else { @($Arch) }
foreach ($t in $arches) {
    Invoke-TargetBuild -TargetName $t
}
