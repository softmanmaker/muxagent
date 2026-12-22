# Run with Windows PowerShell 5.1 or PowerShell 7. Stage a trusted upgrade.exe
# beside muxagent.exe first. The launcher returns before the daemon stops.
[CmdletBinding()]
param(
    [string] $InstallDir,
    [ValidatePattern('\A[0-9a-fA-F]{64}\z')] [string] $ExpectedSha256,
    [ValidateRange(1, 600)] [int] $DelaySeconds = 15,
    [switch] $WaitForDesktopExit,
    [Parameter(DontShow)] [switch] $Worker
)

$ErrorActionPreference = 'Stop'
if (!$InstallDir) {
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'muxagent.exe') -PathType Leaf) {
        $InstallDir = $PSScriptRoot
    } else {
        $InstallDir = Split-Path -Parent (Get-Command muxagent.exe -CommandType Application).Source
    }
}
$InstallDir = (Get-Item -LiteralPath $InstallDir).FullName
$current = Join-Path $InstallDir 'muxagent.exe'
$staged = Join-Path $InstallDir 'upgrade.exe'
$log = Join-Path $InstallDir 'upgrade.log'

function Test-DownloadMark([string] $Path) {
    return 'Zone.Identifier' -in (Get-Item -LiteralPath $Path -Stream *).Stream
}

function Get-Sha256([string] $Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $stream = [IO.File]::OpenRead($Path)
        try { return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
        finally { $stream.Dispose() }
    } finally { $sha.Dispose() }
}

function Get-VerifiedHash {
    $hash = Get-Sha256 $staged
    if ($ExpectedSha256) {
        if ($hash -ne $ExpectedSha256) { throw 'SHA256 mismatch for upgrade.exe' }
    } elseif ((Test-DownloadMark $staged) -and $hash -ne (Get-Sha256 $current)) {
        throw 'Downloaded upgrade.exe requires -ExpectedSha256 from a trusted source'
    }
    return $hash
}

if (!$Worker) {
    foreach ($path in $current, $staged) {
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing file: $path" }
    }
    # Fail visibly before detaching and pin the file across the delay.
    $hash = Get-VerifiedHash
    # WMI creates the worker outside the caller's process tree and job.
    # No elevation, scheduled task or persistent service is required.
    $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $command = '"{0}" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{1}" -Worker -InstallDir "{2}" -DelaySeconds {3}' -f $shell, $PSCommandPath, $InstallDir, $DelaySeconds
    if ($WaitForDesktopExit) { $command += ' -WaitForDesktopExit' }
    $command += " -ExpectedSha256 $hash"
    $startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
    $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine = $command
        CurrentDirectory = $InstallDir
        ProcessStartupInformation = $startup
    }
    if ($result.ReturnValue -ne 0) { throw "Cannot launch update worker: WMI error $($result.ReturnValue)" }
    Write-Output "Upgrade worker PID $($result.ProcessId), delay $DelaySeconds seconds. Log: $log"
    return
}

function Write-UpgradeLog([string] $Message) {
    $writer.WriteLine("$(Get-Date -Format o) $Message")
}

function Get-MuxProcesses {
    Get-CimInstance Win32_Process -Filter "Name='muxagent.exe'" |
        Where-Object { $_.ExecutablePath -eq $current }
}

function Stop-MuxDesktop {
    $processes = @(Get-MuxProcesses)
    $launchers = @($processes | Where-Object { $_.CommandLine -match $launcherPattern })
    if ($launchers.Count -gt 1) { throw 'Multiple desktop launchers found; close them before upgrading' }
    $savedArgs = $null
    if ($launchers.Count -eq 1) {
        $launcher = $launchers[0]
        $savedArgs = [regex]::Match($launcher.CommandLine, $launcherPattern, 'IgnoreCase').Groups[1].Value
        if ($launcher.SessionId -ne (Get-Process -Id $PID).SessionId) {
            throw 'Desktop belongs to a different Windows session'
        }
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($launcher.ProcessId)" |
            Where-Object { $_.Name -in 'ChatGPT.exe','Codex.exe' -and $_.CreationDate -ge $launcher.CreationDate })
        if ($children.Count -ne 1) { throw 'Cannot identify the managed Codex Desktop window' }
        $gui = Get-Process -Id $children[0].ProcessId
        if ($WaitForDesktopExit) {
            Write-UpgradeLog "Waiting up to 10 minutes for manual Desktop quit (PID $($gui.Id))"
            if (!$gui.WaitForExit(600000)) {
                throw 'Timed out waiting for manual Desktop exit'
            }
        } else {
            Write-UpgradeLog "Requesting normal Desktop exit (PID $($gui.Id))"
            if (!$gui.CloseMainWindow() -or !$gui.WaitForExit(30000)) {
                throw 'Desktop did not exit. Quit it normally before retrying.'
            }
        }
    }
    # The GUI owns the app-server and exec-server wrappers. Do not replace
    # their executable until all wrappers from this installation have exited.
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while (Get-MuxProcesses | Where-Object { $_.CommandLine -match $launcherPattern -or $_.CommandLine -match $bridgePattern }) {
        if ([DateTime]::UtcNow -ge $deadline) { throw 'Desktop bridge still running; upgrade cancelled' }
        Start-Sleep -Milliseconds 300
    }
    return $savedArgs
}

