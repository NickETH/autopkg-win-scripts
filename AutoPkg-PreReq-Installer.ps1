#Requires -Version 5.1
<#
.SYNOPSIS
    Install prerequisites for AutoPkg on Windows x64.

.DESCRIPTION
    Stage 1 (current user)  : Download all packages into <WorkDir>\Downloads.
    Stage 2 (elevated)      : Install the packages, enable .NET 3.5 and populate C:\Tools\MSITools
                              (SDK MSI tools, 7z.exe/7z.dll, innounp.exe, MultiMakeCab.vbs, ResourceHacker.exe).
                              Runs in a separate elevated PowerShell process (same script, -ElevatedStage).
    Stage 3 (current user)  : Create %LOCALAPPDATA%\py.ini and install AutoPkg.msi for the current user.

    Re-runs are idempotent: existing downloads are reused (use -Redownload to refresh them) and
    already installed packages are skipped (use -Reinstall to force).

.NOTES
    Version 1.0 20220502, Nick Heim
    Version 1.1 20231116, Nick Heim. Updated github download links, dotnet3 install
    Version 1.2 20241110, Nick Heim. Updated github download link and speed up downloads
    Version 1.3 20250925, Nick Heim. Updated github download link
    Version 1.4 20260929, Nick Heim. Updated 7-zip and git download link
    Version 1.5 20261127, Nick Heim. Updated Python to 3.14, added ResHacker. Works only with AP 3.x!
    Version 2.0 20261208, Restructured: error handling, logging, idempotency, elevated PS stage,
                          added 7z.exe/7z.dll, innounp.exe and Inno Setup 6.x.
#>
[CmdletBinding()]
param(
    [string]$WorkDir = $PSScriptRoot,
    [string]$ToolsDir = 'C:\Tools',
    [string]$PythonVersion = '3.14',
    [int]$InnoSetupMajor = 6,
    [string]$AutoPkgMsiFilter = 'AutoPkg_64_*_EN.msi',
    [switch]$Redownload,
    [switch]$Reinstall,
    [switch]$ElevatedStage
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # speeds up Invoke-WebRequest massively in PS 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$DownloadDir   = Join-Path $WorkDir 'Downloads'
$LogDir        = Join-Path $WorkDir 'Logs'
$InstToolsFldr = Join-Path $ToolsDir 'MSITools'
$PyShort       = $PythonVersion -replace '\.', ''   # 3.14 -> 314

#region Helpers ---------------------------------------------------------------------------------

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $color = @{ INFO = 'Gray'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
    Write-Host ('{0:HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message) -ForegroundColor $color
}

function Test-IsAdmin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Resolve-Link {
    # Turns relative hrefs (e.g. "a/7z2301-x64.msi") into absolute URLs
    param([string]$BaseUrl, [string]$Href)
    ([Uri]::new([Uri]$BaseUrl, $Href)).AbsoluteUri
}

function Save-Download {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Path,
        [string]$UserAgent
    )
    if ((Test-Path -LiteralPath $Path) -and -not $Redownload) {
        Write-Log "Already downloaded, skipping: $(Split-Path $Path -Leaf)"
        return
    }
    Write-Log "Downloading $Url"
    $tmp = "$Path.part"
    $iwr = @{ Uri = $Url; OutFile = $tmp; UseBasicParsing = $true }
    if ($UserAgent) { $iwr.UserAgent = $UserAgent }
    Invoke-WebRequest @iwr
    Move-Item -LiteralPath $tmp -Destination $Path -Force

    if ($Path -match '\.(exe|msi)$') {
        $sig = Get-AuthenticodeSignature -LiteralPath $Path
        if ($sig.Status -eq 'Valid') {
            Write-Log "  Signature OK: $($sig.SignerCertificate.Subject)"
        } else {
            Write-Log "  Signature status '$($sig.Status)' for $(Split-Path $Path -Leaf)" 'WARN'
        }
    }
}

function Invoke-Installer {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string]$Arguments,
        [int[]]$SuccessCodes = @(0, 1641, 3010)
    )
    Write-Log "Running: $FilePath $Arguments"
    $sp = @{ FilePath = $FilePath; Wait = $true; PassThru = $true }
    if ($Arguments) { $sp.ArgumentList = $Arguments }
    $proc = Start-Process @sp
    if ($SuccessCodes -notcontains $proc.ExitCode) {
        throw "'$FilePath' failed with exit code $($proc.ExitCode)"
    }
    if ($proc.ExitCode -in 1641, 3010) { Write-Log '  Reboot required.' 'WARN' }
}

