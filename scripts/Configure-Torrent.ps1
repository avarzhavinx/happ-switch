param([switch]$DryRun)
. (Join-Path $PSScriptRoot 'Guard.Common.ps1')
. (Join-Path $PSScriptRoot 'Torrent.Common.ps1')
$mutex=[Threading.Mutex]::new($false,$script:OperationMutex)
$locked=$false
try {
    try{$locked=$mutex.WaitOne(0)}catch [Threading.AbandonedMutexException]{$locked=$true}
    if(-not $locked){throw 'Дождитесь завершения операции Happ Switch.'}
    Set-QBitConfiguration -DryRun:$DryRun | ConvertTo-Json -Compress
}finally{
    if($locked){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}
