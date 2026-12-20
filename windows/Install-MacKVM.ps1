<#
.SYNOPSIS
    Installs MacKVM on this Windows PC.

.DESCRIPTION
    Copies the MacKVM launcher to %LOCALAPPDATA%\MacKVM, adds "MacKVM" to the Start menu and
    the desktop, and starts it at login so the Mac's window opens by itself whenever the Mac
    is connected by cable. Nothing needs administrator rights and nothing else is installed.

.PARAMETER NoAutoOpen
    Do not start MacKVM at login; open it from the Start menu instead.

.PARAMETER NoDesktop
    Do not create the desktop shortcut.

.PARAMETER Uninstall
    Remove MacKVM: shortcuts, the login item, the launcher and its Edge profile.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Install-MacKVM.ps1
#>
param(
    [switch]$NoAutoOpen,
    [switch]$NoDesktop,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'

# Filled in by the Mac when it serves this installer, so a single download is enough.
$LauncherBase64 = '{{LAUNCHER_B64}}'

$InstallDir = Join-Path $env:LOCALAPPDATA 'MacKVM'
$Launcher = Join-Path $InstallDir 'MacKVM.ps1'
$PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$Shortcuts = @{
    StartMenu = Join-Path ([Environment]::GetFolderPath('Programs')) 'MacKVM.lnk'
    Desktop = Join-Path ([Environment]::GetFolderPath('Desktop')) 'MacKVM.lnk'
    Startup = Join-Path ([Environment]::GetFolderPath('Startup')) 'MacKVM (opens when the Mac is connected).lnk'
}

function Stop-MacKVM {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like '*\MacKVM.ps1*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function New-Shortcut([string]$Path, [string]$Arguments, [string]$Description) {
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($Path)
    $link.TargetPath = $PowerShellExe
    $link.Arguments = $Arguments
    $link.WorkingDirectory = $InstallDir
    $link.IconLocation = "$env:SystemRoot\System32\shell32.dll,15"
    $link.Description = $Description
    $link.WindowStyle = 7  # minimized: the console never shows
    $link.Save()
}

if ($Uninstall) {
    Stop-MacKVM
    foreach ($path in $Shortcuts.Values) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 500
    Remove-Item -LiteralPath $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'MacKVM was removed from this PC.'
    return
}

Write-Host 'Installing MacKVM...'
Stop-MacKVM  # an older copy may be running
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

if ($LauncherBase64 -notlike '*{{*') {
    [IO.File]::WriteAllBytes($Launcher, [Convert]::FromBase64String($LauncherBase64))
} else {
    $source = ''
    if ($PSScriptRoot) { $source = Join-Path $PSScriptRoot 'MacKVM.ps1' }
    if (-not $source -or -not (Test-Path -LiteralPath $source)) {
        throw 'MacKVM.ps1 was not found next to this installer. Keep both files in the same folder.'
    }
    Copy-Item -LiteralPath $source -Destination $Launcher -Force
}
try { Unblock-File -LiteralPath $Launcher } catch { }

$run = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Launcher`""
New-Shortcut $Shortcuts.StartMenu $run 'Use this PC as the screen, keyboard and mouse of your Mac'
Write-Host "  Start menu:  $($Shortcuts.StartMenu)"
if (-not $NoDesktop) {
    New-Shortcut $Shortcuts.Desktop $run 'Use this PC as the screen, keyboard and mouse of your Mac'
    Write-Host "  Desktop:     $($Shortcuts.Desktop)"
} else {
    Remove-Item -LiteralPath $Shortcuts.Desktop -Force -ErrorAction SilentlyContinue
}

if (-not $NoAutoOpen) {
    New-Shortcut $Shortcuts.Startup "$run -Background" 'Opens MacKVM whenever your Mac is connected by cable'
    Write-Host "  At login:    opens MacKVM whenever the Mac is connected by cable"
    Start-Process -FilePath $PowerShellExe -ArgumentList "$run -Background" -WindowStyle Hidden
} else {
    Remove-Item -LiteralPath $Shortcuts.Startup -Force -ErrorAction SilentlyContinue
    Start-Process -FilePath $PowerShellExe -ArgumentList $run -WindowStyle Hidden
}

Write-Host ''
Write-Host 'MacKVM is installed.'
if (-not $NoAutoOpen) {
    Write-Host 'Its window opens by itself whenever your Mac is connected by cable (including right now, if it is).'
} else {
    Write-Host 'Open MacKVM from the Start menu after connecting the cable.'
}
Write-Host 'To remove it: powershell -ExecutionPolicy Bypass -File Install-MacKVM.ps1 -Uninstall'
