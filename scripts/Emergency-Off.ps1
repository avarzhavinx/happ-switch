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
$launchPath=Join-Path $script:DataDirectory ($OperationId+'.launch.json')

function Get-RemainingMilliseconds {
    $remaining=$DeadlineUtcTicks-[DateTime]::UtcNow.Ticks
    if($remaining -le 0){return 0}
    [int][Math]::Min([Math]::Ceiling($remaining/10000.0),[int]::MaxValue)
}

function Write-LaunchFailure([string]$ReasonCode,[string]$Message) {
    New-Item -ItemType Directory -Path $script:DataDirectory -Force | Out-Null
    $record=[ordered]@{
        OperationId=$OperationId;Action='EmergencyOff';Success=$false;Error=$Message;Hint=$null
        ReasonCode=$ReasonCode;Mode='Unknown';RecoveryNeeded=$true;ReasonDetails=@($Message)
        RecoveryMessage=$null;Status=$null;InternetWorking=$null;Checks=$null;TorrentSetup=$null
        TorrentWarning=$null;DnsVariant=$null;ConnectionAttempts=@();FinishedAt=[DateTimeOffset]::UtcNow.ToString('o')
    }
    Write-Json $launchPath $record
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
            -not (Test-ProcessCommandToken $process.CommandLine 'Action' ([string]$Progress.Action))){return $null}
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
    try {$p=Start-Process -FilePath $ps -ArgumentList $args -WindowStyle Hidden -PassThru} catch {
        Write-LaunchFailure 'ControllerLaunchFailed' 'Не удалось запустить контроллер аварийного восстановления.'
        Write-Host 'Аварийное выключение не запущено: контроллер недоступен.'
        return $false
    }
    try {
        try {
            $childRecord=[ordered]@{
                OperationId=$OperationId;Action='EmergencyOff';OwnerSid=$ExpectedSid;ControllerPid=[int]$p.Id
                ControllerStartTimeUtcTicks=[long]$p.StartTime.ToUniversalTime().Ticks
            }
            Write-Json (Join-Path $script:DataDirectory ($OperationId+'.child.json')) $childRecord
        }catch{}
        # Once the controller process starts it owns the final result file.
        # The UI applies its own deadline; this wait is the launcher's fallback.
        $p.WaitForExit()
    } finally {$p.Dispose()}
    if(-not [IO.File]::Exists($resultPath)){
        Write-Host 'Контроллер завершился без записи результата аварийного восстановления.'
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
    if($DeadlineUtcTicks -le [DateTime]::UtcNow.Ticks){Write-LaunchFailure 'DeadlineExpired' 'Срок операции истёк до подтверждения UAC.';exit 1}
    try {Invoke-ElevatedSelf} catch {
        Write-LaunchFailure 'ElevationFailed' 'Не удалось подтвердить повышение прав Windows. Если окно UAC было отменено, запустите аварийное выключение повторно.'
        Write-Host 'Аварийное выключение не запущено: подтверждение UAC не выполнено.'
        exit 1
    }
    if([IO.File]::Exists($resultPath)){
        $result=Read-Json $resultPath
        if($result.OperationId -eq $OperationId -and $result.Action -eq 'EmergencyOff' -and $result.Success){exit 0}
        if($result.Error){Write-Host ('Аварийное выключение не завершилось. '+$result.Error)}
    } elseif([IO.File]::Exists($launchPath)) {
        $launch=Read-Json $launchPath
        if($launch.Error){Write-Host ('Аварийное выключение не запущено. '+$launch.Error)}
    }
    exit 1
}
if($currentSid -ne $ExpectedSid){Write-LaunchFailure 'OwnerMismatch' 'Подтвердите UAC под той же учётной записью Windows, из-под которой запущен Happ.';exit 1}
if((Get-RemainingMilliseconds) -le 0){Write-LaunchFailure 'DeadlineExpired' 'Срок операции истёк после подтверждения UAC.';exit 1}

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
                Write-LaunchFailure 'QBitRunning' $_.Exception.Message
                exit 1
            }
            $again=Get-LiveVerifiedController
            if(-not $again -or $again.Id -ne $verified.Id -or $again.StartTicks -ne $verified.StartTicks){
                Write-LaunchFailure 'OperationInProgress' 'Идентификатор работающей операции изменился; контроллер не остановлен.'
                exit 1
            }
            try{Stop-Process -Id $again.Id -Force -ErrorAction Stop}catch{
                Write-LaunchFailure 'OperationInProgress' 'Подтверждённый контроллер не удалось завершить; восстановление не запускалось.'
                exit 1
            }
            $stopped=Get-Process -Id $again.Id -ErrorAction SilentlyContinue
            if($stopped){
                try{$stopped.WaitForExit(5000)}catch{}
                $stopped.Refresh()
                if(-not $stopped.HasExited){
                    Write-LaunchFailure 'OperationInProgress' 'Подтверждённый контроллер не завершился; восстановление не запускалось.'
                    exit 1
                }
            }
        }
        $remaining=Get-RemainingMilliseconds
        if($remaining -le 0){Write-LaunchFailure 'OperationInProgress' 'Срок ожидания блокировки истёк; состояние не менялось.';exit 1}
        try{$locked=$mutex.WaitOne($remaining)}catch [Threading.AbandonedMutexException]{$locked=$true}
        if(-not $locked){Write-LaunchFailure 'OperationInProgress' 'Другая операция защиты ещё выполняется; восстановление не подтверждено.';exit 1}
    }
} finally {
    if($locked){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}

if((Get-RemainingMilliseconds) -le 0){Write-LaunchFailure 'DeadlineExpired' 'Срок операции истёк до запуска восстановления.';exit 1}
if(-not (Invoke-Controller)){exit 1}
