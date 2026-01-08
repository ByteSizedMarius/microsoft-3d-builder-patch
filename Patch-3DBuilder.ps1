<#
.SYNOPSIS
    Patches a 3D Builder AppxBundle to bypass Windows Store licensing.

.DESCRIPTION
    Re-signs a Store-signed UWP package with a developer certificate,
    allowing it to run without Windows Store licensing infrastructure.

.PARAMETER BundlePath
    Path to the .AppxBundle file to patch. Defaults to bundle in same directory as script.

.PARAMETER OutputPath
    Directory where the patched package will be saved. Defaults to script directory.

.EXAMPLE
    .\Patch-3DBuilder.ps1

.EXAMPLE
    .\Patch-3DBuilder.ps1 -BundlePath "C:\Downloads\3DBuilder.AppxBundle" -OutputPath "C:\Patched"
#>

param(
    [string]$BundlePath = "",
    [string]$OutputPath = ""
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Default to bundle in script directory
if (-not $BundlePath) {
    $BundlePath = Get-ChildItem $scriptDir -Filter "*.AppxBundle" | Select-Object -First 1 -ExpandProperty FullName
    if (-not $BundlePath) {
        Write-Error "No .AppxBundle found in script directory. Specify -BundlePath parameter."
        exit 1
    }
}

if (-not $OutputPath) {
    $OutputPath = $scriptDir
}

$CertName = "Local3DBuilder"
$CertPassword = "3dbuilder"

# Find Windows SDK tools
$makeappx = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin\*\x64\makeappx.exe" -ErrorAction SilentlyContinue |
    Select-Object -First 1 -ExpandProperty FullName
$signtool = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin\*\x64\signtool.exe" -ErrorAction SilentlyContinue |
    Select-Object -First 1 -ExpandProperty FullName

if (-not $makeappx -or -not $signtool) {
    Write-Error "Windows SDK tools not found. Install from https://developer.microsoft.com/windows/downloads/windows-sdk/"
    exit 1
}
$sdkDir = Split-Path $makeappx

Write-Host "=== 3D Builder Patcher ===" -ForegroundColor Cyan
Write-Host "Bundle: $BundlePath"
Write-Host "Output: $OutputPath"
Write-Host "SDK: $sdkDir"
Write-Host ""

$tempDir = Join-Path $env:TEMP "3DBuilder-Patch-$(Get-Random)"
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

try {
    # Step 1: Certificate
    Write-Host "[1/6] Setting up signing certificate..." -ForegroundColor Yellow

    $cert = Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq "CN=$CertName" } | Select-Object -First 1

    if (-not $cert) {
        Write-Host "  Creating new certificate..."
        $cert = New-SelfSignedCertificate -Type Custom -Subject "CN=$CertName" `
            -KeyUsage DigitalSignature -FriendlyName $CertName `
            -CertStoreLocation "Cert:\CurrentUser\My" `
            -TextExtension @("2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}")
    }
    Write-Host "  Thumbprint: $($cert.Thumbprint)"

    # Export PFX
    $pfxPath = Join-Path $tempDir "$CertName.pfx"
    $securePassword = ConvertTo-SecureString -String $CertPassword -Force -AsPlainText
    Export-PfxCertificate -Cert $cert -FilePath $pfxPath -Password $securePassword | Out-Null

    # Install to TrustedPeople (requires admin)
    $trustedCert = Get-ChildItem Cert:\LocalMachine\TrustedPeople -ErrorAction SilentlyContinue |
        Where-Object { $_.Thumbprint -eq $cert.Thumbprint }
    if (-not $trustedCert) {
        Write-Host "  Installing to LocalMachine\TrustedPeople..."
        try {
            Import-PfxCertificate -FilePath $pfxPath -CertStoreLocation Cert:\LocalMachine\TrustedPeople -Password $securePassword | Out-Null
        } catch {
            Write-Host "  WARNING: Could not install cert (need admin). Run as Administrator or manually install:" -ForegroundColor Yellow
            Write-Host "    Import-PfxCertificate -FilePath '$pfxPath' -CertStoreLocation Cert:\LocalMachine\TrustedPeople -Password (ConvertTo-SecureString '$CertPassword' -AsPlainText -Force)" -ForegroundColor Gray
        }
    }

    # Step 2: Unbundle
    Write-Host "[2/6] Extracting bundle..." -ForegroundColor Yellow
    $bundleDir = Join-Path $tempDir "bundle"
    & $makeappx unbundle /p $BundlePath /d $bundleDir /o 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to unbundle" }

    # Find x64 appx
    $appxFile = Get-ChildItem $bundleDir -Filter "*x64*.appx" | Select-Object -First 1
    if (-not $appxFile) {
        $appxFile = Get-ChildItem $bundleDir -Filter "*Win32*.appx" | Select-Object -First 1
    }
    if (-not $appxFile) {
        throw "No x64 or Win32 appx found in bundle"
    }
    Write-Host "  Found: $($appxFile.Name)"

    # Step 3: Unpack appx
    Write-Host "[3/6] Unpacking appx..." -ForegroundColor Yellow
    $appxDir = Join-Path $tempDir "appx"
    & $makeappx unpack /p $appxFile.FullName /d $appxDir /o 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to unpack appx" }

    # Step 4: Modify manifest
    Write-Host "[4/6] Modifying manifest..." -ForegroundColor Yellow
    $manifestPath = Join-Path $appxDir "AppxManifest.xml"
    $content = Get-Content $manifestPath -Raw

    # Extract version for output filename (from Identity element)
    if ($content -match '<Identity[^>]+Version="([^"]+)"') {
        $version = $Matches[1]
    } else {
        $version = "unknown"
    }

    # Replace identity (only in the Identity element, not in dependencies)
    $content = $content -replace '(<Identity[^>]*Name=)"Microsoft\.3DBuilder"', "`$1`"Local.3DBuilder`""
    $content = $content -replace '(<Identity[^>]*Publisher=)"CN=Microsoft Corporation[^"]*"', "`$1`"CN=$CertName`""

    Set-Content -Path $manifestPath -Value $content -Encoding UTF8
    Write-Host "  Version: $version"
    Write-Host "  Publisher: CN=$CertName"

    # Remove signature files
    Remove-Item (Join-Path $appxDir "AppxSignature.p7x") -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $appxDir "AppxBlockMap.xml") -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $appxDir "AppxMetadata") -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $appxDir "[Content_Types].xml") -Force -ErrorAction SilentlyContinue

    # Step 5: Repack
    Write-Host "[5/6] Repacking..." -ForegroundColor Yellow
    $outputAppx = Join-Path $OutputPath "3DBuilder-$version-Patched.appx"
    & $makeappx pack /d $appxDir /p $outputAppx /o 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to repack" }

    # Step 6: Sign
    Write-Host "[6/6] Signing..." -ForegroundColor Yellow
    & $signtool sign /fd SHA256 /f $pfxPath /p $CertPassword $outputAppx 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to sign" }

    # Copy PFX to output
    $outputPfx = Join-Path $OutputPath "$CertName.pfx"
    Copy-Item $pfxPath $outputPfx -Force

    Write-Host ""
    Write-Host "========================================" -ForegroundColor Green
    Write-Host "SUCCESS!" -ForegroundColor Green
    Write-Host "========================================" -ForegroundColor Green
    Write-Host ""
    Write-Host "Patched package: $outputAppx" -ForegroundColor White
    Write-Host "Certificate: $outputPfx (password: $CertPassword)" -ForegroundColor Gray
    Write-Host ""
    Write-Host "To install:" -ForegroundColor Cyan
    Write-Host "  # Remove old version:" -ForegroundColor Gray
    Write-Host "  Get-AppxPackage -Name '*3DBuilder*' | Remove-AppxPackage" -ForegroundColor White
    Write-Host ""
    Write-Host "  # Install patched version:" -ForegroundColor Gray
    Write-Host "  Add-AppxPackage '$outputAppx'" -ForegroundColor White
    Write-Host ""

} catch {
    Write-Host ""
    Write-Host "ERROR: $_" -ForegroundColor Red
    Write-Host ""
    exit 1
} finally {
    Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}
