param(
    [string]$OperationId='',
    [string]$ExpectedSid='',
    [string]$CancelOperationId='',
    [long]$DeadlineUtcTicks=0
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Guard.Common.ps1')
. (Join-Path $PSScriptRoot 'Torrent.Common.ps1')
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)

if(-not $OperationId){$OperationId=[guid]::NewGuid().ToString('N')}
if($OperationId -notmatch '^[a-f0-9]{32}$'){throw 'Invalid operation identifier.'}
if($CancelOperationId -and $CancelOperationId -notmatch '^[a-f0-9]{32}$'){throw 'Invalid cancellation operation identifier.'}
if($CancelOperationId -and $CancelOperationId -eq $OperationId){throw 'Emergency and cancellation operation identifiers must differ.'}
if(-not $ExpectedSid){$ExpectedSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
if($ExpectedSid -notmatch '^S-\d-(?:\d+-)+\d+$'){throw 'Invalid expected Windows account identifier.'}
if($DeadlineUtcTicks -le 0){$DeadlineUtcTicks=[DateTime]::UtcNow.AddMinutes(10).Ticks}

$ps=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$self=Join-Path $PSScriptRoot 'Emergency-Off.ps1'
$controller=Join-Path $PSScriptRoot 'Controller.ps1'
$resultPath=Join-Path $script:DataDirectory ($OperationId+'.result.json')

function Get-RemainingMilliseconds {
    $remaining=$DeadlineUtcTicks-[DateTime]::UtcNow.Ticks
    if($remaining -le 0){return 0}
    [int][Math]::Min([Math]::Ceiling($remaining/10000.0),[int]::MaxValue)
}

function Write-IncompleteResult([string]$ReasonCode,[string]$Message) {
    New-Item -ItemType Directory -Path $script:DataDirectory -Force | Out-Null
    $record=[ordered]@{
        OperationId=$OperationId;Action='EmergencyOff';Success=$false;Error=$Message
        ReasonCode=$ReasonCode;Mode='Unknown';RecoveryNeeded=$true
        ReasonDetails=@($Message);RecoveryMessage=$null;Status=$null;FinishedAt=[DateTimeOffset]::UtcNow.ToString('o')
    }
    Write-Json $resultPath $record
}

function Test-ProcessCommandToken([string]$CommandLine,[string]$Name,[string]$Value) {
    $pattern='(?i)(?:^|\s)-'+[regex]::Escape($Name)+'\s+"?'+[regex]::Escape($Value)+'"?(?=\s|$)'
    [regex]::IsMatch($CommandLine,$pattern)
}

function Get-VerifiedController($Progress) {
    try {
        if(-not $Progress -or $Progress.OperationId -ne $CancelOperationId -or
            $Progress.OwnerSid -ne $ExpectedSid -or $Progress.Action -notin @('On','Off','TorrentConfig') -or
            -not $Progress.ControllerPid -or -not $Progress.ControllerStartTimeUtcTicks){return $null}
        $process=Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = '+[int]$Progress.ControllerPid) -ErrorAction Stop
        if(-not $process -or -not $process.CommandLine){return $null}
        $proc=Get-Process -Id ([int]$Progress.ControllerPid) -ErrorAction Stop
        if($proc.StartTime.ToUniversalTime().Ticks -ne [long]$Progress.ControllerStartTimeUtcTicks){return $null}
        $owner=Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction Stop
        if($owner.ReturnValue -ne 0 -or $owner.Sid -ne $ExpectedSid){return $null}
        $fullController=[IO.Path]::GetFullPath($controller)
        if(-not (Test-ProcessCommandToken $process.CommandLine 'File' $fullController) -or
            -not (Test-ProcessCommandToken $process.CommandLine 'OperationId' $CancelOperationId) -or
            -not (Test-ProcessCommandToken $process.CommandLine 'Action' ([string]$Progress.Action)){return $null}
        [pscustomobject]@{Id=$proc.Id;StartTicks=$Progress.ControllerStartTimeUtcTicks;Process=$proc}
    } catch {return $null}
}

function Get-LiveVerifiedController {
    if(-not $CancelOperationId){return $null}
    $progress=Read-Json (Join-Path $script:DataDirectory ($CancelOperationId+'.progress.json'))
    Get-VerifiedController $progress
}

function Invoke-ElevatedSelf {
    $args=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"'+$self+'"'),
        '-OperationId',$OperationId,'-ExpectedSid',$ExpectedSid,'-DeadlineUtcTicks',[string]$DeadlineUtcTicks)
    if($CancelOperationId){$args+=@('-CancelOperationId',$CancelOperationId)}
    $p=Start-Process -FilePath $ps -ArgumentList $args -Verb RunAs -WindowStyle Hidden -Wait -PassThru
    $p.Dispose()
}

function Invoke-Controller {
    $args=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"'+$controller+'"'),
        '-Action','EmergencyOff','-OperationId',$OperationId,'-ExpectedSid',$ExpectedSid,
        '-DeadlineUtcTicks',[string]$DeadlineUtcTicks)
    $p=Start-Process -FilePath $ps -ArgumentList $args -WindowStyle Hidden -PassThru
    try {
        $remaining=Get-RemainingMilliseconds
        if($remaining -le 0 -or -not $p.WaitForExit($remaining)){
            Write-IncompleteResult 'OperationInProgress' 'Аварийное восстановление ещё выполняется; проверьте состояние повторно.'
            return $false
        }
    } finally {$p.Dispose()}
    if(-not [IO.File]::Exists($resultPath)){
        Write-IncompleteResult 'OperationInProgress' 'Контроллер не записал результат аварийного восстановления.'
        return $false
    }
    $result=Read-Json $resultPath
    if($result.OperationId -ne $OperationId -or $result.Action -ne 'EmergencyOff' -or -not $result.Success){
        if(-not $result.ReasonCode){$result.ReasonCode='OperationInProgress';$result.Mode='Unknown';$result.RecoveryNeeded=$true}
        Write-Host ('Аварийное выключение не завершилось. '+$result.Error)
        return $false
    }
    Write-Host 'Happ выключен. Исходная политика брандмауэра восстановлена.'
    if(-not $result.InternetWorking){Write-Host 'Проверочный запрос в интернет не прошёл.'}
    return $true
}

$currentSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$admin=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if(-not $admin.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
    if($DeadlineUtcTicks -le [DateTime]::UtcNow.Ticks){Write-IncompleteResult 'DeadlineExpired' 'Срок операции истёк до подтверждения UAC.';exit 1}
    Invoke-ElevatedSelf
    if([IO.File]::Exists($resultPath)){
        $result=Read-Json $resultPath
        if($result.OperationId -eq $OperationId -and $result.Action -eq 'EmergencyOff' -and $result.Success){exit 0}
        if($result.Error){Write-Host ('Аварийное выключение не завершилось. '+$result.Error)}
    }
    exit 1
}
if($currentSid -ne $ExpectedSid){Write-IncompleteResult 'OwnerMismatch' 'Approve UAC using the same Windows account that runs Happ.';exit 1}
if((Get-RemainingMilliseconds) -le 0){Write-IncompleteResult 'DeadlineExpired' 'Срок операции истёк после подтверждения UAC.';exit 1}

New-Item -ItemType Directory -Path $script:StateDirectory -Force | Out-Null
if($CancelOperationId){
    Write-AtomicText (Join-Path $script:StateDirectory ($CancelOperationId+'.cancel')) (
        (@{OperationId=$CancelOperationId;EmergencyOperationId=$OperationId;OwnerSid=$ExpectedSid;Time=[DateTimeOffset]::UtcNow.ToString('o')} | ConvertTo-Json -Compress))
}

$mutex=[Threading.Mutex]::new($false,$script:OperationMutex)
$locked=$false
$verified=$null
try {
    try{$locked=$mutex.WaitOne(0)}catch [Threading.AbandonedMutexException]{$locked=$true}
    if(-not $locked){
        $verified=Get-LiveVerifiedController
        if($verified){
            try{Assert-QBitClosed}catch{
                Write-IncompleteResult 'QBitRunning' $_.Exception.Message
                exit 1
            }
            $again=Get-LiveVerifiedController
            if(-not $again -or $again.Id -ne $verified.Id -or $again.StartTicks -ne $verified.StartTicks){
                Write-IncompleteResult 'OperationInProgress' 'Идентификатор работающей операции изменился; контроллер не остановлен.'
                exit 1
            }
            try{Stop-Process -Id $again.Id -Force -ErrorAction Stop}catch{
                Write-IncompleteResult 'OperationInProgress' 'Подтверждённый контроллер не удалось завершить; восстановление не запускалось.'
                exit 1
            }
            $stopped=Get-Process -Id $again.Id -ErrorAction SilentlyContinue
            if($stopped){
                try{$stopped.WaitForExit(5000)}catch{}
                $stopped.Refresh()
                if(-not $stopped.HasExited){
                    Write-IncompleteResult 'OperationInProgress' 'Подтверждённый контроллер не завершился; восстановление не запускалось.'
                    exit 1
                }
            }
        }
        $remaining=Get-RemainingMilliseconds
        if($remaining -le 0){Write-IncompleteResult 'OperationInProgress' 'Срок ожидания блокировки истёк; состояние не менялось.';exit 1}
        try{$locked=$mutex.WaitOne($remaining)}catch [Threading.AbandonedMutexException]{$locked=$true}
        if(-not $locked){Write-IncompleteResult 'OperationInProgress' 'Другая операция защиты ещё выполняется; восстановление не подтверждено.';exit 1}
    }
} finally {
    if($locked){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}

if((Get-RemainingMilliseconds) -le 0){Write-IncompleteResult 'DeadlineExpired' 'Срок операции истёк до запуска восстановления.';exit 1}
if(-not (Invoke-Controller)){exit 1}
