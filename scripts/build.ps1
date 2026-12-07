#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$OutDir = "",
    [string]$IconPath = "C:\Program Files\OEM\机械革命控制中心\logo\gamingcenter_STD.ico"
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $repoRoot "dist"
}

$ps1Src = Join-Path $repoRoot "src\MechrevoGpuSwitch.ps1"
$csSrc  = Join-Path $repoRoot "src\MechrevoGpuLauncher.cs"

if (-not (Test-Path $ps1Src)) { throw "Source script not found: $ps1Src" }
if (-not (Test-Path $csSrc))  { throw "Launcher source not found: $csSrc" }

# 1. Validate PowerShell script syntax before packaging
$parseErrors = $null
[System.Management.Automation.Language.Parser]::ParseFile($ps1Src, [ref]$null, [ref]$parseErrors) | Out-Null
if ($parseErrors -and $parseErrors.Count -gt 0) {
    $msg = ($parseErrors | ForEach-Object { "Line $($_.Extent.StartLineNumber): $($_.Message)" }) -join "`n"
    throw "PowerShell syntax check failed:`n$msg"
}
Write-Host "[OK] Syntax check passed: src\MechrevoGpuSwitch.ps1" -ForegroundColor Green

# 2. Locate built-in .NET Framework 4.x C# compiler & PowerShell automation assembly
$cscPath = Join-Path $env:SystemRoot "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $cscPath)) {
    throw "csc.exe not found at $cscPath (.NET Framework 4.x required)."
}
$smaPath = [System.Management.Automation.PowerShell].Assembly.Location
if (-not (Test-Path $smaPath)) {
    throw "System.Management.Automation.dll not found."
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$exeOut = Join-Path $OutDir "MechrevoGpuSwitch.exe"
$ps1Out = Join-Path $OutDir "MechrevoGpuSwitch.ps1"

$cscArgs = New-Object System.Collections.Generic.List[string]
$cscArgs.Add("/nologo")
$cscArgs.Add("/target:winexe")
$cscArgs.Add("/platform:x64")
$cscArgs.Add("/optimize+")
$cscArgs.Add("/out:$exeOut")
$cscArgs.Add("/reference:System.Windows.Forms.dll")
$cscArgs.Add("/reference:$smaPath")

if (-not [string]::IsNullOrWhiteSpace($IconPath) -and (Test-Path $IconPath)) {
    $cscArgs.Add("/win32icon:$IconPath")
    Write-Host "[INFO] Embedding icon: $IconPath" -ForegroundColor DarkGray
} else {
    Write-Host "[WARN] Icon not found at '$IconPath'; building without custom Win32 icon." -ForegroundColor Yellow
}

$cscArgs.Add($csSrc)

& $cscPath @cscArgs
if ($LASTEXITCODE -ne 0) {
    throw "csc.exe failed with exit code $LASTEXITCODE"
}

Copy-Item -Path $ps1Src -Destination $ps1Out -Force
Write-Host "[OK] Built:  $exeOut" -ForegroundColor Green
Write-Host "[OK] Copied: $ps1Out" -ForegroundColor Green