function Copy-FromZip {
    # Extracts a zip to a temp folder and copies the named files (searched recursively) to $Destination
    param([string]$Zip, [string[]]$FileNames, [string]$Destination)
    $tmp = Join-Path $env:TEMP ('ap-unzip-' + [guid]::NewGuid())
    try {
        Expand-Archive -LiteralPath $Zip -DestinationPath $tmp -Force
        foreach ($name in $FileNames) {
            $file = Get-ChildItem -LiteralPath $tmp -Recurse -File -Filter $name | Select-Object -First 1
            if (-not $file) { throw "'$name' not found in $Zip" }
            Copy-Item -LiteralPath $file.FullName -Destination $Destination -Force
            Write-Log "  Copied $name -> $Destination"
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-GitHubAsset {
    param([string]$Repo, [string]$Filter)
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -UseBasicParsing
    $url = @($rel.assets.browser_download_url | Where-Object { $_ -like "*/$Filter" })
    if ($url.Count -ne 1) { throw "Expected exactly one asset matching '$Filter' in $Repo $($rel.tag_name), found $($url.Count)" }
    $url[0]
}

function Get-PythonExe {
    foreach ($hive in 'HKLM:', 'HKCU:') {
        $key = "$hive\SOFTWARE\Python\PythonCore\$PythonVersion\InstallPath"
        $exe = (Get-ItemProperty -Path $key -ErrorAction SilentlyContinue).ExecutablePath
        if ($exe -and (Test-Path $exe)) { return $exe }
    }
    $fallback = Join-Path $env:ProgramFiles "Python$PyShort\python.exe"
    if (Test-Path $fallback) { return $fallback }
    $null
}

#endregion

#region Package definitions ---------------------------------------------------------------------
# GetUrl : runs in stage 1 (user)      -> returns the download URL
# Test   : runs in stage 2 (elevated)  -> $true if already installed
# Install: runs in stage 2 (elevated)  -> param($file)

$InnoDir = Join-Path ${env:ProgramFiles(x86)} "Inno Setup $InnoSetupMajor"

$Packages = @(
    [pscustomobject]@{
        Name   = "Python $PythonVersion x64"
        File   = 'Python3-x64.exe'
        GetUrl = {
            $base = 'https://www.python.org/downloads/windows/'
            $re   = 'python-' + [regex]::Escape($PythonVersion) + '\.(\d+)-amd64\.exe$'
            $url  = (Invoke-WebRequest $base -UseBasicParsing).Links.href |
                Where-Object { $_ -match $re } | Select-Object -Unique |
                Sort-Object { [int]([regex]::Match($_, $re).Groups[1].Value) } -Descending |
                Select-Object -First 1
            if (-not $url) { throw "No Python $PythonVersion x64 installer found on $base" }
            Resolve-Link $base $url
        }
        Test    = { [bool](Get-PythonExe) }
        Install = { param($f) Invoke-Installer $f '/quiet InstallAllUsers=1 PrependPath=1 Include_launcher=1' }
    }
    [pscustomobject]@{
        Name    = 'VS BuildTools 2022 (MSBuild)'
        File    = 'vs_BuildTools.exe'
        GetUrl  = { 'https://aka.ms/vs/17/release/vs_BuildTools.exe' }
        Test    = {
            $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
            (Test-Path $vswhere) -and [bool](& $vswhere -products * -requires Microsoft.VisualStudio.Workload.MSBuildTools -property installationPath)
        }
        Install = { param($f) Invoke-Installer $f '--add Microsoft.VisualStudio.Workload.MSBuildTools --quiet --wait --norestart' }
    }
    [pscustomobject]@{
        Name    = 'Windows SDK (MSI tools, signing tools)'
        File    = 'winsdksetup.exe'
        GetUrl  = { 'https://go.microsoft.com/fwlink/?linkid=2164145' }
        Test    = { [bool](Get-ChildItem (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin') -Recurse -Filter WiMakCab.vbs -ErrorAction SilentlyContinue | Select-Object -First 1) }
        Install = { param($f) Invoke-Installer $f '/features OptionId.MSIInstallTools OptionId.DesktopCPPx86 OptionId.DesktopCPPx64 OptionId.SigningTools /ceip off /q /norestart' }
    }
    [pscustomobject]@{
        Name   = '7-Zip x64'
        File   = '7zip-x64.msi'
        GetUrl = {
            $base = 'https://www.7-zip.org/download.html'
            $href = (Invoke-WebRequest $base -UseBasicParsing).Links.href |
                Where-Object { $_ -match '7z\d+-x64\.msi$' } | Select-Object -First 1
            if (-not $href) { throw "No 7-Zip x64 MSI found on $base" }
            Resolve-Link $base $href
        }
        Test    = { Test-Path (Join-Path $env:ProgramFiles '7-Zip\7z.exe') }
        Install = { param($f) Invoke-Installer 'msiexec.exe' "/i `"$f`" /qn /norestart" }
    }
    [pscustomobject]@{
        Name   = 'Git x64'
        File   = 'Git-x64.exe'
        GetUrl = {
            $url = ((Invoke-WebRequest https://git-scm.com/install/windows -UseBasicParsing).Links |
                Where-Object outerHTML -Match 'Git for Windows/x64 Setup' | Select-Object -First 1).href
            if (-not $url) { throw 'No Git x64 installer link found' }
            $url
        }
        Test    = { Test-Path (Join-Path $env:ProgramFiles 'Git\cmd\git.exe') }
        Install = { param($f) Invoke-Installer $f '/ALLUSERS /COMPONENTS="*ext,gitlfs,assoc,assoc_sh" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART' }
    }
    [pscustomobject]@{
        Name    = 'NAnt 0.92'
        File    = 'NANT.zip'
        GetUrl  = { 'https://sourceforge.net/projects/nant/files/nant/0.92/nant-0.92-bin.zip/download' }
        UserAgent = 'NotABrowser'   # SourceForge only serves the file directly to non-browser agents
        Test    = { Test-Path (Join-Path $ToolsDir 'nant-0.92') }
        Install = { param($f) Expand-Archive -LiteralPath $f -DestinationPath $ToolsDir -Force }
    }
    [pscustomobject]@{
        Name    = 'WiX Toolset 3.x'
        File    = 'WixToolset.exe'
        GetUrl  = { Get-GitHubAsset 'wixtoolset/wix3' 'wix3*.exe' }
        Test    = { [bool][Environment]::GetEnvironmentVariable('WIX', 'Machine') }
        Install = { param($f) Invoke-Installer $f '/install /quiet /norestart' }
    }
    [pscustomobject]@{
        Name   = "Inno Setup $InnoSetupMajor.x"
        File   = "innosetup-$InnoSetupMajor.exe"
        GetUrl = {
            # Latest stable release of the requested major version (no previews)
            $re  = "innosetup-$InnoSetupMajor\.(\d+)\.(\d+)\.exe$"
            $url = (Invoke-WebRequest https://jrsoftware.org/isdl.php -UseBasicParsing).Links.href |
                Where-Object { $_ -match $re } | Select-Object -Unique |
                Sort-Object { $m = [regex]::Match($_, $re); [version]"$InnoSetupMajor.$($m.Groups[1].Value).$($m.Groups[2].Value)" } -Descending |
                Select-Object -First 1
            if (-not $url) {
                # Fallback: GitHub releases (tags look like is-6_7_4)
                $rel = Invoke-RestMethod https://api.github.com/repos/jrsoftware/issrc/releases?per_page=100 -UseBasicParsing |
                    Where-Object { -not $_.prerelease -and $_.tag_name -like "is-$($InnoSetupMajor)_*" } | Select-Object -First 1
                $url = $rel.assets.browser_download_url | Where-Object { $_ -match $re } | Select-Object -First 1
            }
            if (-not $url) { throw "No Inno Setup $InnoSetupMajor.x installer found" }
            $url
        }
        Test    = { Test-Path (Join-Path $InnoDir 'ISCC.exe') }
        Install = { param($f) Invoke-Installer $f "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /ALLUSERS /DIR=`"$InnoDir`"" }
    }
    [pscustomobject]@{
        Name    = 'AutoPkg'
        File    = 'AutoPkg.msi'
        GetUrl  = { Get-GitHubAsset 'NickETH/autopkg' $AutoPkgMsiFilter }
        Test    = { $false }   # advertising is cheap and repeatable
        Install = { param($f) Invoke-Installer 'msiexec.exe' "/jm `"$f`" /qn" }
    }
)

# Plain downloads (no installer), consumed in stage 2 when populating MSITools
$ExtraDownloads = @(
    @{ File = 'innounpacker.zip';     Url = 'https://www.rathlev-home.de/tools/download/innounpacker.zip' }
    @{ File = 'MultiMakeCab.vbs.zip'; Url = 'https://gist.github.com/NickETH/acf4e01124a20cef0d45e0922e058fcb/archive/31b431cb140ba4b2d58812eeb7f9db892ee762f5.zip' }
    @{ File = 'ResourceHacker.zip';   Url = 'https://angusj.com/resourcehacker/resource_hacker.zip' }
)

#endregion

#region Stages ----------------------------------------------------------------------------------

function Invoke-DownloadStage {
    Write-Log '=== Stage 1: Downloads ==='
    New-Item -ItemType Directory -Path $DownloadDir -Force | Out-Null
    foreach ($pkg in $Packages) {
        $path = Join-Path $DownloadDir $pkg.File
        if ((Test-Path $path) -and -not $Redownload) {
            Write-Log "Already downloaded, skipping: $($pkg.File)"
            continue
        }
        $url = & $pkg.GetUrl
        Save-Download -Url $url -Path $path -UserAgent $pkg.UserAgent
    }
    foreach ($dl in $ExtraDownloads) {
        Save-Download -Url $dl.Url -Path (Join-Path $DownloadDir $dl.File)
    }
}

function Invoke-ElevatedStage {
    Write-Log '=== Stage 2: Installation (elevated) ==='
    New-Item -ItemType Directory -Path $InstToolsFldr -Force | Out-Null

    foreach ($pkg in $Packages) {
        if (-not $Reinstall -and (& $pkg.Test)) {
            Write-Log "$($pkg.Name): already installed, skipping"
            continue
        }
        Write-Log "$($pkg.Name): installing"
        & $pkg.Install (Join-Path $DownloadDir $pkg.File)
    }

    # .NET 3.5 (needed by WiX 3)
    if ((Get-WindowsOptionalFeature -Online -FeatureName NetFx3).State -ne 'Enabled') {
        Write-Log 'Enabling .NET Framework 3.5'
        Enable-WindowsOptionalFeature -Online -FeatureName NetFx3 -NoRestart | Out-Null
    } else {
        Write-Log '.NET Framework 3.5 already enabled'
    }

    Write-Log "Populating $InstToolsFldr"

    # Windows SDK MSI tools: take the x86 folder of the newest SDK version
    $kitBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
    $sdkX86 = Get-ChildItem -LiteralPath $kitBin -Directory |
        Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' -and (Test-Path (Join-Path $_.FullName 'x86\WiMakCab.vbs')) } |
        Sort-Object { [version]$_.Name } -Descending |
        Select-Object -First 1 |
        ForEach-Object { Join-Path $_.FullName 'x86' }
    if (-not $sdkX86 -and (Test-Path (Join-Path $kitBin 'x86\WiMakCab.vbs'))) { $sdkX86 = Join-Path $kitBin 'x86' }  # old unversioned layout
    if (-not $sdkX86) { throw "WiMakCab.vbs not found below $kitBin - Windows SDK install incomplete?" }
    Write-Log "  SDK tools from $sdkX86"
    Copy-Item -Path (Join-Path $sdkX86 'Wi*.vbs'), (Join-Path $sdkX86 'Msi*.exe') -Destination $InstToolsFldr -Force

    # 7z.exe + 7z.dll from the installed 7-Zip
    $sevenZipDir = Join-Path $env:ProgramFiles '7-Zip'
    foreach ($f in '7z.exe', '7z.dll') {
        Copy-Item -LiteralPath (Join-Path $sevenZipDir $f) -Destination $InstToolsFldr -Force
        Write-Log "  Copied $f -> $InstToolsFldr"
    }

    # innounp.exe, MultiMakeCab.vbs, ResourceHacker.exe
    Copy-FromZip (Join-Path $DownloadDir 'innounpacker.zip')     'innounp.exe'        $InstToolsFldr
    Copy-FromZip (Join-Path $DownloadDir 'MultiMakeCab.vbs.zip') 'MultiMakeCab.vbs'   $InstToolsFldr
    Copy-FromZip (Join-Path $DownloadDir 'ResourceHacker.zip')   'ResourceHacker.exe' $InstToolsFldr
}

function Invoke-UserStage {
    Write-Log '=== Stage 3: User configuration ==='

    # py.ini redirects the AutoPkg shebang to the Windows python.exe
    $pythonExe = Get-PythonExe
    if (-not $pythonExe) { throw "Python $PythonVersion not found after installation" }
    $pyIni = Join-Path $env:LOCALAPPDATA 'py.ini'
    @"
[commands]
/usr/local/autopkg/python=$pythonExe
"@ | Set-Content -LiteralPath $pyIni -Encoding Ascii
    Write-Log "Wrote $pyIni -> $pythonExe"

    # Install the (advertised) AutoPkg package for the current user
    Invoke-Installer 'msiexec.exe' "/i `"$(Join-Path $DownloadDir 'AutoPkg.msi')`""

    # Refresh PATH so the new shell sees Python/Git
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    Start-Process -FilePath 'cmd.exe' -ArgumentList '/k cd /d C:\Tools\AutoPkg && autopkg.py' -WorkingDirectory 'C:\Tools'
}

#endregion

#region Main ------------------------------------------------------------------------------------

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$stageName = 'user'
if ($ElevatedStage) { $stageName = 'elevated' }
Start-Transcript -Path (Join-Path $LogDir ('AP-PreReq-{0}-{1:yyyyMMdd-HHmmss}.log' -f $stageName, (Get-Date))) | Out-Null

try {
    if ($ElevatedStage) {
        Invoke-ElevatedStage
        exit 0
    }

    Invoke-DownloadStage

    if (Test-IsAdmin) {
        Invoke-ElevatedStage
    } else {
        Write-Log 'Starting elevated stage (UAC prompt)...'
        $argList = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', "`"$PSCommandPath`"",
            '-ElevatedStage',
            '-WorkDir', "`"$WorkDir`"",
            '-ToolsDir', "`"$ToolsDir`"",
            '-PythonVersion', $PythonVersion,
            '-InnoSetupMajor', $InnoSetupMajor,
            '-AutoPkgMsiFilter', "`"$AutoPkgMsiFilter`""
        )
        if ($Reinstall) { $argList += '-Reinstall' }
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList ($argList -join ' ') -Verb RunAs -Wait -PassThru
        if ($proc.ExitCode -ne 0) { throw "Elevated stage failed (exit code $($proc.ExitCode)), see logs in $LogDir" }
    }

    Invoke-UserStage
    Write-Log 'Done.'
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Log $_.ScriptStackTrace 'ERROR'
    if ($ElevatedStage) { Read-Host 'Press Enter to close' | Out-Null }   # keep the elevated window open on errors
    exit 1
} finally {
    Stop-Transcript | Out-Null
}

#endregion
