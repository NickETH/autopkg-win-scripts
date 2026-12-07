<#
.SYNOPSIS
    Sets up the baramundi Management Server (BMS) connection for AutoPkg for Windows.

.DESCRIPTION
    1. Installs the bConnect PowerShell module (latest version from GitHub) for all users.
       Only this step runs elevated (UAC prompt).
    2. Asks for the BMS settings and writes them to the AutoPkg config.json:
         BMS_SERVER1, BMS_SERVER_PORT, BMS_USERNAME1, BMS_IMPORT_OU_GUID,
         BMS_IMPORT_PATH_TST, BMS_OS4X64, BMS_OS4X86, BMS_OS4SRV
       All other keys in config.json are kept.
    3. Stores the bConnect password in the Windows Credential Manager (PasswordVault),
       exactly where SharedProcessors\BMSImporter.ps1 looks for it.
    4. Optionally tests the connection to bConnect and checks the import OU.

    Run this script as the user that runs AutoPkg, in a normal (non-elevated) Windows PowerShell.
    config.json and the Credential Manager entry are per user. If you start the script with
    "Run as administrator" under a different account, they end up in the wrong profile.

    Requires Windows PowerShell 5.1 (powershell.exe). PowerShell 7 cannot use the
    PasswordVault WinRT API that BMSImporter.ps1 uses.

    Values you do not pass as parameters are asked for interactively. The current value from
    config.json (or a sensible default) is shown in brackets; press Enter to keep it.
    If all eight BMS values are passed as parameters, the confirmation prompt is skipped and
    only the password is asked for.

.PARAMETER Help
    Shows this help page and exits. Same as: Get-Help .\Initialize-AutoPkgBMS.ps1 -Full

.PARAMETER ModuleOnly
    Only installs the bConnect module (step 1) and exits. config.json, the Credential Manager
    and the connection test are not touched. Combine with -Module Install to reinstall
    without being asked.

.PARAMETER ConfigPath
    Path to the AutoPkg config.json. Default: %APPDATA%\AutoPkg\config.json.
    For the Docker setup, use the config.json in the host folder "ConfigDir".

.PARAMETER CredentialEntry
    Resource name of the Credential Manager entry. Must match "bms_CM_entry" in the recipes.
    Default: AutoPKG-BMSImporter.

.PARAMETER Module
    What to do with the bConnect module:
      Ask      (default) Install if missing; if installed, ask before reinstalling.
      Install  Always (re)install the latest version from GitHub.
      Skip     Do not touch the module.

.PARAMETER SkipCredential
    Do not create or change the Credential Manager entry.

.PARAMETER SkipTest
    Do not run the connection test at the end.

.PARAMETER AcceptSelfSignedCertificate
    Accept a self-signed certificate on the bConnect server during the connection test.

