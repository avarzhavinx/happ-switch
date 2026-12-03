param(
    [Parameter(Mandatory=$true)][int]$InstallerPid,
    [Parameter(Mandatory=$true)][long]$InstallerStart,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-f0-9]{32}$')][string]$SessionId
)
. (Join-Path $PSScriptRoot 'Guard.Common.ps1')
Assert-Administrator

function Get-Installer {
    $candidate=Get-Process -Id $InstallerPid -ErrorAction SilentlyContinue
    if($candidate -and $candidate.StartTime.ToUniversalTime().Ticks -eq $InstallerStart){return $candidate}
}
function Test-Pending {
    $session=Read-Json $script:SessionFile
    return ($session -and $session.Id -eq $SessionId -and $session.Phase -eq 'Starting')
}

if(-not (Test-Pending) -or -not (Get-Installer)){exit 0}
$ready=Join-Path $script:StateDirectory ($SessionId+'.watchdog.ready')
Write-AtomicText $ready 'Ready'
try {
    # Monotonic time avoids false expiry on a change to the system clock.
    $elapsed=[Diagnostics.Stopwatch]::StartNew()
    while($elapsed.Elapsed.TotalSeconds -lt 600){
        if(-not (Test-Pending)){exit 0}
        if(-not (Get-Installer)){break}
        Start-Sleep -Seconds 1
    }
    if(-not (Test-Pending)){exit 0}
    $installer=Get-Installer
    if($installer){
        Stop-Process -InputObject $installer -Force
        if(-not $installer.WaitForExit(10000)){throw 'Timed-out controller could not be stopped.'}
    }
    $mutex=[Threading.Mutex]::new($false,$script:OperationMutex)
    $locked=$false
    try {
        try{$locked=$mutex.WaitOne(15000)}catch [Threading.AbandonedMutexException]{$locked=$true}
        if(-not $locked){throw 'Recovery could not acquire the protection operation lock.'}
        if(Test-Pending){Restore-SwitchSession -ReconnectPrevious}
    } finally {
        if($locked){$mutex.ReleaseMutex()}
        $mutex.Dispose()
    }
} catch {
    Write-AtomicText (Join-Path $script:StateDirectory ($SessionId+'.watchdog.error')) $_.Exception.Message
    exit 1
} finally {
    [IO.File]::Delete($ready)
}
