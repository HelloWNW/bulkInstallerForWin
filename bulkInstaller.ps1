<#
.SYNOPSIS
    Bulk installer / setup script for a fresh Windows machine.

.DESCRIPTION
    Goes through each setup step interactively. For every step the user is
    asked whether to run it. If a step throws an error, the user is asked
    whether to retry or skip to the next step.

    Folders expected next to this script:
        ./wireguard   -> place WireGuard *.conf files here BEFORE running
        ./RDP         -> place *.rdp files here BEFORE running

.NOTES
    Run as Administrator for best results (services, HKLM keys, etc.).

    To modify the behaviour later, edit:
      - $Script:Config             at the top of this file
      - The Step-* functions       (one per option)
      - The $steps ordered map     in Main
#>

#Requires -Version 5.1

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# ============================================================
# CONFIGURATION  -- edit values here, do not touch logic below
# ============================================================

$Script:Config = @{

    # Folders (relative to this script)
    WireGuardConfigPath = Join-Path $PSScriptRoot 'wireguard'
    RDPSourcePath       = Join-Path $PSScriptRoot 'RDP'

    # winget package IDs.  Change these if a vendor renames a package.
    Packages = [ordered]@{
        GHelper          = 'seerge.g-helper'
        Chrome           = 'Google.Chrome'
        WireGuard        = 'WireGuard.WireGuard'
        Tailscale        = 'Tailscale.Tailscale'
        Docker           = 'Docker.DockerDesktop'
        VSCode           = 'Microsoft.VisualStudioCode'
        AWSCLI           = 'Amazon.AWSCLI'
        RevoUninstaller  = 'RevoUninstaller.RevoUninstaller'
        SublimeText      = 'SublimeHQ.SublimeText.4'
        WinRAR           = 'RARLab.WinRAR'
        VLC              = 'VideoLAN.VLC'
        PowerToys        = 'Microsoft.PowerToys'
    }

    # File extensions Chrome should be the default for
    ChromeExtensions = @('.htm', '.html', '.mhtml', '.pdf', '.shtml', '.svg', '.xht', '.xhtml')

    # Archive types WinRAR should own ( .zip is intentionally excluded )
    WinRARExtensions = @('.rar', '.7z', '.tar', '.gz', '.bz2', '.xz', '.iso', '.cab', '.arj', '.lzh')

    # Startup management
    Startup = @{
        UserRunKey         = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        UserApprovedRun    = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
        MachineApprovedRun = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
        MachineApproved32  = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32'
        ApprovedFolder     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder'
    }
}

# ============================================================
# OUTPUT HELPERS
# ============================================================

function Write-Section {
    param([string]$Title)
    Write-Host ''
    Write-Host ('=' * 70) -ForegroundColor Cyan
    Write-Host (" $Title")  -ForegroundColor Cyan
    Write-Host ('=' * 70) -ForegroundColor Cyan
}

function Write-Info { param([string]$Message) Write-Host "[INFO] $Message" -ForegroundColor Gray  }
function Write-Ok   { param([string]$Message) Write-Host "[OK]   $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host "[WARN] $Message" -ForegroundColor Yellow }
function Write-Err  { param([string]$Message) Write-Host "[FAIL] $Message" -ForegroundColor Red    }

function Read-YesNo {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [ValidateSet('Y','N')][string]$Default = 'Y'
    )
    $suffix = if ($Default -eq 'Y') { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $answer = Read-Host "$Prompt $suffix"
        if ([string]::IsNullOrWhiteSpace($answer)) { $answer = $Default }
        switch -Regex ($answer.Trim().ToUpper()) {
            '^Y(ES)?$' { return $true  }
            '^N(O)?$'  { return $false }
            default    { Write-Warn 'Please answer Y or N.' }
        }
    }
}

# ============================================================
# ENVIRONMENT CHECKS
# ============================================================

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Test-Winget {
    return [bool](Get-Command winget -ErrorAction SilentlyContinue)
}

function Update-EnvironmentPath {
    # Pulls in PATH changes that winget made during the current session
    $machine = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
    $user    = [Environment]::GetEnvironmentVariable('PATH', 'User')
    $env:PATH = "$machine;$user"
}