.PARAMETER Server
    BMS_SERVER1: host name of the BMS server, e.g. bms.domain.tld (no https://, no path).

.PARAMETER Port
    BMS_SERVER_PORT: bConnect port. Default: 443.

.PARAMETER Username
    BMS_USERNAME1: bConnect user, e.g. DOMAIN\svc-autopkg. Default: the current user.
    The password is stored in the Credential Manager for this user name.

.PARAMETER ImportOuGuid
    BMS_IMPORT_OU_GUID: GUID of the BMS org unit the imported applications are assigned to.

.PARAMETER ImportPathTst
    BMS_IMPORT_PATH_TST: UNC path where BMSImporter copies the packages,
    e.g. \\bms-server\dip$\SW-Packs-in\Apl.

.PARAMETER OsX64
    BMS_OS4X64: valid operating systems for x64 applications, comma-separated,
    e.g. Windows10_x64,Windows11_x64.

.PARAMETER OsX86
    BMS_OS4X86: valid operating systems for x86 applications, comma-separated,
    e.g. Windows10.

.PARAMETER OsSrv
    BMS_OS4SRV: valid server operating systems, comma-separated,
    e.g. WindowsServer2022_x64,WindowsServer2025_x64.

.EXAMPLE
    .\Initialize-AutoPkgBMS.ps1

    Interactive setup: installs bConnect (if missing), asks for all values, stores the
    password and offers a connection test.

.EXAMPLE
    .\Initialize-AutoPkgBMS.ps1 -ModuleOnly

    Only installs the bConnect module (asks before reinstalling an existing one).

.EXAMPLE
    .\Initialize-AutoPkgBMS.ps1 -ModuleOnly -Module Install

    Reinstalls the latest bConnect module from GitHub without asking.

.EXAMPLE
    .\Initialize-AutoPkgBMS.ps1 -Module Skip -SkipCredential

    Changes only the BMS values in config.json and runs the connection test again.

.EXAMPLE
    .\Initialize-AutoPkgBMS.ps1 -ConfigPath D:\AutoPkg-Docker\Config\config.json -Module Skip

    Docker setup: writes the values to the config.json in the host folder "ConfigDir".

.EXAMPLE
    .\Initialize-AutoPkgBMS.ps1 -Server bms.domain.tld -Port 443 -Username DOMAIN\svc-autopkg -ImportOuGuid E38E1FA4-4E18-4208-90D9-175E89ABB14C -ImportPathTst \\bms\dip$\SW-Packs-in\Apl -OsX64 Windows10_x64,Windows11_x64 -OsX86 Windows10 -OsSrv WindowsServer2022_x64 -SkipTest

    All values as parameters: no confirmation prompt, only the password is asked for.

.NOTES
    Exit codes: 0 = OK, 1 = aborted or error, 2 = settings saved but connection test failed.

.LINK
    https://github.com/baramundisoftware/PS-bConnect

.LINK
    https://github.com/autopkg/NickETH-recipes/blob/master/SharedProcessors/BMSImporter.ps1
#>
[CmdletBinding()]
param(
    [switch]$Help,
    [switch]$ModuleOnly,
    [string]$ConfigPath = (Join-Path $env:APPDATA 'AutoPkg\config.json'),
    [string]$CredentialEntry = 'AutoPKG-BMSImporter',
    [ValidateSet('Ask', 'Install', 'Skip')]
    [string]$Module = 'Ask',
    [switch]$SkipCredential,
    [switch]$SkipTest,
    # Passed to Initialize-bConnect for the connection test
    [switch]$AcceptSelfSignedCertificate,

    [string]$Server,
    [string]$Port,
    [string]$Username,
    [string]$ImportOuGuid,
    [string]$ImportPathTst,
    [string]$OsX64,
    [string]$OsX86,
    [string]$OsSrv
)
# Placed after the help block, otherwise Get-Help does not find the help
#Requires -Version 5.1
#Requires -PSEdition Desktop

if ($Help) {
    Get-Help $PSCommandPath -Full
    exit 0
}
if ($ModuleOnly -and $Module -eq 'Skip') {
    throw '-ModuleOnly cannot be combined with -Module Skip.'
}

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$bConnectZipUrl = 'https://github.com/baramundisoftware/PS-bConnect/archive/refs/heads/master.zip'

# Defaults if config.json has no value yet
$defaults = @{
    BMS_SERVER_PORT = '443'
    BMS_USERNAME1   = "$env:USERDOMAIN\$env:USERNAME"
    BMS_OS4X64      = 'Windows7_x64,Windows8_x64,Windows10_x64,Windows11_x64'
    BMS_OS4X86      = 'Windows7,Windows8,Windows10'
    BMS_OS4SRV      = 'WindowsServer2008R2_x64,WindowsServer2012_x64,WindowsServer2016_x64,WindowsServer2019_x64,WindowsServer2022_x64,WindowsServer2025_x64'
}

# ------------------------------------------------------------------ Helpers

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "=== $Text" -ForegroundColor Cyan
}

function Read-YesNo([string]$Prompt, [bool]$Default) {
    $suffix = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $a = (Read-Host "$Prompt $suffix").Trim().ToLowerInvariant()
        if (-not $a) { return $Default }
        if ($a -in 'y', 'yes', 'j', 'ja') { return $true }
        if ($a -in 'n', 'no', 'nein') { return $false }
    }
}

