# Install bConnect V1 from NuGet on Windows x64 per System.
# Because the version on NuGet is pretty old, we are overwrite it with the latest version from Github.
# Version 1.0 20261204, Nick Heim


# make sure, we are in the script dir
cd $PSScriptRoot

# Initialize batch file
"@echo on" | Out-File -FilePath bConnectV1-Install.cmd -Encoding ascii

Add-Content -Path bConnectV1-Install.cmd -Value ("cd " + $PSScriptRoot) -Encoding Ascii

$CommandString = "powershell.exe Install-Module -Name bConnect"
Add-Content -Path bConnectV1-Install.cmd -Value ($CommandString)

# Add the "InstallerTools" folder create command to the batch file
$InstToolsFldr = $env:PSModulePath -split ";" | Where-Object { $_ -like '*Program*' }

#"C:\Program Files\WindowsPowerShell\Modules\bConnect\21.1.0.0"

$SearchPathArr = Get-ChildItem -Path $InstToolsFldr -Filter "bConnect.psm1" -Recurse -ErrorAction SilentlyContinue -Force

Foreach ($DirEntry in $SearchPathArr)
{
    if($DirEntry.DirectoryName.Contains(‘bConnect’)) {
        $bConnectModulePath = $DirEntry.DirectoryName
    }
}

#$PSScriptRoot = "C:\temp"
# Install bConnect V1.1 latest from Github
$DownloadFile = "bConnectV1.zip"
$UnzipTempFldr = ($PSScriptRoot + "\unzip")
$URL = "https://github.com/baramundisoftware/PS-bConnect/archive/refs/heads/master.zip"
$request = Invoke-WebRequest -Uri "$URL" -OutFile $DownloadFile
Expand-Archive $DownloadFile -DestinationPath $UnzipTempFldr

$CommandString = "powershell.exe Copy-Item -Path '" + ($UnzipTempFldr + "\PS-bConnect-master\bConnect\*") + "' -Destination '" + $bConnectModulePath + "' -Recurse -Force"
Add-Content -Path bConnectV1-Install.cmd -Value ($CommandString)
$CommandString = "powershell.exe Remove-Item -Path " + $UnzipTempFldr + " -Recurse -Force"
Add-Content -Path bConnectV1-Install.cmd -Value ($CommandString)


# Self-elevate the script if required
if (-Not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] 'Administrator')) {
 if ([int](Get-CimInstance -Class Win32_OperatingSystem | Select-Object -ExpandProperty BuildNumber) -ge 6000) {
  $CommandLine = "-File `"" + $MyInvocation.MyCommand.Path + "`" " + $MyInvocation.UnboundArguments
  Start-Process -Wait -FilePath "bConnectV1-Install.cmd" -Verb Runas
 }
}else {
  Start-Process -Wait -FilePath "bConnectV1-Install.cmd"
}
