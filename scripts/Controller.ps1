param(
    [ValidateSet('Status','On','Off','EmergencyOff','TorrentConfig')][string]$Action='Status',
    [string]$OperationId='',
    [string]$ExpectedSid='',
    [long]$DeadlineUtcTicks=0
)
. (Join-Path $PSScriptRoot 'Guard.Common.ps1')
. (Join-Path $PSScriptRoot 'Torrent.Common.ps1')
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)

function Set-Progress([string]$Message) {
    try{
        Write-Json (Join-Path $script:DataDirectory ($OperationId+'.progress.json')) @{
            OperationId=$OperationId;Action=$Action;SessionId=$result.SessionId;OwnerSid=$ExpectedSid;ControllerPid=$PID
            ControllerStartTimeUtcTicks=$script:ControllerStartTimeUtcTicks
            Time=[DateTimeOffset]::UtcNow.ToString('o');DeadlineUtcTicks=$DeadlineUtcTicks;Message=$Message
        }
    }catch{}
}

function Test-CancelRequested {
    [IO.File]::Exists((Join-Path $script:StateDirectory ($OperationId+'.cancel')))
}

function Get-RemainingDeadlineMilliseconds {
    if($DeadlineUtcTicks -le 0){return 120000}
    $remaining=$DeadlineUtcTicks-[DateTime]::UtcNow.Ticks
    if($remaining -le 0){return 0}
    [int][Math]::Min([Math]::Ceiling($remaining/10000.0),[int]::MaxValue)
}

function Set-SessionStopping {
    $session=Read-Json $script:SessionFile
    if($session -and $session.Phase -ne 'Off'){
        if($session.OwnerSid -and $session.OwnerSid -ne $ExpectedSid){
            throw 'Open Happ Switch with the Windows account that enabled protection before restoring it.'
        }
        $session.Phase='Stopping'
        $session | Add-Member -NotePropertyName ShutdownOperationId -NotePropertyValue $OperationId -Force
        $session | Add-Member -NotePropertyName ShutdownAction -NotePropertyValue $Action -Force
        Write-Json $script:SessionFile $session
    }
}

function Start-RollbackWatchdog {
    $path=Join-Path $PSScriptRoot 'Rollback-Watchdog.ps1'
    $ps=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $start=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    $ready=Join-Path $script:StateDirectory ($OperationId+'.watchdog.ready')
    $watchdog=Start-Process -FilePath $ps -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass',
        '-File',('"'+$path+'"'),'-InstallerPid',$PID,'-InstallerStart',$start,'-SessionId',$OperationId) -WindowStyle Hidden -PassThru
    try {
        for($attempt=0;$attempt -lt 40;$attempt++){
            if($watchdog.HasExited){break}
            if([IO.File]::Exists($ready)){return}
            Start-Sleep -Milliseconds 250
        }
        throw 'The independent rollback watchdog did not start.'
    } finally {$watchdog.Dispose()}
}