# Each normalizer returns the cleaned value, or $null if the value is invalid.
$normalize = @{
    BMS_SERVER1 = {
        param($v)
        $v = ($v -replace '^\s*https?://', '').TrimEnd('/')
        if ($v -match '^[A-Za-z0-9.\-]+$') { $v } else { $null }
    }
    BMS_SERVER_PORT = {
        param($v)
        $n = 0
        if ([int]::TryParse($v, [ref]$n) -and $n -ge 1 -and $n -le 65535) { [string]$n } else { $null }
    }
    BMS_USERNAME1 = {
        param($v)
        if ($v -match '\S') { $v.Trim() } else { $null }
    }
    BMS_IMPORT_OU_GUID = {
        param($v)
        $g = [guid]::Empty
        if ([guid]::TryParse($v.Trim(), [ref]$g)) { $g.ToString().ToUpperInvariant() } else { $null }
    }
    BMS_IMPORT_PATH_TST = {
        param($v)
        $v = $v.Trim().Trim('"').TrimEnd('\')
        if ($v -match '^(\\\\[^\\]+\\.+|[A-Za-z]:\\.*)$') { $v } else { $null }
    }
}
$osList = {
    param($v)
    $items = @($v -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($items.Count -gt 0 -and -not ($items | Where-Object { $_ -notmatch '^[A-Za-z0-9_]+$' })) { $items -join ',' } else { $null }
}
$normalize.BMS_OS4X64 = $osList
$normalize.BMS_OS4X86 = $osList
$normalize.BMS_OS4SRV = $osList

function Get-Setting {
    param(
        [string]$Key,
        [string]$Prompt,
        [string]$Hint,
        [string]$GivenValue,
        [string]$Current
    )
    $check = $normalize[$Key]
    if ($GivenValue) {
        $v = & $check $GivenValue
        if ($null -eq $v) { throw "Invalid value for ${Key}: '$GivenValue'. $Hint" }
        Write-Host "$Prompt : $v"
        return $v
    }
    $default = if ($Current) { $Current } else { $defaults[$Key] }
    while ($true) {
        $label = if ($default) { "$Prompt [$default]" } else { $Prompt }
        $raw = Read-Host $label
        if (-not $raw.Trim()) { $raw = $default }
        if (-not $raw) { Write-Warning 'A value is required.'; continue }
        $v = & $check $raw
        if ($null -ne $v) { return $v }
        Write-Warning $Hint
    }
}

# Pretty JSON writer: 2-space indent, keys sorted (like AutoPkg's own config.json),
# no \u escaping of ' < > & (Windows PowerShell's ConvertTo-Json does that and indents oddly).
function ConvertTo-JsonString([string]$s) {
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($c in $s.ToCharArray()) {
        $code = [int]$c
        if ($c -eq [char]'"') { [void]$sb.Append('\"') }
        elseif ($c -eq [char]'\') { [void]$sb.Append('\\') }
        elseif ($code -eq 10) { [void]$sb.Append('\n') }
        elseif ($code -eq 13) { [void]$sb.Append('\r') }
        elseif ($code -eq 9) { [void]$sb.Append('\t') }
        elseif ($code -lt 32) { [void]$sb.Append(('\u{0:x4}' -f $code)) }
        else { [void]$sb.Append($c) }
    }
    [void]$sb.Append('"')
    $sb.ToString()
}

function ConvertTo-PrettyJson($Value, [int]$Level = 0) {
    $pad = '  ' * ($Level + 1)
    $end = '  ' * $Level
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return (ConvertTo-JsonString $Value) }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [ValueType]) { return [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $Value) }

    $pairs = $null
    if ($Value -is [Collections.IDictionary]) {
        $pairs = @{}
        foreach ($k in $Value.Keys) { $pairs[[string]$k] = $Value[$k] }
    } elseif ($Value -is [Collections.IEnumerable]) {
        $items = @(foreach ($i in $Value) { $pad + (ConvertTo-PrettyJson $i ($Level + 1)) })
        if ($items.Count -eq 0) { return '[]' }
        return "[`n" + ($items -join ",`n") + "`n$end]"
    } else {
        $pairs = @{}
        foreach ($p in $Value.PSObject.Properties) { $pairs[$p.Name] = $p.Value }
    }
    $keys = [string[]]@($pairs.Keys)
    if ($keys.Count -eq 0) { return '{}' }
    [Array]::Sort($keys, [StringComparer]::Ordinal)
    $lines = foreach ($k in $keys) { $pad + (ConvertTo-JsonString $k) + ': ' + (ConvertTo-PrettyJson $pairs[$k] ($Level + 1)) }
    return "{`n" + ($lines -join ",`n") + "`n$end}"
}

function Get-PasswordVault {
    [void][Windows.Security.Credentials.PasswordVault,Windows.Security.Credentials,ContentType=WindowsRuntime]
    New-Object Windows.Security.Credentials.PasswordVault
}

function Get-VaultEntries($Vault, [string]$Resource) {
    # FindAllByResource throws "Element not found" if there is no entry
    try { @($Vault.FindAllByResource($Resource)) } catch { @() }
}

# ------------------------------------------------------------------ 1. bConnect module

function Install-bConnectModule {
    $work = Join-Path $env:TEMP ('AutoPkgBMS-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work | Out-Null
    $script = Join-Path $work 'Install-bConnect.ps1'
    $log = Join-Path $work 'install.log'

    # Runs elevated. Installs the GitHub master of PS-bConnect into
    # %ProgramFiles%\WindowsPowerShell\Modules\bConnect\<ModuleVersion>.
    # The PSGallery package is outdated; installing straight from GitHub also avoids
    # the NuGet provider / PSGallery setup and a later Update-Module overwriting the newer code.
    $code = @'
param([string]$Url, [string]$Log)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Start-Transcript -Path $Log | Out-Null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $tmp = Split-Path $Log
    $zip = Join-Path $tmp 'bConnect.zip'
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $zip
    Expand-Archive -Path $zip -DestinationPath (Join-Path $tmp 'unzip') -Force
    $src = Join-Path $tmp 'unzip\PS-bConnect-master\bConnect'
    $psd1 = Join-Path $src 'bConnect.psd1'
    if (-not (Test-Path $psd1)) { throw "Unexpected archive layout, $psd1 not found" }
    $ver = (Import-PowerShellDataFile $psd1).ModuleVersion
    $dest = Join-Path $env:ProgramFiles "WindowsPowerShell\Modules\bConnect\$ver"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item -Path (Join-Path $src '*') -Destination $dest -Recurse -Force
    Get-ChildItem $dest -Recurse -File | Unblock-File
    Write-Host "bConnect $ver installed to $dest"
    Stop-Transcript | Out-Null
    exit 0
} catch {
    Write-Host "ERROR: $_"
    Stop-Transcript | Out-Null
    exit 1
}
'@
    Set-Content -Path $script -Value $code -Encoding UTF8

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$script`" -Url `"$bConnectZipUrl`" -Log `"$log`""
    try {
        if ($isAdmin) {
            $p = Start-Process powershell.exe -ArgumentList $argList -Wait -PassThru -NoNewWindow
        } else {
            Write-Host 'Installing for all users requires administrator rights (UAC prompt).'
            $p = Start-Process powershell.exe -ArgumentList $argList -Wait -PassThru -Verb RunAs -WindowStyle Hidden
        }
        if (Test-Path $log) {
            Get-Content $log | Where-Object { $_ -match '^(bConnect |ERROR:)' } | ForEach-Object { Write-Host $_ }
        }
        if ($p.ExitCode -ne 0) { throw "bConnect installation failed (exit code $($p.ExitCode))" }
    } finally {
        Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($Module -ne 'Skip') {
    Write-Step 'bConnect PowerShell module'
    $installed = Get-Module -ListAvailable -Name bConnect | Sort-Object Version -Descending | Select-Object -First 1
    $doInstall = $true
    if ($installed -and $Module -eq 'Ask') {
        Write-Host "Installed: bConnect $($installed.Version) ($($installed.ModuleBase))"
        $doInstall = Read-YesNo 'Reinstall the latest version from GitHub?' $false
    }
    if ($doInstall) { Install-bConnectModule }
}
if ($ModuleOnly) { exit 0 }

# ------------------------------------------------------------------ 2. Settings

Write-Step "BMS settings ($ConfigPath)"

$cfg = $null
if (Test-Path $ConfigPath) {
    $raw = [IO.File]::ReadAllText($ConfigPath).TrimStart([char]0xFEFF)
    if ($raw.Trim()) {
        try { $cfg = $raw | ConvertFrom-Json }
        catch { throw "config.json is not valid JSON: $ConfigPath`n$($_.Exception.Message)" }
    }
} else {
    Write-Host 'config.json does not exist yet and will be created.'
}
if (-not $cfg) { $cfg = New-Object PSObject }

function Get-CfgValue([string]$Key) {
    $p = $cfg.PSObject.Properties[$Key]
    if ($p -and $null -ne $p.Value) { [string]$p.Value } else { $null }
}

Write-Host 'Press Enter to keep the value in brackets.'
$settings = [ordered]@{}
$settings.BMS_SERVER1 = Get-Setting BMS_SERVER1 'BMS server (FQDN)' `
    'Enter the host name only, e.g. bms.domain.tld (no https://, no path).' $Server (Get-CfgValue BMS_SERVER1)
$settings.BMS_SERVER_PORT = Get-Setting BMS_SERVER_PORT 'bConnect port' `
    'Enter a port number between 1 and 65535.' $Port (Get-CfgValue BMS_SERVER_PORT)
$settings.BMS_USERNAME1 = Get-Setting BMS_USERNAME1 'bConnect user name (DOMAIN\user)' `
    'Enter a user name.' $Username (Get-CfgValue BMS_USERNAME1)
$settings.BMS_IMPORT_OU_GUID = Get-Setting BMS_IMPORT_OU_GUID 'GUID of the import OU' `
    'Enter a GUID, e.g. E38E1FA4-4E18-4208-90D9-175E89ABB14C.' $ImportOuGuid (Get-CfgValue BMS_IMPORT_OU_GUID)
$settings.BMS_IMPORT_PATH_TST = Get-Setting BMS_IMPORT_PATH_TST 'Import path for packages (UNC)' `
    'Enter a UNC path (\\server\share\...) or a local path (D:\...).' $ImportPathTst (Get-CfgValue BMS_IMPORT_PATH_TST)
$settings.BMS_OS4X64 = Get-Setting BMS_OS4X64 'Valid OS for x64 apps (comma-separated)' `
    'Enter BMS OS names separated by commas, e.g. Windows10_x64,Windows11_x64.' $OsX64 (Get-CfgValue BMS_OS4X64)
$settings.BMS_OS4X86 = Get-Setting BMS_OS4X86 'Valid OS for x86 apps (comma-separated)' `
    'Enter BMS OS names separated by commas, e.g. Windows10.' $OsX86 (Get-CfgValue BMS_OS4X86)
$settings.BMS_OS4SRV = Get-Setting BMS_OS4SRV 'Valid server OS (comma-separated)' `
    'Enter BMS OS names separated by commas, e.g. WindowsServer2022_x64.' $OsSrv (Get-CfgValue BMS_OS4SRV)

if (-not (Test-Path -LiteralPath $settings.BMS_IMPORT_PATH_TST)) {
    Write-Warning "Import path is not reachable from this machine right now: $($settings.BMS_IMPORT_PATH_TST)"
}

Write-Host ''
foreach ($k in $settings.Keys) { Write-Host ('  {0,-20} {1}' -f $k, $settings[$k]) }
Write-Host ''
# Ask for confirmation unless every value was passed as a parameter (unattended use)
$allGiven = $Server -and $Port -and $Username -and $ImportOuGuid -and $ImportPathTst -and $OsX64 -and $OsX86 -and $OsSrv
if (-not $allGiven -and -not (Read-YesNo "Write these values to $ConfigPath ?" $true)) {
    Write-Host 'Aborted, nothing was changed.'
    exit 1
}

foreach ($k in $settings.Keys) {
    $cfg | Add-Member -NotePropertyName $k -NotePropertyValue $settings[$k] -Force
}
$dir = Split-Path $ConfigPath
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
if (Test-Path $ConfigPath) {
    $backup = "$ConfigPath.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
    Copy-Item $ConfigPath $backup
    Write-Host "Backup: $backup"
}
[IO.File]::WriteAllText($ConfigPath, (ConvertTo-PrettyJson $cfg) + "`n", (New-Object Text.UTF8Encoding($false)))
Write-Host "Written: $ConfigPath" -ForegroundColor Green

# ------------------------------------------------------------------ 3. Credential

$vault = Get-PasswordVault
$user = $settings.BMS_USERNAME1

if (-not $SkipCredential) {
    Write-Step "Credential Manager entry '$CredentialEntry'"
    $entries = Get-VaultEntries $vault $CredentialEntry
    $store = $true
    if ($entries.Count -gt 0) {
        $names = ($entries | ForEach-Object { $_.UserName }) -join ', '
        Write-Host "Existing entry for: $names"
        $sameUser = @($entries | Where-Object { $_.UserName -eq $user }).Count -gt 0
        if ($sameUser -and $entries.Count -eq 1) {
            $store = Read-YesNo 'Replace the stored password?' $false
        } else {
            # BMSImporter.ps1 only checks that an entry for the resource exists and then
            # retrieves it with BMS_USERNAME1. An entry for another user would make it fail.
            Write-Warning "The entry does not match '$user'. BMSImporter would fail with it."
            $store = Read-YesNo 'Replace it?' $true
        }
    }
    if ($store) {
        while ($true) {
            $p1 = Read-Host "Password for $user" -AsSecureString
            $p2 = Read-Host 'Repeat password' -AsSecureString
            $s1 = (New-Object PSCredential('x', $p1)).GetNetworkCredential().Password
            $s2 = (New-Object PSCredential('x', $p2)).GetNetworkCredential().Password
            if (-not $s1) { Write-Warning 'The password must not be empty.'; continue }
            if ($s1 -cne $s2) { Write-Warning 'The passwords do not match.'; continue }
            break
        }
        foreach ($e in $entries) { $vault.Remove($e) }
        $vault.Add((New-Object Windows.Security.Credentials.PasswordCredential($CredentialEntry, $user, $s1)))
        $s1 = $null; $s2 = $null
        [void]$vault.Retrieve($CredentialEntry, $user)
        Write-Host "Stored in Credential Manager (Web Credentials): $CredentialEntry / $user" -ForegroundColor Green
    }
}

# ------------------------------------------------------------------ 4. Connection test

if (-not $SkipTest) {
    Write-Step 'Connection test'
    if (-not (Read-YesNo "Test the connection to $($settings.BMS_SERVER1):$($settings.BMS_SERVER_PORT) now?" $true)) { exit 0 }
    try {
        Import-Module bConnect -Force
        $c = $vault.Retrieve($CredentialEntry, $user)
        $c.RetrievePassword()
        $cred = New-Object PSCredential($c.UserName, (ConvertTo-SecureString $c.Password -AsPlainText -Force))
        $init = @{ Server = $settings.BMS_SERVER1; Port = $settings.BMS_SERVER_PORT; Credentials = $cred }
        if ($AcceptSelfSignedCertificate) { $init.AcceptSelfSignedCertificate = $true }
        Initialize-bConnect @init

        $info = Get-bConnectInfo
        if (-not $info) { throw 'No answer from bConnect (check server, port, user and password).' }
        Write-Host "Connected. bMS version: $($info.bMSVersion)" -ForegroundColor Green

        $ou = @(Get-bConnectOrgUnit -OrgUnit $settings.BMS_IMPORT_OU_GUID) | Where-Object { $_ }
        if ($ou) {
            Write-Host "Import OU found: $($ou[0].Name)" -ForegroundColor Green
        } else {
            Write-Warning "Import OU $($settings.BMS_IMPORT_OU_GUID) not found or not accessible for $user."
        }
    } catch {
        Write-Warning "Connection test failed: $($_.Exception.Message)"
        Write-Host 'The settings are saved. Fix the cause and run the test again with: -Module Skip -SkipCredential'
        exit 2
    }
}