# ============================================================
# STEP RUNNER  (asks before each step, retry / skip on error)
# ============================================================

function Invoke-Step {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action
    )

    Write-Section $Name

    if (-not (Read-YesNo 'Run this step?' 'Y')) {
        Write-Info "Skipped: $Name"
        return
    }

    while ($true) {
        try {
            & $Action
            Write-Ok "Completed: $Name"
            return
        }
        catch {
            Write-Err "Error in '$Name': $($_.Exception.Message)"
            Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
            if (-not (Read-YesNo 'Retry this step?' 'N')) {
                Write-Warn 'Continuing to next step.'
                return
            }
        }
    }
}

# ============================================================
# WINGET WRAPPER
# ============================================================

function Install-WingetPackage {
    param(
        [Parameter(Mandatory)][string]$PackageId,
        [string[]]$ExtraArgs = @()
    )

    Write-Info "winget install $PackageId"
    $wingetArgs = @(
        'install', '--id', $PackageId, '-e',
        '--accept-source-agreements',
        '--accept-package-agreements',
        '--silent'
    ) + $ExtraArgs

    & winget @wingetArgs
    $code = $LASTEXITCODE

    # 0 = success
    # -1978335189 (0x8A15002B) = no applicable upgrade / already installed
    if ($code -ne 0 -and $code -ne -1978335189) {
        throw "winget exited with code $code for $PackageId"
    }
    if ($code -eq -1978335189) {
        Write-Info "Already installed: $PackageId"
    }

    Update-EnvironmentPath
}

# ============================================================
# STARTUP MANAGEMENT
# ============================================================

function Disable-AllStartups {
    <#
        Walks every Run-style location, then for each entry writes a
        "disabled" record into the matching StartupApproved key.  This is
        the same thing Task Manager > Startup does when you click "Disable".
    #>
    Write-Info 'Disabling startup entries'

    # First byte 0x03 = disabled, 0x02 = enabled. 12 bytes total.
    $disabled = [byte[]](0x03,0,0,0,0,0,0,0,0,0,0,0)

    $map = @(
        @{ Run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
           Approved = $Script:Config.Startup.UserApprovedRun }
        @{ Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
           Approved = $Script:Config.Startup.MachineApprovedRun }
        @{ Run = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
           Approved = $Script:Config.Startup.MachineApproved32 }
    )

    foreach ($pair in $map) {
        if (-not (Test-Path $pair.Run)) { continue }
        if (-not (Test-Path $pair.Approved)) {
            try { New-Item -Path $pair.Approved -Force | Out-Null } catch { continue }
        }
        try {
            $names = (Get-Item $pair.Run).GetValueNames()
            foreach ($name in $names) {
                try {
                    Set-ItemProperty -Path $pair.Approved -Name $name -Value $disabled -Type Binary
                    Write-Info "  disabled: $name"
                } catch {
                    Write-Warn "  could not disable '$name' (HKLM may need admin)"
                }
            }
        } catch {
            Write-Warn "could not read $($pair.Run)"
        }
    }

    # Shortcuts in the Startup folders
    $folders = @(
        [Environment]::GetFolderPath('Startup'),
        [Environment]::GetFolderPath('CommonStartup')
    )
    $approvedFolder = $Script:Config.Startup.ApprovedFolder
    if (-not (Test-Path $approvedFolder)) {
        try { New-Item -Path $approvedFolder -Force | Out-Null } catch {}
    }
    foreach ($folder in $folders) {
        if (-not (Test-Path $folder)) { continue }
        Get-ChildItem -Path $folder -File -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                Set-ItemProperty -Path $approvedFolder -Name $_.Name -Value $disabled -Type Binary
                Write-Info "  disabled shortcut: $($_.Name)"
            } catch {
                Write-Warn "  could not disable '$($_.Name)'"
            }
        }
    }
}

