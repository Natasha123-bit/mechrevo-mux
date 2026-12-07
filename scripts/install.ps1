#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "MechrevoGpuSwitch"),
    [string]$IconPath = "C:\Program Files\OEM\机械革命控制中心\logo\gamingcenter_STD.ico",
    [string]$ShortcutName = "机械革命显卡切换.lnk",
    [switch]$NoShortcut
)

$ErrorActionPreference = "Stop"

$buildScript = Join-Path $PSScriptRoot "build.ps1"
& $buildScript -OutDir $InstallDir -IconPath $IconPath

$exePath = Join-Path $InstallDir "MechrevoGpuSwitch.exe"

# Pin the launcher executable to the power-saving iGPU so opening the UI never wakes the dGPU
$gpuPrefKey = "HKCU:\Software\Microsoft\DirectX\UserGpuPreferences"
if (-not (Test-Path $gpuPrefKey)) {
    New-Item -Path $gpuPrefKey -Force | Out-Null
}
Set-ItemProperty -Path $gpuPrefKey -Name $exePath -Value "GpuPreference=1;" -Type String
Write-Host "[OK] Pinned to Intel iGPU (GpuPreference=1): $exePath" -ForegroundColor Green

if (-not $NoShortcut) {
    $desktopDir = [Environment]::GetFolderPath("Desktop")
    $lnkPath = Join-Path $desktopDir $ShortcutName
    $wsh = New-Object -ComObject WScript.Shell
    $lnk = $wsh.CreateShortcut($lnkPath)
    $lnk.TargetPath = $exePath
    $lnk.WorkingDirectory = $InstallDir
    $lnk.Description = "MECHREVO GPU Mode Switcher & D3cold Hot-Unplug Helper"
    if (Test-Path $IconPath) {
        $lnk.IconLocation = "$IconPath,0"
    } else {
        $lnk.IconLocation = "$exePath,0"
    }
    $lnk.Save()
    Write-Host "[OK] Desktop shortcut updated: $lnkPath" -ForegroundColor Green
}