function Start-MuxDesktop {
    if (!$desktopArgs) { return }
    Write-UpgradeLog 'Starting Codex Desktop and waiting for bridge handshake'
    $launcher = Start-Process -FilePath $current -ArgumentList $desktopArgs -WorkingDirectory $InstallDir -WindowStyle Hidden -PassThru
    $deadline = [DateTime]::UtcNow.AddSeconds(120)
    while (!$launcher.HasExited -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 2
        $status = & $current daemon status 2>$null
        if ($LASTEXITCODE -eq 0 -and $status -match '^\s*Codex Desktop: shared\s*$') {
            Write-UpgradeLog 'Codex Desktop: shared'
            return
        }
    }
    throw 'Desktop bridge did not reach shared state'
}

function Stop-MuxDaemon {
    $reply = & $current daemon stop 2>$null
    # stop also returns exit code 0 when the old process times out.
    if ($LASTEXITCODE -ne 0 -or "$reply" -notmatch '^Daemon (stopped|is not running|not responding, cleaned up stale state)$') {
        throw 'Daemon shutdown not confirmed'
    }
}

function Start-MuxDaemon {
    # Same noninteractive startup and health check as the Desktop bridge.
    # Never log its JSON response, which contains a control token.
    $null = & $current daemon ensure 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Daemon startup failed' }
    $status = & $current daemon status 2>$null
    if ($LASTEXITCODE -ne 0 -or $status -notcontains 'Daemon is running') {
        throw 'Daemon health check failed'
    }
}

function Move-UpgradeFile([string] $Source, [string] $Destination) {
    for ($attempt = 0; ; $attempt++) {
        try {
            [IO.File]::Move($Source, $Destination)
            return
        } catch {
            if ($attempt -ge 20 -or ![IO.File]::Exists($Source) -or [IO.File]::Exists($Destination)) { throw }
            Start-Sleep -Milliseconds 250
        }
    }
}

$lock = $null
$writer = $null
$launcherPattern = '^(?:"[^"]+"|\S+)\s+(codex-desktop(?:\s+.*)?)$'
$bridgePattern = '(?:^|\s)(app-server|exec-server)(?:\s|$)'
try {
    $lock = [IO.File]::Open("$log.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    $writer = [IO.StreamWriter]::new($log, $true, [Text.Encoding]::UTF8)
    $writer.AutoFlush = $true
    Write-UpgradeLog "Waiting $DelaySeconds seconds before upgrade"
    Start-Sleep -Seconds $DelaySeconds
    $env:MUXAGENT_DESKTOP_REAL_CLI = $null
    $env:CODEX_CLI_PATH = $null
    $verifiedHash = Get-VerifiedHash
    if (Test-DownloadMark $staged) {
        Unblock-File -LiteralPath $staged -ErrorAction Stop
        if (Test-DownloadMark $staged) { throw 'Cannot remove download mark from upgrade.exe' }
        Write-UpgradeLog 'Removed download mark after SHA256 verification'
    }
    $version = & $staged --version 2>$null
    if ($LASTEXITCODE -ne 0 -or "$version" -notmatch '^muxagent version ') {
        throw 'Invalid upgrade.exe'
    }
    $backup = "$current.$([guid]::NewGuid()).bak"
    $desktopArgs = Stop-MuxDesktop
    Write-UpgradeLog "Stopping daemon for $version. Backup: $backup"
    try { Stop-MuxDaemon } catch {
        $reason = $_.Exception.Message
        Start-MuxDesktop
        throw $reason
    }
    $installed = $false
    $startupAttempted = $false
    $desktopStarted = $false
    try {
        # Rename in place so the original binary remains available for rollback.
        Move-UpgradeFile $current $backup
        Move-UpgradeFile $staged $current
        $installed = $true
        if ((Get-Sha256 $current) -ne $verifiedHash -or (Test-DownloadMark $current)) {
            throw 'Upgrade file changed during installation'
        }
        $startupAttempted = $true
        Start-MuxDaemon
        $desktopStarted = $true
        Start-MuxDesktop
    } catch {
        $failure = $_.Exception.Message
        Write-UpgradeLog "Upgrade failed: $failure. Restoring previous version"
        if ($installed) {
            if ($desktopStarted -and $desktopArgs) { $null = Stop-MuxDesktop }
            if ($startupAttempted) { Stop-MuxDaemon }
            Move-UpgradeFile $current $staged
        }
        if ([IO.File]::Exists($backup)) { Move-UpgradeFile $backup $current }
        Start-MuxDaemon
        Start-MuxDesktop
        throw "Previous daemon restored after: $failure"
    }
    try { [IO.File]::Delete($backup) } catch { Write-UpgradeLog "Backup still in use: $backup" }
    Write-UpgradeLog "Upgrade successful: $version"
} catch {
    if ($writer) { Write-UpgradeLog "ERROR: $($_.Exception.Message)" }
    exit 1
} finally {
    if ($writer) { $writer.Dispose() }
    if ($lock) { $lock.Dispose() }
}