function Enable-AppStartup {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Command
    )

    $runKey = $Script:Config.Startup.UserRunKey
    if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
    Set-ItemProperty -Path $runKey -Name $Name -Value $Command
    Write-Info "Startup added: $Name -> $Command"

    # Mark as enabled in StartupApproved so Task Manager keeps it enabled
    $approved = $Script:Config.Startup.UserApprovedRun
    if (-not (Test-Path $approved)) { New-Item -Path $approved -Force | Out-Null }
    $enabled = [byte[]](0x02,0,0,0,0,0,0,0,0,0,0,0)
    Set-ItemProperty -Path $approved -Name $Name -Value $enabled -Type Binary -ErrorAction SilentlyContinue
}

function Find-FirstPath {
    param([string[]]$Candidates)
    foreach ($c in $Candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    return $null
}

# ============================================================
# STEP 1 -- G-HELPER
# ============================================================

function Step-GHelper {
    Install-WingetPackage -PackageId $Script:Config.Packages.GHelper

    # g-helper is a portable install - winget puts it under WinGet\Packages, not Program Files
    $exe = Find-FirstPath @(
        "$env:LOCALAPPDATA\Programs\GHelper\GHelper.exe",
        "$env:ProgramFiles\GHelper\GHelper.exe",
        "${env:ProgramFiles(x86)}\GHelper\GHelper.exe"
    )

    # Search winget portable packages folder (covers seerge.g-helper_* subfolders)
    if (-not $exe) {
        $wingetPkgs = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
        if (Test-Path $wingetPkgs) {
            $found = Get-ChildItem -Path $wingetPkgs -Filter 'GHelper.exe' -Recurse -ErrorAction SilentlyContinue |
                     Select-Object -First 1
            if ($found) { $exe = $found.FullName }
        }
    }

    # Last resort: follow the 'ghelper' command alias winget created
    if (-not $exe) {
        $cmd = Get-Command 'ghelper' -ErrorAction SilentlyContinue
        if ($cmd) { $exe = $cmd.Source }
    }

    if (-not $exe) {
        throw "GHelper.exe not found. Check '$env:LOCALAPPDATA\Microsoft\WinGet\Packages' manually."
    }
    Enable-AppStartup -Name 'GHelper' -Command "`"$exe`""
}

# ============================================================
# STEP 2.1 -- CHROME + DEFAULT BROWSER
# ============================================================

function Add-ChromeToTaskbar {
    param([Parameter(Mandatory)][string]$ChromeExe)

    # The LayoutModification.xml approach is the only reliable method on Windows 11.
    # PinListPlacement="Append" adds Chrome on top of existing pins without wiping them.

    # Ensure a Start Menu .lnk exists (Chrome installer normally creates one; create it
    # ourselves if it's missing so the XML can reference it)
    $startMenuPrograms = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
    $lnkPath = Join-Path $startMenuPrograms 'Google Chrome.lnk'
    if (-not (Test-Path $lnkPath)) {
        $wsh = New-Object -ComObject WScript.Shell
        $sc  = $wsh.CreateShortcut($lnkPath)
        $sc.TargetPath       = $ChromeExe
        $sc.WorkingDirectory = Split-Path $ChromeExe
        $sc.IconLocation     = $ChromeExe
        $sc.Save()
        Write-Info "Created Start Menu shortcut: $lnkPath"
    }

    # Write LayoutModification.xml  (use %APPDATA% so it resolves per-user)
    $lnkXml = $lnkPath -replace [regex]::Escape($env:APPDATA), '%APPDATA%'
    $shellDir = Join-Path $env:APPDATA 'Microsoft\Windows\Shell'
    if (-not (Test-Path $shellDir)) { New-Item -Path $shellDir -ItemType Directory -Force | Out-Null }
    $xmlPath = Join-Path $shellDir 'LayoutModification.xml'

    Set-Content -Path $xmlPath -Encoding UTF8 -Value @"
<?xml version="1.0" encoding="utf-8"?>
<LayoutModificationTemplate
    xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout"
    xmlns:taskbar="http://schemas.microsoft.com/Start/2014/TaskbarLayout"
    xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification"
    Version="1">
  <CustomTaskbarLayoutCollection PinListPlacement="Append">
    <defaultlayout:TaskbarLayout>
      <taskbar:TaskbarPinList>
        <taskbar:DesktopApp DesktopApplicationLinkPath="$lnkXml" />
      </taskbar:TaskbarPinList>
    </defaultlayout:TaskbarLayout>
  </CustomTaskbarLayoutCollection>
</LayoutModificationTemplate>
"@
    Write-Info "LayoutModification.xml written: $xmlPath"

    # Clear taskbar cache so Windows reads the XML on next Explorer start
    $taskbandKey = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Taskband'
    Remove-Item -Path $taskbandKey -Recurse -Force -ErrorAction SilentlyContinue

    # Restart Explorer to apply (taskbar flickers for ~2 seconds)
    Write-Warn 'Explorer will restart briefly to apply the taskbar pin.'
    if (Read-YesNo 'Restart Explorer now?' 'Y') {
        Get-Process explorer -ErrorAction SilentlyContinue | Stop-Process -Force
        Start-Sleep -Seconds 2
        Start-Process explorer
        Write-Ok 'Chrome pinned to taskbar'
    } else {
        Write-Warn 'Chrome will appear on the taskbar after the next sign-out or Explorer restart.'
    }
}

function Step-Chrome {
    Install-WingetPackage -PackageId $Script:Config.Packages.Chrome

    # Setting default browser / per-extension defaults requires a hash that
    # only Windows itself can produce, so we open Settings and let the user
    # confirm.  Programmatic "UserChoice" writes are blocked by Windows.
    Write-Info 'Opening Default Apps settings.'
    Write-Info ('Set Chrome as default browser AND default for: ' +
                ($Script:Config.ChromeExtensions -join ', '))
    Start-Process 'ms-settings:defaultapps'
    Read-Host 'Press Enter when defaults have been set'

    # Pin Chrome to taskbar
    $chrome = Find-FirstPath @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    )
    if ($chrome) {
        Add-ChromeToTaskbar -ChromeExe $chrome
    } else {
        Write-Warn 'chrome.exe not found for taskbar pinning - pin it manually.'
    }
}

# ============================================================
# STEP 2.2 -- CHROME SIGN-IN
# ============================================================

function Step-ChromeSignIn {
    $chrome = Find-FirstPath @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    )
    if (-not $chrome) { throw 'chrome.exe not found.' }

    Start-Process $chrome 'https://accounts.google.com/'
    Read-Host 'Press Enter once you are signed in to Chrome'
}

# ============================================================
# STEP 3 -- WIREGUARD (install + load configs + auto-start)
# ============================================================

function Step-WireGuard {
    <#
        WireGuard on Windows always runs tunnel services as SYSTEM - that is not
        configurable.  What gives the current user full tray control without
        needing admin is the WireGuard Manager service (/installmanagerservice).
        The Manager bridges IPC between the user-mode GUI and the SYSTEM tunnel
        services, so the tray icon can show status and toggle tunnels normally.

        Flow:
          1. Install WireGuard
          2. Install each tunnel via /installtunnelservice (SYSTEM service, auto-start)
          3. Install and start the Manager service (/installmanagerservice)
          4. Instruct user to open WireGuard from Start Menu as normal user (not admin)
    #>
    $confDir = $Script:Config.WireGuardConfigPath
    if (-not (Test-Path $confDir)) {
        throw "WireGuard config folder not found: $confDir"
    }
    $confs = Get-ChildItem -Path $confDir -Filter '*.conf' -File
    if ($confs.Count -eq 0) {
        throw "No .conf files in '$confDir'. Place configs there and rerun."
    }
    Write-Info "Found $($confs.Count) WireGuard config file(s)."

    Install-WingetPackage -PackageId $Script:Config.Packages.WireGuard

    $wg = Find-FirstPath @(
        "$env:ProgramFiles\WireGuard\wireguard.exe",
        "${env:ProgramFiles(x86)}\WireGuard\wireguard.exe"
    )
    if (-not $wg) { throw 'wireguard.exe not found.' }

    # Install each tunnel as a SYSTEM service
    foreach ($conf in $confs) {
        Write-Info "Installing tunnel: $($conf.Name)"
        & $wg /installtunnelservice "$($conf.FullName)"
        if ($LASTEXITCODE -ne 0) {
            Write-Warn "  /installtunnelservice exit $LASTEXITCODE for $($conf.Name)"
            continue
        }
        $svcName = "WireGuardTunnel`$$($conf.BaseName)"
        try {
            Set-Service -Name $svcName -StartupType Automatic -ErrorAction Stop
            Start-Service -Name $svcName -ErrorAction Stop
            Write-Ok "Tunnel running and set to auto-start: $($conf.BaseName)"
        } catch {
            Write-Warn "Service '$svcName': $($_.Exception.Message)"
        }
    }

    # Install the Manager service - this is what lets the normal-user tray icon
    # see and control SYSTEM tunnel services without needing admin rights
    Write-Info 'Installing WireGuard Manager service'
    & $wg /installmanagerservice
    if ($LASTEXITCODE -ne 0) {
        Write-Warn "/installmanagerservice exit $LASTEXITCODE (may already be installed)"
    }
    try {
        Set-Service -Name 'WireGuardManager' -StartupType Automatic -ErrorAction Stop
        Start-Service -Name 'WireGuardManager' -ErrorAction Stop
        Write-Ok 'WireGuard Manager service running and set to auto-start'
    } catch {
        Write-Warn "WireGuardManager service: $($_.Exception.Message)"
    }

    Write-Host ''
    Write-Host '[ACTION] Open WireGuard from Start Menu as your normal user (NOT as admin).' -ForegroundColor Yellow
    Write-Host '         The tray icon should show all tunnels and let you toggle them.' -ForegroundColor Yellow
    Write-Host ''
    Read-Host 'Press Enter once you have verified the tunnels in the tray'
}

