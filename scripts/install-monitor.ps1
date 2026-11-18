# Installs, updates or removes your own TeamTalk NG Monitor (Windows).
#
#   irm https://<site>/install-monitor.ps1 | iex
#   & ([scriptblock]::Create((irm https://<site>/install-monitor.ps1))) -Uninstall
#
# It downloads the latest Monitor from TeamTalk NG's releases on GitHub,
# checks its SHA-256, installs it in Program Files, runs it as a Windows
# service (so it keeps watching even before anyone signs in), and shows a
# code to type into TeamTalk NG. Windows asks once for administrator
# permission (a service needs it).
#
# For testing: $env:NG_MONITOR_DOWNLOAD (a folder URL with the release files
# instead of GitHub) and $env:NG_MONITOR_RELAY (another main service).
param(
    [switch]$Uninstall,
    [switch]$DeleteData,
    [switch]$NoPair,
    # Set when it started itself again as administrator (in its own window).
    [switch]$Elevated,
    [string]$Download = $env:NG_MONITOR_DOWNLOAD,
    [string]$Relay = $env:NG_MONITOR_RELAY,
    # Where this script lives (to run it again as administrator when it
    # was started with `irm | iex`).
    [string]$ScriptUrl = $(if ($env:NG_MONITOR_SCRIPT) { $env:NG_MONITOR_SCRIPT } else { 'https://raw.githubusercontent.com/mad-gamer26/TeamTalk-NG/main/monitor/install-monitor.ps1' })
)
$ErrorActionPreference = 'Stop'
$Repo = 'mad-gamer26/TeamTalk-NG'
$InstallDir = Join-Path $env:ProgramFiles 'NG Monitor'
$Exe = Join-Path $InstallDir 'ng-monitor.exe'
$DataDir = Join-Path $env:ProgramData 'NG Monitor'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
    # Run again as administrator, in a window that stays open. (An elevated
    # PowerShell doesn't get this one's environment, so the options are
    # passed on as parameters.)
    $self = Join-Path $env:TEMP 'install-ng-monitor.ps1'
    if ($PSCommandPath) {
        Copy-Item $PSCommandPath $self -Force
    } else {
        Invoke-WebRequest $ScriptUrl -OutFile $self -UseBasicParsing
    }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$self`"", '-Elevated')
    if ($Uninstall) { $argList += '-Uninstall' }
    if ($DeleteData) { $argList += '-DeleteData' }
    if ($NoPair) { $argList += '-NoPair' }
    if ($Download) { $argList += @('-Download', "`"$Download`"") }
    if ($Relay) { $argList += @('-Relay', "`"$Relay`"") }
    Write-Host 'Windows will ask for administrator permission to install the Monitor service.'
    Start-Process powershell -Verb RunAs -ArgumentList $argList -Wait
    return
}

if ($Uninstall) {
    if (Test-Path $Exe) { & $Exe service uninstall | Out-Null }
    # Until the service and its program have really gone (their files free).
    for ($i = 0; $i -lt 40; $i++) {
        $busy = (Get-Service -Name 'NGMonitor' -ErrorAction SilentlyContinue) -or (Get-Process -Name 'ng-monitor' -ErrorAction SilentlyContinue)
        if (-not $busy) { break }
        Start-Sleep -Milliseconds 500
    }
    Remove-Item $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
    $path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $parts = $path.Split(';') | Where-Object { $_ -and $_ -ne $InstallDir }
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'Machine')
    if ($DeleteData) {
        Remove-Item $DataDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $DataDir) { Write-Host "The Monitor is removed, but some of its data couldn't be: delete $DataDir yourself." }
        else { Write-Host 'The Monitor and its data are removed.' }
    } else {
        Write-Host "The Monitor is removed. Its data (servers, paired phones, keys) stays in $DataDir."
        Write-Host 'Run again with -Uninstall -DeleteData to remove it too.'
    }
    if ($Elevated) { Read-Host 'Press Enter to close' }
    return
}

$asset = 'ng-monitor-windows-x64.zip'
if ($Download) {
    $url = $Download.TrimEnd('/')
    $tag = '(test build)'
} else {
    $releases = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases?per_page=50" -UseBasicParsing
    $release = $releases | Where-Object { $_.tag_name -like 'monitor-v*' } | Select-Object -First 1
    if (-not $release) { throw "Couldn't find a Monitor release on GitHub." }
    $tag = $release.tag_name
    $url = "https://github.com/$Repo/releases/download/$tag"
}

$tmp = Join-Path $env:TEMP ("ng-monitor-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Write-Host "Downloading the TeamTalk NG Monitor $tag..."
    Invoke-WebRequest "$url/$asset" -OutFile (Join-Path $tmp $asset) -UseBasicParsing
    Invoke-WebRequest "$url/$asset.sha256" -OutFile (Join-Path $tmp "$asset.sha256") -UseBasicParsing
    $want = ((Get-Content (Join-Path $tmp "$asset.sha256") -Raw).Trim() -split '\s+')[0].ToLower()
    $got = (Get-FileHash (Join-Path $tmp $asset) -Algorithm SHA256).Hash.ToLower()
    if ($want -ne $got) { throw "The download is damaged (its checksum doesn't match)." }
    Expand-Archive (Join-Path $tmp $asset) -DestinationPath (Join-Path $tmp 'x') -Force

    # Stop the running service before replacing its program.
    $svc = Get-Service -Name 'NGMonitor' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') {
        Stop-Service 'NGMonitor' -Force
        for ($i = 0; $i -lt 40 -and (Get-Process -Name 'ng-monitor' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
    }
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    Copy-Item (Join-Path $tmp 'x\ng-monitor.exe') $Exe -Force

    # The data folder: only SYSTEM (the service) and administrators.
    New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
    & icacls $DataDir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' | Out-Null

    # `ng-monitor` from an administrator's terminal.
    $path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if (-not ($path.Split(';') -contains $InstallDir)) {
        [Environment]::SetEnvironmentVariable('Path', "$path;$InstallDir", 'Machine')
    }
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# ng-monitor logs to stderr; Windows PowerShell must not treat that as failure.
$ErrorActionPreference = 'Continue'
$status = (& $Exe status) -join "`n"
if ($status -match '(?m)^Monitor ') {
    & $Exe service install | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Host 'Restarting the Monitor service failed.' }
    Write-Host "Updated to $(& $Exe --version)."
    & $Exe status
} else {
    $setup = @('setup')
    if ($Relay) { $setup += @('--relay', $Relay) }
    if ($NoPair) { $setup += '--no-pair' }
    & $Exe @setup
    if ($LASTEXITCODE -ne 0) { Write-Host "Setup didn't finish. Run ``ng-monitor setup`` in an administrator terminal to try again." }
}
Write-Host ''
Write-Host 'Commands (in an administrator terminal): ng-monitor pair (another phone), ng-monitor phones, ng-monitor status.'
if ($Elevated) { Read-Host 'Press Enter to close' }
