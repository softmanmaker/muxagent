param($Script, $Directory, $Hash, [switch]$Manual)

# Only simulate the GUI and process discovery. The worker still runs the
# isolated CLI fixtures, including the shared-status handshake.
$global:desktopOpen = $true
function Get-CimInstance($ClassName, $Filter) {
    if (!$global:desktopOpen) { return }
    if ($Filter -eq 'ParentProcessId=42') {
        return [pscustomobject]@{Name='ChatGPT.exe'; ProcessId=43; CreationDate=2}
    }
    [pscustomobject]@{
        ExecutablePath = Join-Path $Directory 'muxagent.exe'
        CommandLine = 'muxagent  codex-desktop --cli "C:\My App\cli.exe"'
        SessionId = 1
        ProcessId = 42
        CreationDate = 1
    }
}
function Get-Process($Id) {
    if ($Id -eq $PID) { return [pscustomobject]@{SessionId=1} }
    if ($Id -ne 43) { throw 'Unexpected target' }
    $gui = [pscustomobject]@{Id=43}
    $gui | Add-Member ScriptMethod CloseMainWindow {
        if ($Manual) { throw 'Manual mode must only wait' }
        $global:desktopOpen = $false
        return $true
    }
    $gui | Add-Member ScriptMethod WaitForExit {
        if ($Manual -and $args[0] -eq 600000) { $global:desktopOpen = $false }
        return !$global:desktopOpen
    }
    return $gui
}
function Start-Process($FilePath, $ArgumentList, $WorkingDirectory, $WindowStyle, [switch]$PassThru) {
    if ($global:desktopOpen -or $ArgumentList -ne 'codex-desktop --cli "C:\My App\cli.exe"') {
        throw 'Desktop restart mismatch'
    }
    & $FilePath desktop-test
    return [pscustomobject]@{HasExited=$false}
}
& $Script -InstallDir $Directory -Worker -DelaySeconds 1 -WaitForDesktopExit:$Manual -ExpectedSha256 $hash