# ============================================================
# STEP 3.3 -- TAILSCALE
# ============================================================

function Step-Tailscale {
    Install-WingetPackage -PackageId $Script:Config.Packages.Tailscale

    $ts = Find-FirstPath @(
        "$env:ProgramFiles\Tailscale\tailscale.exe",
        "${env:ProgramFiles(x86)}\Tailscale\tailscale.exe"
    )
    if (-not $ts) { throw 'tailscale.exe not found.' }

    Write-Info 'Running "tailscale up" -- a browser window will open for sign-in'
    & $ts up
    if ($LASTEXITCODE -ne 0) {
        throw "tailscale up exit code $LASTEXITCODE"
    }

    try {
        Set-Service -Name 'Tailscale' -StartupType Automatic -ErrorAction Stop
        Start-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
        Write-Ok 'Tailscale service set to Automatic.'
    } catch {
        Write-Warn "Could not set Tailscale service: $($_.Exception.Message)"
    }
}

# ============================================================
# STEP 4 -- RDP FILES (copy to Desktop, encrypt password, replace)
# ============================================================

function ConvertTo-RdpEncryptedPassword {
    param([Parameter(Mandatory)][string]$PlainPassword)
    Add-Type -AssemblyName System.Security
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($PlainPassword)
    $protected = [System.Security.Cryptography.ProtectedData]::Protect(
        $bytes, $null,
        [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    return ($protected | ForEach-Object { $_.ToString('X2') }) -join ''
}

function Set-RdpPassword {
    param(
        [Parameter(Mandatory)][string]$RdpFile,
        [Parameter(Mandatory)][string]$EncryptedHex
    )
    $lines = Get-Content -LiteralPath $RdpFile
    $newLine = "password 51:b:$EncryptedHex"
    $found = $false
    $output = foreach ($line in $lines) {
        if ($line -match '^\s*password 51:b:') {
            $found = $true
            $newLine
        } else {
            $line
        }
    }
    if (-not $found) { $output += $newLine }
    Set-Content -LiteralPath $RdpFile -Value $output -Encoding Unicode
}

function Get-RdpUsernameFromFile {
    # Returns the value after 'username:s:' (may be empty string).
    # Returns $null if the file has no username:s: line at all.
    param([Parameter(Mandatory)][string[]]$Lines)
    foreach ($line in $Lines) {
        if ($line -match '^\s*username:s:(.*)$') {
            return $Matches[1]
        }
    }
    return $null
}

function Set-RdpUsername {
    param(
        [Parameter(Mandatory)][string]$RdpFile,
        [Parameter(Mandatory)][string]$Username
    )
    $lines = Get-Content -LiteralPath $RdpFile
    $newLine = "username:s:$Username"
    $found = $false
    $output = foreach ($line in $lines) {
        if ($line -match '^\s*username:s:') {
            $found = $true
            $newLine
        } else {
            $line
        }
    }
    if (-not $found) { $output += $newLine }
    Set-Content -LiteralPath $RdpFile -Value $output -Encoding Unicode
}

function Read-PlainPassword {
    param([string]$Prompt)
    $secure = Read-Host $Prompt -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Step-RDPFiles {
    <#
        For each .rdp in $Script:Config.RDPSourcePath:
          - copy to Desktop
          - if 'username:s:<value>' has a value -> use it as-is
            otherwise ask the user (or reuse previous)
          - always set 'password 51:b:' with a DPAPI-encrypted hex string
          - offer "use same as previous" once we have a previous file
    #>
    $src = $Script:Config.RDPSourcePath
    if (-not (Test-Path $src)) {
        throw "RDP source folder not found: $src"
    }
    $rdpFiles = Get-ChildItem -Path $src -Filter '*.rdp' -File
    if ($rdpFiles.Count -eq 0) {
        Write-Warn "No .rdp files in '$src'. Nothing to do."
        return
    }

    $desktop = [Environment]::GetFolderPath('Desktop')
    $previousUsername = $null
    $previousPassword = $null

    foreach ($rdp in $rdpFiles) {
        Write-Info "Processing: $($rdp.Name)"
        $dest = Join-Path $desktop $rdp.Name
        Copy-Item -LiteralPath $rdp.FullName -Destination $dest -Force

        $lines = Get-Content -LiteralPath $dest
        $userInFile = Get-RdpUsernameFromFile -Lines $lines

        $username = $null
        $password = $null

        if (-not [string]::IsNullOrWhiteSpace($userInFile)) {
            # Username already filled in the file - use as-is, do not ask
            $username = $userInFile
            Write-Info "Username from file: $username"

            if ($previousPassword -and (Read-YesNo 'Use the same password as the previous file?' 'Y')) {
                $password = $previousPassword
            } else {
                $password = Read-PlainPassword "Enter AD password for '$($rdp.Name)'"
            }
        }
        else {
            # Username is blank (or missing) - need to obtain one
            $useSame = $false
            if ($previousUsername -and $previousPassword) {
                $useSame = Read-YesNo 'Use the same username AND password as the previous file?' 'Y'
            }
            if ($useSame) {
                $username = $previousUsername
                $password = $previousPassword
            } else {
                $username = Read-Host "Enter AD username for '$($rdp.Name)'"
                $password = Read-PlainPassword "Enter AD password for '$($rdp.Name)'"
            }
            Set-RdpUsername -RdpFile $dest -Username $username
            Write-Info "Username set: $username"
        }

        $hex = ConvertTo-RdpEncryptedPassword -PlainPassword $password
        Set-RdpPassword -RdpFile $dest -EncryptedHex $hex
        Write-Ok "Saved: $dest"

        $previousUsername = $username
        $previousPassword = $password
    }
}

# ============================================================
# STEP 5 -- DOCKER DESKTOP (WSL2 backend, sign-in, auto-start)
# ============================================================

function Step-Docker {
    # Make sure WSL is present.  Docker Desktop will choose the WSL2 backend
    # automatically when WSL2 is available.
    Write-Info 'Checking WSL'
    & wsl --status 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Info 'Installing WSL (a reboot may be required)'
        & wsl --install --no-distribution
    }

    Install-WingetPackage -PackageId $Script:Config.Packages.Docker

    try {
        Set-Service -Name 'com.docker.service' -StartupType Automatic -ErrorAction Stop
        Write-Info 'Docker service set to Automatic'
    } catch {
        Write-Warn "Docker service config skipped: $($_.Exception.Message)"
    }

    $dockerExe = "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
    if (Test-Path $dockerExe) {
        Enable-AppStartup -Name 'Docker Desktop' -Command "`"$dockerExe`""
        if (Read-YesNo 'Start Docker Desktop now?' 'Y') {
            Start-Process $dockerExe
        }
    }

    Read-Host 'Press Enter once Docker Desktop is fully running'

    if (Read-YesNo 'Run "docker login" now?' 'Y') {
        & docker login
        if ($LASTEXITCODE -ne 0) {
            throw "docker login exit code $LASTEXITCODE"
        }
    }
}

# ============================================================
# STEP 6 -- VS CODE
# ============================================================

function Step-VSCode {
    Install-WingetPackage -PackageId $Script:Config.Packages.VSCode

    $code = Find-FirstPath @(
        (Get-Command code -ErrorAction SilentlyContinue).Source,
        "$env:LOCALAPPDATA\Programs\Microsoft VS Code\bin\code.cmd",
        "$env:ProgramFiles\Microsoft VS Code\bin\code.cmd"
    )
    if (-not $code) { throw "VS Code 'code' command not found." }

    # Open VS Code so the user can sign in to Settings Sync via the GUI.
    # If you prefer the tunnel CLI flow, replace the next two lines with:
    #     & $code tunnel user login
    Start-Process $code
    Read-Host 'Press Enter once you have signed in to VS Code (Settings Sync)'
}

# ============================================================
# STEP 7 -- AWS CLI
# ============================================================

function Step-AWSCLI {
    Install-WingetPackage -PackageId $Script:Config.Packages.AWSCLI

    $aws = Find-FirstPath @(
        (Get-Command aws -ErrorAction SilentlyContinue).Source,
        "$env:ProgramFiles\Amazon\AWSCLIV2\aws.exe"
    )
    if (-not $aws) { throw 'aws.exe not found.' }

    & $aws configure
    if ($LASTEXITCODE -ne 0) {
        throw "aws configure exit code $LASTEXITCODE"
    }
}

# ============================================================
# STEP 8 -- REVO UNINSTALLER
# ============================================================

function Step-RevoUninstaller {
    Install-WingetPackage -PackageId $Script:Config.Packages.RevoUninstaller
}

# ============================================================
# STEP 9 -- SUBLIME TEXT
# ============================================================

function Step-SublimeText {
    Install-WingetPackage -PackageId $Script:Config.Packages.SublimeText
}

# ============================================================
# STEP 10 -- WINRAR (default for archive types except .zip)
# ============================================================

function Step-WinRAR {
    Install-WingetPackage -PackageId $Script:Config.Packages.WinRAR

    Write-Info ('Associate WinRAR with: ' + ($Script:Config.WinRARExtensions -join ', '))
    Write-Warn 'Do NOT associate WinRAR with .zip - leave .zip with Windows Explorer.'
    Start-Process 'ms-settings:defaultapps'
    Read-Host 'Press Enter once associations are set'
}

# ============================================================
# STEP 11 -- VLC
# ============================================================

function Step-VLC {
    Install-WingetPackage -PackageId $Script:Config.Packages.VLC

    Write-Info 'Set VLC as default for media types you want in Default Apps'
    Start-Process 'ms-settings:defaultapps'
    Read-Host 'Press Enter once associations are set'
}

# ============================================================
# STEP 12 -- POWERTOYS (only PowerRename enabled, run at startup)
# ============================================================

function Step-PowerToys {
    <#
        Strategy:
          1. Install via winget
          2. Launch PowerToys briefly so it creates settings.json
          3. Stop PowerToys (it overwrites settings.json on exit)
          4. Set everything in 'enabled' to false EXCEPT PowerRename
          5. Set 'startup' to true
          6. Restart PowerToys
        We preserve unknown fields so this keeps working across PowerToys
        versions that may add new modules.
    #>
    Install-WingetPackage -PackageId $Script:Config.Packages.PowerToys

    $exe = Find-FirstPath @(
        "$env:ProgramFiles\PowerToys\PowerToys.exe",
        "${env:ProgramFiles(x86)}\PowerToys\PowerToys.exe",
        "$env:LOCALAPPDATA\PowerToys\PowerToys.exe"
    )
    if (-not $exe) { throw 'PowerToys.exe not found.' }

    $settingsFile = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json'

    # First launch creates the settings file
    if (-not (Test-Path $settingsFile)) {
        Write-Info 'Launching PowerToys briefly to create settings.json'
        Start-Process $exe
        $deadline = (Get-Date).AddSeconds(30)
        while (-not (Test-Path $settingsFile) -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
        }
    }
    if (-not (Test-Path $settingsFile)) {
        throw "settings.json was not created at: $settingsFile"
    }

    # Stop PowerToys before editing - it overwrites settings.json on exit
    Get-Process -Name 'PowerToys' -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 2

    Write-Info "Editing $settingsFile"
    $json = Get-Content -LiteralPath $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json

    # 'enabled' map: turn every known module off, then PowerRename back on
    if ($json.PSObject.Properties.Name -contains 'enabled' -and $json.enabled) {
        foreach ($name in @($json.enabled.PSObject.Properties.Name)) {
            $json.enabled.$name = ($name -eq 'PowerRename')
        }
        if (-not ($json.enabled.PSObject.Properties.Name -contains 'PowerRename')) {
            $json.enabled | Add-Member -MemberType NoteProperty -Name 'PowerRename' -Value $true -Force
        }
    } else {
        $enabled = [pscustomobject]@{ PowerRename = $true }
        $json | Add-Member -MemberType NoteProperty -Name 'enabled' -Value $enabled -Force
    }

    # Run at startup
    if ($json.PSObject.Properties.Name -contains 'startup') {
        $json.startup = $true
    } else {
        $json | Add-Member -MemberType NoteProperty -Name 'startup' -Value $true -Force
    }

    $json | ConvertTo-Json -Depth 100 |
        Set-Content -LiteralPath $settingsFile -Encoding UTF8

    Write-Info 'Restarting PowerToys'
    Start-Process $exe
}

# ============================================================
# MAIN
# ============================================================

function Main {
    Write-Section 'bulkInstaller.ps1'
    Write-Info "Script directory : $PSScriptRoot"
    Write-Info "Running as admin : $(Test-Admin)"

    if (-not (Test-Admin)) {
        Write-Warn 'Some steps need admin (services, HKLM keys). Re-run as Administrator if a step fails.'
    }
    if (-not (Test-Winget)) {
        throw 'winget is not available. Install "App Installer" from the Microsoft Store first.'
    }

    # Step 0 - turn off all current startup entries before we add ours
    Invoke-Step -Name 'Step 0 - Disable all current startup entries' -Action {
        Disable-AllStartups
    }

    # Each entry: display name -> action.  Add / remove / reorder freely.
    $steps = [ordered]@{
        'Step 1    - G-Helper (install + add to startup)'             = { Step-GHelper        }
        'Step 2.1  - Chrome (install + set as default browser)'       = { Step-Chrome         }
        'Step 2.2  - Chrome sign-in'                                  = { Step-ChromeSignIn   }
        'Step 3    - WireGuard (install + load configs + auto-start)' = { Step-WireGuard      }
        'Step 3.3  - Tailscale (install + login + auto-start)'        = { Step-Tailscale      }
        'Step 4    - RDP files (copy to desktop + encrypt password)'  = { Step-RDPFiles       }
        'Step 5    - Docker Desktop (WSL2 + login + auto-start)'      = { Step-Docker         }
        'Step 6    - VS Code (install + sign-in)'                     = { Step-VSCode         }
        'Step 7    - AWS CLI (install + configure)'                   = { Step-AWSCLI         }
        'Step 8    - Revo Uninstaller'                                = { Step-RevoUninstaller }
        'Step 9    - Sublime Text'                                    = { Step-SublimeText    }
        'Step 10   - WinRAR (default for archives, NOT .zip)'         = { Step-WinRAR         }
        'Step 11   - VLC'                                             = { Step-VLC            }
        'Step 12   - PowerToys (PowerRename only + startup)'          = { Step-PowerToys      }
    }

    foreach ($name in $steps.Keys) {
        Invoke-Step -Name $name -Action $steps[$name]
    }

    Write-Section 'All steps complete'
}

Main