$mutex=[Threading.Mutex]::new($false,$script:OperationMutex)
$script:ControllerStartTimeUtcTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
$locked=$false
$started=$false
$result=$null
$resultFile=$null
$script:StatusSampleWritten=$false
try {
    if($Action -ne 'Status'){
        if($OperationId -notmatch '^[a-f0-9]{32}$'){throw 'Invalid operation identifier.'}
        $resultFile=Join-Path $script:DataDirectory ($OperationId+'.result.json')
        if($DeadlineUtcTicks -le 0){$DeadlineUtcTicks=[DateTime]::UtcNow.AddMinutes(2).Ticks}
        $result=[ordered]@{OperationId=$OperationId;Action=$Action;SessionId='';Success=$false;Error=$null;Hint=$null;ReasonCode=$null;Mode=$null;RecoveryNeeded=$false;ReasonDetails=@();RecoveryMessage=$null;Status=$null;InternetWorking=$null;Checks=$null;TorrentSetup=$null;TorrentWarning=$null;DnsVariant=$null;ConnectionAttempts=[Collections.Generic.List[object]]::new()}
        Assert-Administrator
        if([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne $ExpectedSid){
            throw 'Approve UAC using the same Windows account that runs Happ.'
        }
    }
    if($Action -eq 'Status'){
        try{$locked=$mutex.WaitOne(0)}catch [Threading.AbandonedMutexException]{$locked=$true}
    } else {
        $remaining=Get-RemainingDeadlineMilliseconds
        if($remaining -le 0){throw 'The operation deadline expired before the controller acquired the lock.'}
        try{$locked=$mutex.WaitOne($remaining)}catch [Threading.AbandonedMutexException]{$locked=$true}
    }
    if(-not $locked){
        if($Action -eq 'Status'){
            [pscustomobject]@{
                Mode='Unknown';ReasonCode='OperationInProgress';Reason='Другая операция защиты ещё выполняется.'
                ReasonDetails=@('The protection operation mutex is held.');RecoveryNeeded=$true
                Time=[DateTimeOffset]::UtcNow.ToString('o')
            } | ConvertTo-Json -Compress
            return
        }
        $result.ReasonCode='OperationInProgress';$result.Mode='Unknown';$result.RecoveryNeeded=$true
        throw 'Другая операция защиты ещё выполняется; аварийное восстановление не подтверждено.'
    }
    if($Action -eq 'Status'){
        if($DeadlineUtcTicks -gt 0){
            $status=Wait-LiveStatus -DeadlineUtcTicks $DeadlineUtcTicks -OnSample {
                param($Sample)
                [Console]::WriteLine(($Sample | ConvertTo-Json -Compress -Depth 6))
                $script:StatusSampleWritten=$true
            }
            if(-not $script:StatusSampleWritten){$status | ConvertTo-Json -Compress -Depth 6}
        }else{
            Wait-LiveStatus | ConvertTo-Json -Compress -Depth 6
        }
        return
    }

    New-Item -ItemType Directory -Path $script:StateDirectory -Force | Out-Null
    $result.SessionId=if($Action -eq 'On'){$OperationId}else{[string](Read-Json $script:SessionFile).Id}
    Set-Progress 'Операция получила блокировку защиты…'
    if(Test-CancelRequested){
        $failure=[InvalidOperationException]::new('The operation was cancelled by an emergency recovery request.')
        $failure.Data['EmergencyCancellation']=$true
        throw $failure
    }
    if($Action -eq 'Off'){
        Assert-QBitClosed
        Set-Progress 'Останавливаю Happ и возвращаю исходные настройки…'
        Restore-SwitchSession -BeforeRestore {Set-SessionStopping}
        $result.Status=Wait-LiveStatus
        if($result.Status.Mode -ne 'Off'){throw ('Happ или защита ещё активны. '+$result.Status.Reason)}
        $result.InternetWorking=(Invoke-IPProbe).Valid
    } elseif($Action -eq 'EmergencyOff'){
        Assert-QBitClosed
        Set-Progress 'Восстанавливаю исходные настройки после аварийного запроса…'
        Restore-SwitchSession -BeforeRestore {Set-SessionStopping}
        $result.Status=Wait-LiveStatus
        if($result.Status.Mode -ne 'Off'){throw ('Happ или защита ещё активны. '+$result.Status.Reason)}
        $result.InternetWorking=(Invoke-IPProbe).Valid
    } elseif($Action -eq 'TorrentConfig'){
        $result.TorrentSetup=Set-QBitConfiguration
        $result.Status=Wait-LiveStatus
    } else {
        $live=Wait-LiveStatus
        if($live.Mode -eq 'On'){
            $result.Status=$live
            $result.InternetWorking=$true
        } else {
            if($live.RecoveryNeeded){throw 'Сначала нажмите «Выключить», чтобы восстановить прерванный сеанс.'}
            Assert-QBitClosed
            Assert-GuardDnsPolicy
            $guardSettings=Get-GuardSettings
            $preferredVariant=Get-LastSuccessfulHappDnsVariant
            if(-not (Test-Path -LiteralPath $script:HappExe)){throw 'Happ is not installed at the expected path.'}
            $bootstrap=@('resolveServerEnable','resolveServerDnsIp','resolveServerDnsDomain' | ForEach-Object {Get-HappSetting $_})
            $selection=@(Get-HappSelection)
            if(-not @($selection | Where-Object {$_.Name -in @('lastServerGuid','lastServerName') -and $_.Value}).Count){
                throw 'Сначала выберите сервер в Happ и подключитесь к нему.'
            }
            $session=[pscustomobject]@{
                Schema=2;Id=$OperationId;OwnerSid=$ExpectedSid;ControllerPid=$PID;Phase='Starting'
                ShutdownOperationId=$null;ShutdownAction=$null
                DnsOriginal=(Get-HappSetting 'localDns');BootstrapOriginal=$bootstrap;DnsVariant=$null
                Selection=$selection;PreviousExit=$null;GuardSettings=$guardSettings;HappRestartAttempts=0
            }
            if(Test-TunnelRoute){
                Set-Progress 'Проверяю текущее подключение Happ…'
                $baseline=[ordered]@{Variant='Original';Stages=[ordered]@{};Outcome='Starting';Error=$null}
                $result.ConnectionAttempts.Add($baseline)
                try {
                    $session.PreviousExit=Wait-HappConnection $session $baseline.Stages 'Original'
                    $baseline.Outcome='Accepted'
                } catch {
                    $baseline.Outcome='Failed'
                    $baseline.Error=$_.Exception.Message
                    throw
                }
            }
            Write-Json $script:SessionFile $session
            $started=$true
            Start-RollbackWatchdog
            $connected=Enable-HappGuardWithFallback $session $result.ConnectionAttempts {
                param($CandidateSession,$Diagnostics,$BootstrapDoH)
                Assert-QBitClosed
                Set-Progress 'Проверяю правила брандмауэра, DNS и блокировку при обрыве…'
                & (Join-Path $PSScriptRoot 'Enable-VPN-Guard.ps1') -Session $CandidateSession -Diagnostics $Diagnostics -BootstrapDoH $BootstrapDoH
            } {
                param($Variant)
                Set-Progress "Подключаю выбранный сервер Happ. Вариант DNS: $Variant…"
            } -PreferredVariant $preferredVariant
            $result.Checks=$connected.Checks
            $result.DnsVariant=$connected.Variant
            $session.DnsVariant=$connected.Variant
            if(-not ($result.Checks.IPv4Block -and $result.Checks.FreshDns)){throw 'The controlled outage and DNS tests did not complete.'}
            $result.Status=Wait-LiveStatus -PendingSessionId $OperationId
            if($result.Status.Mode -ne 'On'){
                Throw-GuardFinding (New-GuardFinding $result.Status.ReasonCode $result.Status.Reason $result.Status.ReasonDetails) 'Проверьте подробности в журнале перед новой попыткой.'
            }
            $session.Phase='On'
            Write-Json $script:SessionFile $session
            $started=$false
            $result.Status.Phase='On'
            $result.Status.DnsVariant=$connected.Variant
            $result.InternetWorking=$true
            try{
                if((Get-QBitExe) -or [IO.File]::Exists($script:QBitIni)){
                    $result.TorrentSetup=Set-QBitConfiguration
                    $result.Status.Torrent=Get-QBitStatus $true (Read-Json $script:StateFile).Exceptions
                }
            }catch{$result.TorrentWarning=$_.Exception.Message}
        }
    }
    $result.Success=$true
} catch {
    if($Action -eq 'Status'){
        if($script:StatusSampleWritten){exit 1}
        [pscustomobject]@{
            Mode='Unknown';ReasonCode='StatusUnavailable';Reason='Не удалось подтвердить состояние защиты.'
            ReasonDetails=@($_.Exception.Message);Time=[DateTimeOffset]::UtcNow.ToString('o')
        } | ConvertTo-Json -Compress
        exit 1
    }
    if(-not $result){throw}
    $failure=$_.Exception
    $result.Error=$failure.Message
    if($Action -eq 'EmergencyOff'){
        $result.Mode='Unknown';$result.RecoveryNeeded=$true
        if(-not $result.ReasonCode){$result.ReasonCode='EmergencyOffFailed'}
    }
    if($failure.Data['EmergencyCancellation']){
        $result.ReasonCode='OperationCancelled';$result.Mode='Unknown';$result.RecoveryNeeded=$true
    }
    if($Action -eq 'On'){
        $finding=$failure.Data['GuardFinding']
        if($finding){
            $result.Error=$finding.Reason
            $result.ReasonDetails=@($finding.Details)
            $result.Hint=$failure.Data['GuardHint']
        }elseif($failure.Data['HappConnectivity']){
            $result.Error='Happ не подтвердил подключение или DNS при активной защите.'
            $result.Hint='Проверьте выбранный сервер и режим TUN в Happ. Повторите включение вручную, когда соединение стабильно.'
            $result.ReasonDetails=@($failure.Message)
        }else{
            if($failure.Message -notmatch '[А-Яа-яЁё]'){
                $result.Error='Не удалось включить защиту Happ Guard.'
                $result.ReasonDetails=@($failure.Message)
            }
            $result.Hint='Откройте «Журнал», устраните причину и повторите включение вручную.'
        }
    }
    if($started){
        try{
            $reconnectNeeded=$session.PreviousExit -and -not (Test-HappRestartAvailable $session)
            Restore-SwitchSession -ReconnectPrevious
            $result.RecoveryMessage=if($reconnectNeeded){
                'Исходные настройки восстановлены. Подключитесь к прежнему серверу вручную.'
            }else{'Исходные настройки восстановлены.'}
            $result.Status=Get-LiveStatus
            $result.InternetWorking=(Invoke-IPProbe).Valid -or (Invoke-IPProbe -AlternateIPv4).Valid
        }catch{
            $result.RecoveryMessage='Восстановление не подтверждено. Откройте «Журнал» и нажмите «Выключить».'
            $result.ReasonDetails+=@($_.Exception.Message)
        }
    }
} finally {
    try{
        if($result -and [IO.Directory]::Exists($script:DataDirectory)){
            $result.FinishedAt=[DateTimeOffset]::UtcNow.ToString('o')
            Write-Json $resultFile $result
        }
    } finally {
        if($locked){$mutex.ReleaseMutex()}
        $mutex.Dispose()
    }
}
if($result -and -not $result.Success){exit 1}
