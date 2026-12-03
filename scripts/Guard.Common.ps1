$ErrorActionPreference='Stop'
$script:GuardGroup='Happ VPN Guard - Codex 2026-11-12'
$script:GuardPrefix='CodexHappGuard-'
$script:OperationMutex='Global\HappSwitch.Operation'
$script:HappExe='C:\Program Files\FlyFrogLLC\Happ\Happ.exe'
$script:XrayExe=Join-Path (Split-Path $script:HappExe) 'core\xray.exe'
$script:SingBoxExe=Join-Path (Split-Path $script:HappExe) 'tun\sing-box.exe'
$script:PreferencesKey='HKCU:\Software\Happ\OrganizationDefaults\Preferences'
$script:AdvancedKey=Join-Path $script:PreferencesKey 'AdvancedSettings'
$script:HappSelectionNames=@('lastSubscription','lastServer','lastServerGuid','lastServerName','lastServerHost','lastServerPort')
$script:DataDirectory=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\data'))
$script:StateDirectory=Join-Path $script:DataDirectory 'guard'
$script:StateFile=Join-Path $script:StateDirectory 'state.json'
$script:SessionFile=Join-Path $script:DataDirectory 'session.json'
$script:GuardSettingsFile=Join-Path $script:DataDirectory 'guard-settings.json'
$script:TunnelAlias='happ-tun'
$script:TailscaleAlias='Tailscale'
$script:TailscaleIPv4='100.64.0.0/10'

function Assert-Administrator {
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    if(-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Windows administrator approval is required.'
    }
}

function Read-Json([string]$Path) {
    if([IO.File]::Exists($Path)){
        $stream=[IO.File]::Open($Path,'Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $reader=[IO.StreamReader]::new($stream,[Text.Encoding]::UTF8,$true)
        try{return $reader.ReadToEnd() | ConvertFrom-Json}finally{$reader.Dispose()}
    }
    return $null
}

function Write-AtomicText([string]$Path,[string]$Text) {
    $temp=Join-Path (Split-Path $Path) ('.happ-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try {
        $contents=[Text.UTF8Encoding]::new($false).GetBytes($Text)
        $stream=[IO.File]::Open($temp,'CreateNew','Write','None')
        try{$stream.Write($contents,0,$contents.Length);$stream.Flush($true)}finally{$stream.Dispose()}
        if([IO.File]::Exists($Path)){[IO.File]::Replace($temp,$Path,[NullString]::Value)}
        else{[IO.File]::Move($temp,$Path)}
    } finally {if([IO.File]::Exists($temp)){[IO.File]::Delete($temp)}}
}

function Write-Json([string]$Path,$Value) {
    Write-AtomicText $Path ($Value | ConvertTo-Json -Depth 12)
}

function Get-HappPreference([string]$Path,[string]$Name) {
    $key=Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    $exists=$key -and $key.GetValueNames() -contains $Name
    [pscustomobject]@{Name=$Name;Exists=[bool]$exists;Kind=$(if($exists){[string]$key.GetValueKind($Name)});Value=$(if($exists){$key.GetValue($Name)})}
}

function Get-HappSetting([string]$Name) {
    Get-HappPreference $script:AdvancedKey $Name
}

function Set-HappPreference([string]$Path,$Setting) {
    if($Setting.Exists) {
        if(-not (Test-Path -LiteralPath $Path)){New-Item -Path $Path -Force | Out-Null}
        New-ItemProperty -LiteralPath $Path -Name $Setting.Name -PropertyType $Setting.Kind -Value $Setting.Value -Force | Out-Null
    } elseif((Get-HappPreference $Path $Setting.Name).Exists) {
        Remove-ItemProperty -LiteralPath $Path -Name $Setting.Name
    }
    $actual=Get-HappPreference $Path $Setting.Name
    if($actual.Exists -ne $Setting.Exists -or ($actual.Exists -and
        ($actual.Kind -ne $Setting.Kind -or [string]$actual.Value -cne [string]$Setting.Value))){
        throw 'An original Happ preference could not be restored.'
    }
}

function Restore-HappSetting($Setting) {
    if($Setting.Name -notin @('localDns','resolveServerEnable','resolveServerDnsIp','resolveServerDnsDomain')){
        throw 'Invalid Happ preference in recovery data.'
    }
    Set-HappPreference $script:AdvancedKey $Setting
}

function Get-HappSelection {
    foreach($name in $script:HappSelectionNames){Get-HappPreference $script:PreferencesKey $name}
}

function Test-HappSelection($Selection) {
    $guid=$Selection | Where-Object Name -eq 'lastServerGuid'
    # A stable GUID survives a subscription reorder. Older profiles use the saved indices and name.
    $identity=if($guid.Value){$guid}else{$Selection}
    foreach($setting in $identity){
        $actual=Get-HappPreference $script:PreferencesKey $setting.Name
        if($actual.Exists -ne $setting.Exists -or [string]$actual.Value -cne [string]$setting.Value){return $false}
    }
    return $true
}

function Restore-HappSelection($Selection) {
    try {
        foreach($setting in $Selection){
            if($setting.Name -notin $script:HappSelectionNames){throw 'Invalid selection property.'}
            Set-HappPreference $script:PreferencesKey $setting
        }
    } catch {throw 'Could not restore the saved Happ selection.'}
}

function Get-HappProcesses {
    @(Get-CimInstance Win32_Process -Filter "Name='Happ.exe' OR Name='xray.exe' OR Name='sing-box.exe'" |
        Where-Object {$_.ExecutablePath -in @($script:HappExe,$script:XrayExe,$script:SingBoxExe)})
}

function Get-TunnelAdapter {
    Get-NetAdapter -IncludeHidden | Where-Object {$_.Name -eq $script:TunnelAlias -and [string]$_.Status -eq 'Up'}
}

function Test-TunnelRoute($Adapter) {
    if(-not $PSBoundParameters.ContainsKey('Adapter')){
        $tun=@(Get-TunnelAdapter)
        if($tun.Count -eq 1){$Adapter=$tun[0]}
    }
    return ($Adapter -and @(Get-NetRoute -AddressFamily IPv4 | Where-Object {
        $_.InterfaceAlias -eq $script:TunnelAlias -and $_.InterfaceIndex -eq $Adapter.ifIndex -and
            $_.DestinationPrefix -eq '0.0.0.0/0'
    }).Count -gt 0)
}

function Get-HappDnsMode {
    try{
        $settings=Read-Json (Join-Path $env:LOCALAPPDATA 'Happ\config.json')
        if($settings.route.final -ne 'proxy' -or -not @($settings.route.rules | Where-Object action -eq 'hijack-dns').Count -or
            -not $settings.dns.servers){return 'Unknown'}
        if(-not @($settings.dns.servers | Where-Object detour -ne 'proxy').Count){return 'Proxy'}
        return 'Hijacked'
    } catch {return 'Unknown'}
}

function New-GuardFinding([string]$Code,[string]$Reason,[string[]]$Details=@()) {
    [pscustomobject]@{Code=$Code;Reason=$Reason;Details=$Details}
}

function Get-ForeignDnsFinding {
    try{$policy=@(Get-DnsClientNrptPolicy -Effective -ErrorAction Stop)}catch{
        return (New-GuardFinding 'NrptUnavailable' 'Не удалось прочитать действующие правила DNS Windows (NRPT).' @($_.Exception.Message))
    }
    $namespaces=@()
    $magicDns=@()
    foreach($entry in $policy){
        $servers=@($entry.NameServers)
        if($entry.DirectAccessEnabled -eq $true){$servers+=@($entry.DirectAccessDnsServers)}
        $servers=@($servers -split '[;,\s]+' | Where-Object {$_})
        if(-not $servers.Count){continue}
        $description=('{0} → {1}' -f ($entry.Namespace -join ', '),($servers -join ', '))
        $namespaces+=$description
        foreach($server in $servers){
            $address=$null
            if([Net.IPAddress]::TryParse($server,[ref]$address) -and [string]$address -in @('100.100.100.100','fd7a:115c:a1e0::53')){
                $magicDns+=$description
                break
            }
        }
    }
    if($magicDns.Count){
        return (New-GuardFinding 'MagicDns' 'Tailscale MagicDNS перехватывает DNS. Выполните tailscale set --accept-dns=false и повторите проверку.' $magicDns)
    }
    if($namespaces.Count){
        return (New-GuardFinding 'ForeignNrpt' 'Сторонняя политика NRPT перенаправляет DNS. Отключите управление DNS в другом VPN или обратитесь к администратору.' $namespaces)
    }
}

function Wait-GuardCheck([scriptblock]$Check,[scriptblock]$Ready,[int]$Attempts=3,[int]$DelaySeconds=2) {
    for($attempt=1;$attempt -le $Attempts;$attempt++){
        if($attempt -gt 1){Start-Sleep -Seconds $DelaySeconds}
        $sample=& $Check $attempt
        if(& $Ready $sample){return $sample}
    }
    if($null -ne $sample){return $sample}
}

function Assert-GuardDnsPolicy {
    $finding=Wait-GuardCheck {Get-ForeignDnsFinding} {param($sample) -not $sample}
    if($finding){Throw-GuardFinding $finding 'После исправления DNS нажмите «Проверить» и повторите включение вручную.'}
}

function Throw-GuardFinding($Finding,[string]$Hint) {
    $failure=[InvalidOperationException]::new($Finding.Reason)
    $failure.Data['GuardFinding']=$Finding
    $failure.Data['GuardHint']=$Hint
    throw $failure
}

function Format-GuardFinding($Finding) {
    (@($Finding.Reason)+@($Finding.Details) | Where-Object {$_}) -join ' '
}

function Disconnect-HappTunnel {
    $processes=@(Get-HappProcesses)
    if(@($processes | Where-Object ExecutablePath -eq $script:HappExe).Count -and (
        (Test-TunnelRoute) -or @($processes | Where-Object ExecutablePath -ne $script:HappExe).Count)){
        Start-Process -FilePath $script:HappExe -ArgumentList 'happ://disconnect' -WindowStyle Hidden | Out-Null
    }
    for($i=0;$i -lt 24;$i++){
        if(-not (Test-TunnelRoute) -and -not @(Get-TunnelAdapter).Count -and
            -not @(Get-HappProcesses | Where-Object ExecutablePath -ne $script:HappExe).Count){return}
        Start-Sleep -Milliseconds 250
    }
    throw 'Happ did not release its TUN adapter.'
}

function Stop-HappGui {
    $gui=@(Get-HappProcesses | Where-Object ExecutablePath -eq $script:HappExe)
    foreach($process in $gui){
        $running=Get-Process -Id $process.ProcessId -ErrorAction SilentlyContinue
        if($running){
            try{
                Stop-Process -InputObject $running -Force
                if(-not $running.WaitForExit(5000)){throw 'Happ GUI did not exit.'}
            }finally{$running.Dispose()}
        }
    }
}

function Stop-Happ {
    if(@(Get-HappProcesses | Where-Object ExecutablePath -eq $script:HappExe).Count){
        try{Disconnect-HappTunnel}catch{}
        Stop-HappGui
    }
    $service=Get-Service HappService -ErrorAction SilentlyContinue
    if($service -and $service.Status -ne 'Stopped'){
        Stop-Service HappService -NoWait -ErrorAction Stop
        $service.WaitForStatus([ServiceProcess.ServiceControllerStatus]::Stopped,[TimeSpan]::FromSeconds(15))
    }
    foreach($core in @(Get-HappProcesses)){
        Stop-Process -Id $core.ProcessId -Force -ErrorAction SilentlyContinue
    }
    # The TUN routes disappear when Happ releases the adapter.
    for($i=0;$i -lt 20;$i++){
        if(-not (Test-TunnelRoute) -and -not @(Get-HappProcesses).Count){return}
        Start-Sleep -Milliseconds 250
    }
    throw 'Happ or its TUN route did not stop.'
}

function Get-HappTunnelHealth {
    $cores=@(Get-HappProcesses)
    $tun=@(Get-TunnelAdapter)
    $adapter=if($tun.Count -eq 1){$tun[0]}
    [pscustomobject]@{
        AdapterUp=($tun.Count -eq 1)
        DefaultRoute=(Test-TunnelRoute $adapter)
        InterfaceIndex=$adapter.ifIndex
        InterfaceGuid=[string]$adapter.InterfaceGuid
        ProcessCount=$cores.Count
        Xray=@($cores | Where-Object ExecutablePath -eq $script:XrayExe).Count
        SingBox=@($cores | Where-Object ExecutablePath -eq $script:SingBoxExe).Count
        ConfigDns=(Get-HappDnsMode)
    }
}

function Throw-HappConnectivity([string]$Message) {
    $failure=[InvalidOperationException]::new($Message)
    $failure.Data['HappConnectivity']=$true
    throw $failure
}

function Test-HappRestartAvailable($Session) {
    return ([int]$Session.HappRestartAttempts -lt 2)
}

function Use-HappRestartAttempt($Session) {
    if(-not (Test-HappRestartAvailable $Session)){
        Throw-GuardFinding (New-GuardFinding 'RestartLimit' 'Достигнут лимит переподключений Happ.') 'Проверьте выбранный сервер в Happ перед новой попыткой.'
    }
    if(-not $Session.PSObject.Properties['HappRestartAttempts']){
        $Session | Add-Member -NotePropertyName HappRestartAttempts -NotePropertyValue 0
    }
    $Session.HappRestartAttempts++
    # Persist before a restart so the rollback watchdog shares the same budget.
    Write-Json $script:SessionFile $Session
}

function Wait-HappConnection($Session,$Diagnostics,[string]$Stage,[switch]$Connect,[int]$TimeoutSeconds=55,[scriptblock]$BeforeProbe) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $probes=0
    $requests=0
    $snapshot=$null
    $probe=$null
    try {
        do {
            $snapshot=Get-HappTunnelHealth
            $selectionMatches=Test-HappSelection $Session.Selection
            if(-not $selectionMatches){
                Throw-GuardFinding (New-GuardFinding 'ServerChanged' 'В Happ изменился выбранный сервер.') 'Выберите нужный сервер в Happ и повторите включение вручную.'
            }
            if($snapshot.AdapterUp -and $snapshot.DefaultRoute -and $snapshot.Xray -eq 1 -and $snapshot.SingBox -eq 1){
                if($BeforeProbe){& $BeforeProbe $snapshot}
                $probes++
                $probe=Invoke-IPProbe -AlternateIPv4:($probes % 2 -eq 0)
                if($probe.Valid){
                    if($Session.PreviousExit -and $probe.Address -ne $Session.PreviousExit){
                        Throw-GuardFinding (New-GuardFinding 'ExitChanged' 'После подключения Happ сменился выходной IP.') 'Проверьте выбранный сервер в Happ и повторите включение вручную.'
                    }
                    if(-not (Test-HappSelection $Session.Selection)){
                        $selectionMatches=$false
                        Throw-GuardFinding (New-GuardFinding 'ServerChanged' 'В Happ изменился выбранный сервер.') 'Выберите нужный сервер в Happ и повторите включение вручную.'
                    }
                    return $probe.Address
                }
            } elseif($Connect -and $requests -eq 0 -and -not $snapshot.DefaultRoute){
                $requests++
                Start-Process -FilePath $script:HappExe -ArgumentList 'happ://connect' -WindowStyle Hidden | Out-Null
            }
            Start-Sleep -Seconds 2
        } while($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds)
        Throw-HappConnectivity "Happ did not establish a working TUN connection ($Stage)."
    } finally {
        $Diagnostics[$Stage]=[ordered]@{
            Seconds=[math]::Round($clock.Elapsed.TotalSeconds,1); Tunnel=$snapshot; SelectionMatches=$selectionMatches
            ConnectRequests=$requests; ProbeCount=$probes; LastCurlExit=$probe.ExitCode
            HttpsOk=[bool]$probe.Valid; ExitMatches=($probe.Valid -and (-not $Session.PreviousExit -or $probe.Address -eq $Session.PreviousExit))
        }
        if($snapshot.Xray -eq 1 -and $probes -and -not $probe.Valid){
            try{
                $socksProbe=Invoke-IPProbe -ViaHappSocks
                $Diagnostics[$Stage].SocksCurlExit=$socksProbe.ExitCode
                $Diagnostics[$Stage].SocksHttpsOk=$socksProbe.Valid
            }catch{}
        }
    }
}

function Start-HappGui($Selection) {
    Restore-HappSelection $Selection
    Start-Service HappService
    $gui=Start-Process -FilePath $script:HappExe -WindowStyle Hidden -PassThru
    try{[void]$gui.WaitForInputIdle(7000)}catch{}finally{$gui.Dispose()}
    Start-Sleep -Seconds 2
}

function Open-HappForSelection($Selection) {
    $gui=@(Get-HappProcesses | Where-Object ExecutablePath -eq $script:HappExe)
    if($gui.Count -eq 1 -and (Test-HappSelection $Selection)){return $true}
    Stop-HappGui
    Start-HappGui $Selection
    return $false
}

function Set-HappDnsVariant($Session,$Variant) {
    Restore-HappSetting ([pscustomobject]@{Name='localDns';Exists=$true;Kind='DWord';Value=[int]$Variant.LocalDns})
    foreach($setting in $Session.BootstrapOriginal){Restore-HappSetting $setting}
    if($Variant.Bootstrap){
        Restore-HappSetting ([pscustomobject]@{Name='resolveServerDnsIp';Exists=$true;Kind='String';Value='1.1.1.1'})
        Restore-HappSetting ([pscustomobject]@{Name='resolveServerDnsDomain';Exists=$true;Kind='String';Value='https://1.1.1.1/dns-query'})
    }
    Restore-HappSetting ([pscustomobject]@{Name='resolveServerEnable';Exists=$true;Kind='DWord';Value=[int]$Variant.Bootstrap})
}

function Get-LastSuccessfulHappDnsVariant {
    foreach($file in (Get-ChildItem -LiteralPath $script:DataDirectory -File -Filter '*.result.json' | Sort-Object LastWriteTimeUtc -Descending)){
        try{$result=Read-Json $file.FullName}catch{continue}
        if($result.Action -eq 'On' -and $result.Success -eq $true -and $result.Status.Mode -eq 'On' -and
            $result.DnsVariant -in @('TunneledDns','TunneledDnsWithBootstrapDoH','FirewallDns','FirewallDnsWithBootstrapDoH')){
            return [string]$result.DnsVariant
        }
    }
}

function Enable-HappGuardWithFallback($Session,$Attempts,[scriptblock]$InstallGuard,[scriptblock]$Progress,[string]$PreferredVariant) {
    $variants=@(
        @{Name='TunneledDns';LocalDns=$true;Bootstrap=$false;DnsMode='Proxy'},
        @{Name='TunneledDnsWithBootstrapDoH';LocalDns=$true;Bootstrap=$true;DnsMode='Proxy'},
        @{Name='FirewallDns';LocalDns=$false;Bootstrap=$false;DnsMode='Hijacked'},
        @{Name='FirewallDnsWithBootstrapDoH';LocalDns=$false;Bootstrap=$true;DnsMode='Hijacked'}
    )
    $first=$variants | Where-Object Name -eq $PreferredVariant
    if(-not $first){$first=$variants[1]}
    $alternate=$variants | Where-Object {
        $_.Bootstrap -and $(if($first.Bootstrap){$_.LocalDns -ne $first.LocalDns}else{$_.LocalDns -eq $first.LocalDns})
    }
    $canReuse={
        param($candidate)
        (Test-TunnelRoute) -and (Get-HappSetting 'localDns').Value -eq [int]$candidate.LocalDns -and
            (Get-HappDnsMode) -eq $candidate.DnsMode
    }
    foreach($variant in @($first,$alternate)){
        $attempt=[ordered]@{Variant=$variant.Name;LocalDns=$variant.LocalDns;BootstrapDoH=$variant.Bootstrap;Stages=[ordered]@{};Outcome='Starting';Error=$null}
        $Attempts.Add($attempt)
        & $Progress $variant.Name
        try {
            $reuse=& $canReuse $variant
            $attempt.ReusedGui=$true
            if(-not $reuse){
                if([int]$Session.HappRestartAttempts -eq 1){
                    Throw-GuardFinding (New-GuardFinding 'RestartLimit' 'Для запасного варианта DNS не хватит одного переподключения Happ.') 'Проверьте соединение Happ в режиме TUN перед новой попыткой.'
                }
                Use-HappRestartAttempt $Session
                try{Disconnect-HappTunnel}catch{Stop-Happ}
            }
            Set-HappDnsVariant $Session $variant
            if(-not $reuse){$attempt.ReusedGui=Open-HappForSelection $Session.Selection}
            $null=Wait-HappConnection $Session $attempt.Stages 'BeforeGuard' -Connect:(-not $reuse)
            $dnsMode=$attempt.Stages.BeforeGuard.Tunnel.ConfigDns
            if($dnsMode -ne $variant.DnsMode){
                Throw-HappConnectivity 'Happ did not generate the expected TUN DNS configuration.'
            }
            $checks=& $InstallGuard $Session $attempt.Stages $variant.Bootstrap
            $attempt.Outcome='Accepted'
            return [pscustomobject]@{Variant=$variant.Name;Checks=$checks}
        } catch {
            $attempt.Outcome='Failed'
            $attempt.Error=$_.Exception.Message
            if(-not $_.Exception.Data['HappConnectivity'] -or $attempt.Stages.OutageStarted -or
                $variant.Name -eq $alternate.Name -or -not (Test-HappRestartAvailable $Session)){throw}
            # Keep one restart available for the kill-switch outage test.
            if([int]$Session.HappRestartAttempts -eq 1 -and -not (& $canReuse $alternate)){throw}
            $state=Read-Json $script:StateFile
            if($state.Active -and $state.Id -eq $Session.Id){Restore-GuardBackup $state ([string]$Session.Id)}
        }
    }
}

function Get-FirewallRules([string]$Store) {
    if($Store -eq 'ActiveStore'){Get-NetFirewallRule -PolicyStore $Store -TracePolicyStore -ErrorAction Stop}
    else{Get-NetFirewallRule -PolicyStore $Store -ErrorAction Stop}
}

function Assert-GuardOwnership($State,[string]$SessionId='') {
    if(-not $State -or -not $State.Active -or -not $State.Id -or ($SessionId -and $State.Id -ne $SessionId)){
        throw 'Защитой владеет другая копия Happ Switch или журнал сеанса не совпадает. Восстановление остановлено.'
    }
    $allRules=@(Get-FirewallRules PersistentStore)
    $rules=@($allRules | Where-Object Group -eq $script:GuardGroup)
    $bootstrap=$true
    if($null -ne $State.BootstrapDoH){$bootstrap=$State.BootstrapDoH -eq $true}
    $expected=@(New-GuardRules $State.Endpoints $bootstrap $State.Exceptions -BlockTransitionTunnels:($State.BlockTransitionTunnels -eq $true))
    $markers=@($rules | ForEach-Object {[string]$_.Description} | Where-Object {$_ -match '^HappSwitchSession=.+$'} | Sort-Object -Unique)
    $expectedMarker='HappSwitchSession='+$State.Id
    if($State.RuleOwnerMarker -and [string]$State.RuleOwnerMarker -ne $expectedMarker){
        throw 'Маркер владельца журнала не совпадает. Возможна другая копия Happ Switch; правила и настройки не изменены.'
    }
    if($State.RuleOwnerMarker -and $markers.Count -eq 0 -and $rules.Count){
        throw 'В новых правилах Happ Guard отсутствует маркер владельца. Возможна другая копия Happ Switch; восстановление остановлено.'
    }
    if($markers.Count -gt 1 -or ($markers.Count -eq 1 -and $markers[0] -ne ('HappSwitchSession='+$State.Id))){
        throw 'Обнаружены правила другой копии Happ Switch. Они не изменены; выключите защиту из этой копии.'
    }
    if($markers.Count -eq 1 -and @($rules | Where-Object {[string]$_.Description -ne $markers[0]}).Count){
        throw 'Правила Happ Guard принадлежат разным или неустановленным сеансам. Возможна другая копия Happ Switch; восстановление остановлено.'
    }
    # Unmarked legacy rules have to match the saved set as a whole. A marked
    # session can identify its own remaining rules after an interrupted rollback.
    if(-not $markers.Count -and $rules.Count -and $rules.Count -ne $expected.Count){
        throw 'Набор правил старого сеанса Happ Guard не совпадает с журналом. Возможна другая копия Happ Switch; восстановление остановлено.'
    }
    foreach($rule in $rules){
        $spec=@($expected | Where-Object Name -eq $rule.Name)
        if($spec.Count -ne 1 -or (Get-GuardRuleMismatch $rule $spec[0])){
            throw 'Правило Happ Guard отличается от журнала этого сеанса. Возможна другая копия Happ Switch; правила и настройки не изменены.'
        }
    }
    foreach($spec in $expected){
        if(@($rules | Where-Object Name -eq $spec.Name).Count -gt 1){
            throw 'Правила Happ Guard продублированы. Возможна другая копия Happ Switch; восстановление остановлено.'
        }
    }
    return $allRules
}

function Restore-GuardBackup($State,[string]$SessionId='') {
    $rules=Assert-GuardOwnership $State $SessionId
    $profileNames=@($State.Profiles | ForEach-Object Name | Sort-Object)
    if(($profileNames -join ',') -ne 'Domain,Private,Public' -or @($State.Profiles |
        Where-Object {$_.DefaultOutboundAction -notin @('Allow','Block','NotConfigured')}).Count){
        throw 'Firewall profile backup is incomplete. Keep the data folder for manual recovery.'
    }
    $savedNames=@($State.DisabledAllowRules)
    foreach($profile in $State.Profiles) {
        Set-NetFirewallProfile -PolicyStore PersistentStore -Name $profile.Name -DefaultOutboundAction $profile.DefaultOutboundAction
    }
    $actualProfiles=@(Get-NetFirewallProfile -PolicyStore PersistentStore)
    foreach($profile in $State.Profiles){
        $actual=$actualProfiles | Where-Object Name -eq $profile.Name
        if([string]$actual.DefaultOutboundAction -ne [string]$profile.DefaultOutboundAction){throw 'Original firewall profile was not restored. Retry Off.'}
    }
    $disabled=@($rules | Where-Object {$_.Name -in $savedNames -and [string]$_.Enabled -eq 'False' -and
        [string]$_.Direction -eq 'Outbound' -and [string]$_.Action -eq 'Allow'})
    foreach($rule in $disabled){$rule | Enable-NetFirewallRule | Out-Null}
    $owned=@($rules | Where-Object Group -eq $script:GuardGroup)
    foreach($rule in $owned){$rule | Remove-NetFirewallRule | Out-Null}
    $after=@(Get-FirewallRules PersistentStore)
    if(@($after | Where-Object {$_.Group -eq $script:GuardGroup -or ($_.Name -in $savedNames -and
        [string]$_.Direction -eq 'Outbound' -and [string]$_.Action -eq 'Allow' -and [string]$_.Enabled -ne 'True')}).Count){
        throw 'Some original firewall rules were not restored or guard rules remain. Retry Off.'
    }
    $State.Active=$false
    Write-Json $script:StateFile $State
}

function Restore-SwitchSession([switch]$ReconnectPrevious,[scriptblock]$BeforeRestore) {
    $session=Read-Json $script:SessionFile
    if($session.OwnerSid -and $session.OwnerSid -ne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value){
        throw 'Откройте Happ Switch с правами администратора под учётной записью, которая включила защиту.'
    }
    $state=Read-Json $script:StateFile
    $rules=@(Get-FirewallRules PersistentStore | Where-Object Group -eq $script:GuardGroup)
    if(($state -and $state.Active) -or $rules.Count){
        if(-not $state){throw 'Обнаружены правила Happ Guard, но отсутствует резервный журнал. Возможна другая копия Happ Switch; правила и настройки не изменены.'}
        if(-not $session.Id){
            throw 'Состояние защиты Happ Guard найдено без идентификатора сеанса. Возможна другая копия Happ Switch; восстановление остановлено.'
        }
        if($session.Phase -eq 'Off'){
            throw 'В журнале Happ Switch сеанс выключен, а защита ещё отмечена как активная. Возможна другая копия; восстановление остановлено.'
        }
        Assert-GuardOwnership $state ([string]$session.Id) | Out-Null
    }
    if($BeforeRestore){& $BeforeRestore}
    $session=Read-Json $script:SessionFile
    if(($state -and $state.Active) -or $rules.Count){
        Restore-GuardBackup $state ([string]$session.Id)
    }
    $stopError=$null
    $reconnect=$ReconnectPrevious -and $session -and $session.PreviousExit -and $session.Phase -ne 'Off' -and
        (Test-HappRestartAvailable $session)
    try {
        if($reconnect){
            Use-HappRestartAttempt $session
            try{Disconnect-HappTunnel}catch{Stop-Happ}
        }else{Stop-Happ}
    }catch{$stopError=$_.Exception.Message}
    if($session -and $session.Phase -ne 'Off'){
        $bootstrap=$session.BootstrapOriginal
        if(-not $bootstrap -and $state){$bootstrap=$state.BootstrapSettings}
        foreach($setting in @($bootstrap) | Where-Object {$_}){Restore-HappSetting $setting}
        Restore-HappSetting $session.DnsOriginal
        if($reconnect -and -not $stopError){
            try {
                $null=Open-HappForSelection $session.Selection
                $null=Wait-HappConnection $session ([ordered]@{}) 'Rollback' -Connect
            } catch {
                $stopError='Original Happ settings and firewall restored. Reconnect the original server manually.'
                try{Stop-Happ}finally{Restore-HappSelection $session.Selection}
            }
        }else{Restore-HappSelection $session.Selection}
        $session.Phase='Off'
        Write-Json $script:SessionFile $session
    }
    if($stopError){throw $stopError}
}

function Invoke-IPProbe([switch]$IPv6,[string]$PinnedIPv4,[switch]$AlternateIPv4,[switch]$ViaHappSocks,[ValidateRange(1,5)][int]$TimeoutSeconds=5) {
    if($PinnedIPv4 -and $PinnedIPv4 -notmatch '^\d{1,3}(\.\d{1,3}){3}$'){throw 'Invalid pinned test address.'}
    $connectTimeout=[Math]::Min(3,$TimeoutSeconds)
    $curlArgs=@('-q','--connect-timeout',[string]$connectTimeout,'--max-time',[string]$TimeoutSeconds,'-fsS')
    if($ViaHappSocks){$curlArgs+=@('--noproxy','""','--proxy','socks5h://127.0.0.1:10808')}
    else{$curlArgs+=@('--noproxy','*')}
    if($IPv6){
        $curlArgs+=@('-6','--resolve','one.one.one.one:443:[2606:4700:4700::1111]','https://one.one.one.one/cdn-cgi/trace')
    } else {
        $curlArgs+='-4'
        if($PinnedIPv4){$curlArgs+=@('--resolve',('api4.ipify.org:443:'+$PinnedIPv4))}
        if($AlternateIPv4){$curlArgs+='https://ipinfo.io/ip'}else{$curlArgs+='https://api4.ipify.org'}
    }
    $process=[Diagnostics.Process]::new()
    try {
        $process.StartInfo.FileName=Join-Path $env:WINDIR 'System32\curl.exe'
        $process.StartInfo.Arguments=($curlArgs -join ' ')
        $process.StartInfo.UseShellExecute=$false
        $process.StartInfo.CreateNoWindow=$true
        $process.StartInfo.RedirectStandardOutput=$true
        $process.StartInfo.RedirectStandardError=$true
        [void]$process.Start()
        $output=$process.StandardOutput.ReadToEndAsync()
        $stderr=$process.StandardError.ReadToEndAsync()
        if(-not $process.WaitForExit(($TimeoutSeconds+1)*1000)){$process.Kill();$process.WaitForExit()}
        $body=$output.GetAwaiter().GetResult().Trim()
        $null=$stderr.GetAwaiter().GetResult()
        $exitCode=$process.ExitCode
        $address=$null
        if($IPv6){$body=[regex]::Match($body,'(?m)^ip=([^\r\n]+)').Groups[1].Value}
        $valid=[Net.IPAddress]::TryParse($body,[ref]$address)
        $family=if($IPv6){'InterNetworkV6'}else{'InterNetwork'}
        [pscustomobject]@{Valid=($exitCode -eq 0 -and $valid -and [string]$address.AddressFamily -eq $family);ExitCode=$exitCode;Address=[string]$address}
    } finally {$process.Dispose()}
}

# A TCP handshake counts as possible egress even when HTTPS would return an error.
function Test-DirectTCP([string]$Address,[int]$Port) {
    $ip=[Net.IPAddress]::Parse($Address)
    $client=[Net.Sockets.TcpClient]::new($ip.AddressFamily)
    try{
        $pending=$client.BeginConnect($ip,$Port,$null,$null)
        try{
            if(-not $pending.AsyncWaitHandle.WaitOne(2300)){return $false}
            $client.EndConnect($pending)
            return $client.Connected
        }finally{$pending.AsyncWaitHandle.Close()}
    }catch [Net.Sockets.SocketException]{return $false}
    finally{$client.Dispose()}
}

function Test-PlainDNS([string]$Address='1.1.1.1',[string]$Name,[switch]$RequireAnswer,[ValidateRange(1,5000)][int]$TimeoutMilliseconds=1800) {
    $client=[Net.Sockets.UdpClient]::new()
    try {
        $client.Client.ReceiveTimeout=$TimeoutMilliseconds
        $client.Connect($Address,53)
        $packet=[Collections.Generic.List[byte]]::new()
        $packet.AddRange([byte[]]@(17,35,1,0,0,1,0,0,0,0,0,0))
        if(-not $Name){$Name='guard-'+[guid]::NewGuid().ToString('N')+'.example.com'}
        foreach($label in $Name.Split('.')) {
            $bytes=[Text.Encoding]::ASCII.GetBytes($label)
            $packet.Add([byte]$bytes.Length)
            $packet.AddRange($bytes)
        }
        $packet.AddRange([byte[]]@(0,0,1,0,1))
        [void]$client.Send($packet.ToArray(),$packet.Count)
        $remote=[Net.IPEndPoint]::new([Net.IPAddress]::Any,0)
        $response=$client.Receive([ref]$remote)
        if($response.Length -lt 12 -or $response[0] -ne 17 -or $response[1] -ne 35 -or -not ($response[2] -band 128)){return $false}
        if($RequireAnswer){
            return (($response[3] -band 15) -eq 0 -and ($response[6] -or $response[7]))
        }
        # With the TUN removed, any response from the remote resolver demonstrates egress.
        return $true
    }catch [Net.Sockets.SocketException]{return $false}
    finally{$client.Dispose()}
}

function Test-HappFreshDns([long]$DeadlineUtcTicks=0) {
    $servers=@(Get-DnsClientServerAddress -InterfaceAlias $script:TunnelAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        ForEach-Object ServerAddresses)
    foreach($server in $servers){
        # Send a wire query, bypassing the Windows resolver cache.
        foreach($name in @('api4.ipify.org','ipinfo.io')){
            $timeout=1800
            if($DeadlineUtcTicks){
                $remaining=[int][Math]::Floor((($DeadlineUtcTicks-[DateTime]::UtcNow.Ticks)/[TimeSpan]::TicksPerMillisecond)-1000)
                if($remaining -le 0){return $false}
                $timeout=[Math]::Min($timeout,$remaining)
            }
            if(Test-PlainDNS $server -Name $name -RequireAnswer -TimeoutMilliseconds $timeout){return $true}
        }
    }
    return $false
}

function ConvertTo-GuardIPv4Number([string]$Address) {
    $ip=$null
    if(-not [Net.IPAddress]::TryParse($Address,[ref]$ip) -or
        $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork){return}
    $bytes=$ip.GetAddressBytes()
    [array]::Reverse($bytes)
    [long][BitConverter]::ToUInt32($bytes,0)
}

function ConvertFrom-GuardIPv4Number([long]$Address) {
    $bytes=[BitConverter]::GetBytes([uint32]$Address)
    [array]::Reverse($bytes)
    [string][Net.IPAddress]::new($bytes)
}

function Get-GuardLanScope {
    $physical=@(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq 'Up')
    if(-not $physical.Count){return}
    $routes=@(Get-NetRoute -AddressFamily IPv4 -ErrorAction Stop)
    $defaults=@($routes | Where-Object {
        $_.DestinationPrefix -eq '0.0.0.0/0' -and $_.NextHop -and $_.NextHop -ne '0.0.0.0' -and
        $_.InterfaceIndex -in $physical.ifIndex
    })
    $default=$defaults | Sort-Object @{Expression={[long]$_.RouteMetric+[long]$_.InterfaceMetric}},InterfaceIndex | Select-Object -First 1
    if(-not $default){return}
    $index=$default.InterfaceIndex
    $adapter=$physical | Where-Object ifIndex -eq $index | Select-Object -First 1
    if(-not $adapter.Name -or [WildcardPattern]::ContainsWildcardCharacters($adapter.Name)){return}
    $onLink=@($routes | Where-Object {$_.InterfaceIndex -eq $index -and $_.NextHop -eq '0.0.0.0'})
    $gateways=@($defaults | Where-Object InterfaceIndex -eq $index |
        ForEach-Object {ConvertTo-GuardIPv4Number $_.NextHop} | Sort-Object -Unique)
    $addresses=@(Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv4 -ErrorAction Stop)
    $local=[Collections.Generic.List[string]]::new()
    $remote=[Collections.Generic.List[string]]::new()
    foreach($address in $addresses){
        $ip=ConvertTo-GuardIPv4Number $address.IPAddress
        $prefix=[int]$address.PrefixLength
        if($null -eq $ip -or $prefix -lt 8 -or $prefix -gt 31){continue}
        $size=1L -shl (32-$prefix)
        $base=$ip -band (-$size)
        $network=ConvertFrom-GuardIPv4Number $base
        if(-not ($network -match '^10\.' -or ($prefix -ge 12 -and $network -match '^172\.(1[6-9]|2[0-9]|3[01])\.') -or
            ($prefix -ge 16 -and $network -match '^192\.168\.')) -or "$network/$prefix" -notin $onLink.DestinationPrefix){continue}
        # /31 links have two usable addresses. Leave network and broadcast out for wider links.
        $first=$base
        $last=$base+$size-1
        if($prefix -lt 31){$first++;$last--}
        $local.Add([string]$address.IPAddress)
        foreach($excluded in (@($gateways | Where-Object {$_ -ge $first -and $_ -le $last})+@($last+1))){
            if($first -lt $excluded){
                $left=ConvertFrom-GuardIPv4Number $first
                $right=ConvertFrom-GuardIPv4Number ($excluded-1)
                if($left -eq $right){$remote.Add($left)}else{$remote.Add("$left-$right")}
            }
            $first=$excluded+1
        }
    }
    if($remote.Count){
        [pscustomobject]@{
            InterfaceAlias=[string]$adapter.Name
            LocalAddresses=@($local | Sort-Object -Unique)
            RemoteAddresses=@($remote | Sort-Object -Unique)
        }
    }
}

function Get-TailscaleServicePath {
    try{
        $service=Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Tailscale'" -ErrorAction Stop
        $command=[Environment]::ExpandEnvironmentVariables([string]$service.PathName)
        # Parse the executable only. An argument ending in tailscaled.exe is never an executable match.
        if($command -match '^\s*(?:"([^"]+)"|([A-Za-z]:\\[^"]+?\.exe))(?=\s|$)'){
            $path=$Matches[1]+$Matches[2]
            if($path -match '^[A-Za-z]:\\' -and [IO.Path]::GetFileName($path) -ieq 'tailscaled.exe' -and
                (Test-Path -LiteralPath $path -PathType Leaf)){
                [IO.Path]::GetFullPath($path)
            }
        }
    }catch{
        # Missing or unreadable service definitions grant no access.
    }
}

function Get-GuardSettings {
    $settings=Read-Json $script:GuardSettingsFile
    foreach($name in @('AllowLocalNetwork','AllowTailscale')){
        if($null -ne $settings.$name -and $settings.$name -isnot [bool]){
            throw "Неверное значение настройки Happ Guard: $name."
        }
    }
    [pscustomobject]@{
        AllowLocalNetwork=$settings.AllowLocalNetwork -ne $false
        AllowTailscale=$settings.AllowTailscale -ne $false
    }
}

function Get-GuardExceptions($Settings) {
    $exceptions=[pscustomobject]@{
        AllowLocalNetwork=$Settings.AllowLocalNetwork -ne $false
        AllowTailscale=$Settings.AllowTailscale -ne $false
        Lan=$null; TailscaleProgram=$null; TailscaleOverlay=$false; QBitPrograms=@()
    }
    if($exceptions.AllowLocalNetwork){
        try{$exceptions.Lan=Get-GuardLanScope}catch{}
    }
    if($exceptions.AllowTailscale){
        $exceptions.TailscaleProgram=Get-TailscaleServicePath
        if($exceptions.TailscaleProgram){
            try{
                $exceptions.TailscaleOverlay=[bool](Get-NetAdapter -Name $script:TailscaleAlias -IncludeHidden -ErrorAction Stop |
                    Where-Object Name -eq $script:TailscaleAlias)
            }catch{}
        }
    }
    if($exceptions.Lan -or $exceptions.TailscaleOverlay){$exceptions.QBitPrograms=@(Get-QBitExe -All)}
    return $exceptions
}

function New-GuardRules([object[]]$Endpoints,[bool]$BootstrapDoH=$true,$Exceptions,[switch]$BlockTransitionTunnels) {
    @{Name=$script:GuardPrefix+'Tunnel';DisplayName='Happ Guard: applications through happ-tun';InterfaceAlias=$script:TunnelAlias}
    @{Name=$script:GuardPrefix+'DHCP';DisplayName='Happ Guard: local DHCP renewal';Program=(Join-Path $env:WINDIR 'System32\svchost.exe');Service='Dhcp';Protocol='UDP';LocalPort='68';RemotePort='67';RemoteAddress=@('LocalSubnet','255.255.255.255')}
    if($BootstrapDoH){
        @{Name=$script:GuardPrefix+'Bootstrap';DisplayName='Happ Guard: encrypted server bootstrap';Program=$script:HappExe;Protocol='TCP';RemoteAddress='1.1.1.1';RemotePort='443'}
    }
    for($i=0;$i -lt $Endpoints.Count;$i++){
        $endpoint=$Endpoints[$i]
        $address=$null
        if(-not [Net.IPAddress]::TryParse([string]$endpoint.RemoteAddress,[ref]$address) -or [Net.IPAddress]::IsLoopback($address) -or
            $address.IsIPv6LinkLocal -or $address.IsIPv6Multicast -or [string]$address -in @('0.0.0.0','::') -or
            [int]$endpoint.RemotePort -lt 1 -or [int]$endpoint.RemotePort -gt 65535){throw 'Invalid VPN transport endpoint.'}
        @{Name=$script:GuardPrefix+'EndpointTCP'+$i;DisplayName='Happ Guard: current VPN transport TCP';Program=$script:XrayExe;Protocol='TCP';RemoteAddress=[string]$address;RemotePort=[string]$endpoint.RemotePort}
    }
    if($BlockTransitionTunnels){
        @{Name=$script:GuardPrefix+'TransitionProtocol41';DisplayName='Happ Guard: block 6to4 and ISATAP';Action='Block';Protocol='41'}
        @{Name=$script:GuardPrefix+'TransitionTeredoServer';DisplayName='Happ Guard: block system Teredo server traffic';Action='Block';Program='System';Protocol='UDP';RemotePort='3544'}
        foreach($protocol in @('TCP','UDP')){
            @{Name=$script:GuardPrefix+'TransitionIPHelper'+$protocol;DisplayName='Happ Guard: block IP Helper tunnel transport';Action='Block';Service='iphlpsvc';Protocol=$protocol}
        }
    }
    $lan=$Exceptions.Lan
    $tailProgram=$Exceptions.TailscaleProgram
    $exceptionAliases=@()
    if($Exceptions.AllowLocalNetwork -and $lan){
        $exceptionAliases+=$lan.InterfaceAlias
        $lanScope=@{InterfaceAlias=$lan.InterfaceAlias;LocalAddress=$lan.LocalAddresses}
        $lanScope+@{Name=$script:GuardPrefix+'Lan';DisplayName='Happ Guard: directly connected LAN hosts';RemoteAddress=$lan.RemoteAddresses}
        $lanScope+@{Name=$script:GuardPrefix+'LanMDNS';DisplayName='Happ Guard: LAN mDNS';Protocol='UDP';RemoteAddress='224.0.0.251';RemotePort='5353'}
        $lanScope+@{Name=$script:GuardPrefix+'LanSSDP';DisplayName='Happ Guard: LAN SSDP';Protocol='UDP';RemoteAddress='239.255.255.250';RemotePort='1900'}
        foreach($protocol in @('TCP','UDP')){
            $lanScope+@{Name=$script:GuardPrefix+'LanDNS'+$protocol;DisplayName='Happ Guard: block DNS on the LAN';Action='Block';Protocol=$protocol;RemotePort=@('53','853')}
        }
    }
    if($Exceptions.AllowTailscale -and $tailProgram){
        @{Name=$script:GuardPrefix+'TailscaleTransportTCP';DisplayName='Happ Guard: Tailscale coordination and DERP';Program=$tailProgram;Protocol='TCP';RemotePort='443'}
        # WireGuard peer ports may vary. Keep ordinary DNS, DoT and DoQ out of this exception.
        @{Name=$script:GuardPrefix+'TailscaleTransportUDP';DisplayName='Happ Guard: Tailscale WireGuard and STUN';Program=$tailProgram;Protocol='UDP';RemotePort=@('1-52','54-852','854-65535')}
        @{Name=$script:GuardPrefix+'TailscaleGatewayBlock';DisplayName='Happ Guard: block Tailscale access to default gateways';Action='Block';Program=$tailProgram;RemoteAddress='DefaultGateway'}
    }
    if($Exceptions.AllowTailscale -and $tailProgram -and $Exceptions.TailscaleOverlay){
        $exceptionAliases+=$script:TailscaleAlias
        $tailScope=@{InterfaceAlias=$script:TailscaleAlias;LocalAddress=$script:TailscaleIPv4;RemoteAddress=$script:TailscaleIPv4}
        $tailScope+@{Name=$script:GuardPrefix+'TailscaleOverlay';DisplayName='Happ Guard: Tailscale IPv4 peers'}
        foreach($protocol in @('TCP','UDP')){
            $tailScope+@{Name=$script:GuardPrefix+'TailscaleDNS'+$protocol;DisplayName='Happ Guard: block DNS on Tailscale';Action='Block';Protocol=$protocol;RemotePort=@('53','853')}
        }
    }
    if($exceptionAliases.Count){
        $programs=@($Exceptions.QBitPrograms | Where-Object {$_})
        for($i=0;$i -lt $programs.Count;$i++){
            @{Name=$script:GuardPrefix+'QBitExceptionBlock'+$i;DisplayName='Happ Guard: block qBittorrent on exception interfaces';Action='Block';Program=$programs[$i];InterfaceAlias=$exceptionAliases}
        }
    }
}

function Compare-FirewallField($Actual,$Expected,[switch]$Address) {
    $normalize={
        param($values)
        $values | ForEach-Object {
            if($Address){
                $value=[string]$_
                if($value -match '^([^/:]+)/(\d+\.\d+\.\d+\.\d+)$'){
                    $hostAddress=$Matches[1]
                    $mask=ConvertTo-GuardIPv4Number $Matches[2]
                    if($null -ne $mask){
                        $bits=[Convert]::ToString($mask,2)
                        if($mask -eq 0 -or ($bits.Length -eq 32 -and $bits -match '^1+0*$')){
                            $value="$hostAddress/$($bits.TrimEnd('0').Length)"
                        }
                    }
                }
                if($value.Contains(':')){$value=$value -replace '/128$',''}
                else{$value=$value -replace '/32$',''}
                $ip=$null
                if([Net.IPAddress]::TryParse($value,[ref]$ip)){[string]$ip}else{$value}
            }else{[Environment]::ExpandEnvironmentVariables([string]$_)}
        } | Where-Object {$_} | Sort-Object -Unique
    }
    $normalized=@(& $normalize $Actual)
    $expectedValues=@(& $normalize $Expected)
    if(-not $normalized.Count){$normalized=@('Any')}
    if(-not $expectedValues.Count){$expectedValues=@('Any')}
    return (($normalized -join ',') -eq ($expectedValues -join ','))
}

function Get-GuardRuleMismatch($Rule,[hashtable]$Spec) {
    $action=if($Spec.Action){$Spec.Action}else{'Allow'}
    if($Rule.Group -ne $script:GuardGroup -or [string]$Rule.Profile -ne 'Any' -or
        [string]$Rule.Direction -ne 'Outbound' -or [string]$Rule.Action -ne $action -or
        [string]$Rule.Enabled -ne 'True' -or ($Rule.PolicyStoreSourceType -and [string]$Rule.PolicyStoreSourceType -ne 'Local')){
        return 'Group/Profile/Direction/Action/Enabled/PolicyStoreSourceType'
    }
    if($Rule.PrimaryStatus -and [string]$Rule.PrimaryStatus -ne 'OK'){
        return "PrimaryStatus=$($Rule.PrimaryStatus) ($($Rule.Status))"
    }
    $application=$Rule | Get-NetFirewallApplicationFilter
    $service=$Rule | Get-NetFirewallServiceFilter
    $port=$Rule | Get-NetFirewallPortFilter
    $interface=$Rule | Get-NetFirewallInterfaceFilter
    $ifaceType=$Rule | Get-NetFirewallInterfaceTypeFilter
    $address=$Rule | Get-NetFirewallAddressFilter
    $protocol=switch([string]$port.Protocol){'6'{'TCP'} '17'{'UDP'} 'IPv6'{'41'} '256'{'Any'} default{[string]$port.Protocol}}
    $actual=[ordered]@{
        Program=$application.Program;Package=$application.Package;Service=$service.Service;Protocol=$protocol
        LocalPort=$port.LocalPort;RemotePort=$port.RemotePort;InterfaceAlias=$interface.InterfaceAlias
        InterfaceType=$ifaceType.InterfaceType;LocalAddress=$address.LocalAddress;RemoteAddress=$address.RemoteAddress
    }
    foreach($field in $actual.Keys){
        $isAddress=$field -in @('LocalAddress','RemoteAddress')
        if(-not (Compare-FirewallField $actual[$field] $Spec[$field] -Address:$isAddress)){
            return "$field (ожидалось: $(($Spec[$field] | Where-Object {$_}) -join ', '); получено: $($actual[$field] -join ', '))"
        }
    }
}

function Get-OutboundAllows($Rules) {
    $Rules | Where-Object {
        [string]$_.Enabled -eq 'True' -and [string]$_.Direction -eq 'Outbound' -and [string]$_.Action -eq 'Allow'
    }
}

function Get-UnmanagedGuardAllows($ActiveRules,$LocalRules) {
    Get-OutboundAllows $ActiveRules | Where-Object {$_.Name -notin $LocalRules.Name -or [string]$_.PolicyStoreSourceType -ne 'Local'}
}

function Format-PolicyRule($Rule) {
    try{
        $program=($Rule | Get-NetFirewallApplicationFilter -ErrorAction Stop).Program
        if(-not $program){$program='Any'}
    }catch{$program='не удалось прочитать'}
    $group=if($Rule.Group){$Rule.Group}else{'—'}
    $title=if($Rule.DisplayName){$Rule.DisplayName}else{$Rule.Name}
    '{0} [Group={1}, Program={2}, Name={3}, Store={4}]' -f $title,$group,($program -join ', '),$Rule.Name,$Rule.PolicyStoreSourceType
}

function Get-GuardPolicyFinding($State,$Profiles,$Rules) {
    if(-not $State -or -not $State.Active -or $State.Schema -ne 2 -or @($State.Endpoints).Count -notin (1..8)){
        return (New-GuardFinding 'GuardState' 'Журнал защиты отсутствует или повреждён. Восстановите сеанс через «Выключить».')
    }
    $details=@(foreach($profile in $Profiles){
        $excluded=@($profile.DisabledInterfaceAliases | Where-Object {$_ -and $_ -notin @('None','NotConfigured')})
        if([string]$profile.Enabled -ne 'True' -or [string]$profile.DefaultOutboundAction -ne 'Block' -or
            [string]$profile.AllowLocalFirewallRules -eq 'False' -or $excluded.Count){
            '{0} (Enabled={1}, DefaultOutboundAction={2}, AllowLocalFirewallRules={3}, DisabledInterfaceAliases={4})' -f
                $profile.Name,$profile.Enabled,$profile.DefaultOutboundAction,$profile.AllowLocalFirewallRules,($excluded -join ', ')
        }
    })
    if((($Profiles.Name | Sort-Object) -join ',') -ne 'Domain,Private,Public' -or $details.Count){
        return (New-GuardFinding 'FirewallProfiles' 'Брандмауэр не подтвердил исходящую блокировку во всех профилях и на всех интерфейсах.' $details)
    }
    $bootstrap=$State.BootstrapDoH -ne $false
    $expected=@(New-GuardRules $State.Endpoints $bootstrap $State.Exceptions -BlockTransitionTunnels:($State.BlockTransitionTunnels -eq $true))
    $expectedAllows=@($expected | Where-Object {$_.Action -ne 'Block'})
    $unexpected=@(Get-OutboundAllows $Rules | Where-Object {$_.Name -notin $expectedAllows.Name} | ForEach-Object {Format-PolicyRule $_})
    if($unexpected.Count){
        return (New-GuardFinding 'UnexpectedAllow' 'Обнаружены дополнительные исходящие разрешения брандмауэра. Защита от утечек не подтверждена.' $unexpected)
    }
    $details=@(foreach($spec in $expected){
        $matches=@($Rules | Where-Object Name -eq $spec.Name)
        if($matches.Count -ne 1){"$($spec.Name): найдено $($matches.Count), требуется 1";continue}
        $field=Get-GuardRuleMismatch $matches[0] $spec
        if($field){"$($spec.Name): $field"}
    })
    if($details.Count){
        return (New-GuardFinding 'GuardRules' 'Действующая политика не подтверждает правила Happ Guard, включая блокировки для включённых исключений.' $details)
    }
}

function Test-GuardPolicy($State,$Profiles,$Rules) {
    return (-not (Get-GuardPolicyFinding $State $Profiles $Rules))
}

function Get-LiveGuardPolicy($State) {
    $profiles=@(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop)
    $rules=@(Get-FirewallRules ActiveStore)
    Get-GuardPolicyFinding $State $profiles $rules
}

function Get-GuardExceptionDetails($Exceptions) {
    if(-not $Exceptions){return}
    if($Exceptions.Lan){
        "Локальная сеть: $($Exceptions.Lan.InterfaceAlias), $($Exceptions.Lan.RemoteAddresses -join ', ')."
    }elseif($Exceptions.AllowLocalNetwork){'Локальная сеть: подходящая подсеть физического адаптера со шлюзом не найдена.'}
    else{'Локальная сеть: исключение выключено.'}
    if($Exceptions.TailscaleOverlay){
        'Tailscale: разрешены служебный транспорт и IPv4-адреса tailnet.'
    }elseif($Exceptions.TailscaleProgram){
        'Tailscale: разрешён служебный транспорт. После появления адаптера Tailscale повторите «Выключить» → «Включить».'
    }elseif($Exceptions.AllowTailscale){'Tailscale: исполняемый файл службы tailscaled.exe не найден.'}
    else{'Tailscale: исключение выключено.'}
}

function Disable-GuardLocalAllows($State) {
    $rules=@(Get-OutboundAllows @(Get-FirewallRules PersistentStore) | Where-Object Group -ne $script:GuardGroup)
    if(-not $rules.Count){return}
    # Commit names before the first mutation so any interrupted batch can be rolled back.
    $State.DisabledAllowRules=@(@($State.DisabledAllowRules)+@($rules.Name) | Sort-Object -Unique)
    Write-Json $script:StateFile $State
    foreach($rule in $rules){$rule | Disable-NetFirewallRule -ErrorAction Stop | Out-Null}
}

function Sync-GuardTunnelBinding($State,[hashtable]$Spec,[hashtable]$Common) {
    $ruleName=$script:GuardPrefix+'Tunnel'
    $settled=Wait-GuardCheck {
        $current=@(Get-TunnelAdapter)
        if($current.Count -ne 1 -or -not $current[0].InterfaceGuid -or -not (Test-TunnelRoute $current[0])){return $false}
        $guid=[string]$current[0].InterfaceGuid
        if(-not $Spec -and $guid -eq $State.TunnelInterfaceGuid){return $true}
        $owned=@(Get-OutboundAllows @(Get-FirewallRules PersistentStore) |
            Where-Object {$_.Name -eq $ruleName -and $_.Group -eq $script:GuardGroup})
        try{
            if($owned.Count -eq 0 -and $Spec){New-NetFirewallRule @Common @Spec -ErrorAction Stop | Out-Null}
            elseif($owned.Count -eq 1){
                Set-NetFirewallRule -PolicyStore PersistentStore -Name $ruleName -InterfaceAlias $script:TunnelAlias -ErrorAction Stop | Out-Null
            }else{throw 'Локальное правило happ-tun отсутствует или продублировано.'}
        }catch{
            $after=@(Get-TunnelAdapter)
            if($after.Count -ne 1 -or [string]$after[0].InterfaceGuid -ne $guid -or -not (Test-TunnelRoute $after[0]) -or
                $_.Exception.Message -match 'specified interface was not found|интерфейс не найден|указанный интерфейс.*не найден'){return $false}
            throw
        }
        $after=@(Get-TunnelAdapter)
        if($after.Count -ne 1 -or [string]$after[0].InterfaceGuid -ne $guid -or -not (Test-TunnelRoute $after[0])){return $false}
        $State.TunnelInterfaceGuid=$guid
        Write-Json $script:StateFile $State
        return $true
    } {param($ready) $ready} -Attempts 16 -DelaySeconds 1
    if(-not $settled){
        Throw-GuardFinding (New-GuardFinding 'TunnelUnstable' 'Адаптер happ-tun или его маршрут не восстановился за 15 секунд.') 'Проверьте подключение Happ в режиме TUN и повторите включение вручную.'
    }
}

function Wait-GuardPolicy($State,$Samples) {
    Wait-GuardCheck {
        Sync-GuardTunnelBinding $State
        $sample=Get-LiveGuardPolicy $State
        $Samples.Add([pscustomobject]@{Time=[DateTimeOffset]::UtcNow.ToString('o');Finding=$sample})
        if($sample.Code -eq 'UnexpectedAllow'){Disable-GuardLocalAllows $State}
        $sample
    } {param($sample) -not $sample}
}

function Get-LiveStatus([string]$PendingSessionId='',[long]$DeadlineUtcTicks=0) {
    $state=Read-Json $script:StateFile
    $session=Read-Json $script:SessionFile
    $rules=@(Get-FirewallRules PersistentStore | Where-Object Group -eq $script:GuardGroup)
    $tunnel=Get-HappTunnelHealth
    $service=Get-Service HappService -ErrorAction SilentlyContinue
    $running=$service -and [string]$service.Status -eq 'Running'
    $sessionOpen=$session -and ($session.Phase -eq 'On' -or ($PendingSessionId -and $session.Id -eq $PendingSessionId))
    $recovery=[bool]($rules.Count -or ($state -and $state.Active) -or ($session -and $session.Phase -ne 'Off'))
    $clean=-not $recovery -and -not $tunnel.AdapterUp -and -not $tunnel.DefaultRoute -and -not $running -and -not $tunnel.ProcessCount
    $healthy=$tunnel.AdapterUp -and $tunnel.DefaultRoute -and $running -and $tunnel.Xray -eq 1 -and $tunnel.SingBox -eq 1
    $guard=$false
    $dns=$false
    $finding=$null
    $onCandidate=$false
    if($sessionOpen -and $state -and $state.Id -eq $session.Id -and $rules.Count){
        $finding=Get-LiveGuardPolicy $state
        if($tunnel.AdapterUp -and $state.TunnelInterfaceGuid -and
            $state.TunnelInterfaceGuid -ne $tunnel.InterfaceGuid -and (-not $finding -or $finding.Code -eq 'GuardRules')){
            $finding=New-GuardFinding 'TunnelRecreated' 'Windows создала новый интерфейс happ-tun. Закройте qBittorrent и переустановите привязку через «Выключить» → «Включить».'
        }
        $guard=-not $finding
    }
    if(-not $clean){
        $nrpt=Get-ForeignDnsFinding
        if(-not $finding){$finding=$nrpt}
        elseif($nrpt){$finding.Details=@($finding.Details)+@((Format-GuardFinding $nrpt))}
        # Probes make network requests only after the blocking policy is confirmed.
        if($healthy -and $guard -and -not $nrpt){
            $timeout=5
            if($DeadlineUtcTicks){
                $remaining=[int][Math]::Floor((($DeadlineUtcTicks-[DateTime]::UtcNow.Ticks)/[TimeSpan]::TicksPerSecond)-2)
                if($remaining -le 0){$healthy=$false;$finding=New-GuardFinding 'VpnHttpsDeadline' 'Не хватило времени до срока проверки, чтобы подтвердить HTTPS через VPN.'}
                else{$timeout=[Math]::Min(5,$remaining)}
            }
            if($healthy){
                $healthy=(Invoke-IPProbe -TimeoutSeconds $timeout).Valid
                if(-not $healthy -and $DeadlineUtcTicks){
                    $remaining=[int][Math]::Floor((($DeadlineUtcTicks-[DateTime]::UtcNow.Ticks)/[TimeSpan]::TicksPerSecond)-2)
                    if($remaining -gt 0){$healthy=(Invoke-IPProbe -AlternateIPv4 -TimeoutSeconds ([Math]::Min(5,$remaining))).Valid}
                }elseif(-not $healthy){$healthy=(Invoke-IPProbe -AlternateIPv4).Valid}
            }
            if(-not $healthy -and -not $finding){$finding=New-GuardFinding 'VpnHttps' 'Happ поднял туннель, но HTTPS через VPN не отвечает.'}
        }
        if($healthy -and $guard -and -not $nrpt -and $tunnel.ConfigDns -ne 'Unknown'){
            $dns=Test-HappFreshDns $DeadlineUtcTicks
            if(-not $dns -and $DeadlineUtcTicks -and [DateTime]::UtcNow.Ticks -ge ($DeadlineUtcTicks-[TimeSpan]::FromSeconds(1).Ticks) -and -not $finding){
                $finding=New-GuardFinding 'FreshDnsDeadline' 'Не хватило времени до срока проверки, чтобы подтвердить свежий DNS-запрос.'
            }
        }
        if(-not $finding){
            $finding=if(-not $guard){
                if($recovery){New-GuardFinding 'IncompleteSession' 'Сеанс защиты не завершён или его правила отсутствуют. Восстановите его через «Выключить».'}
                else{New-GuardFinding 'GuardOff' 'Happ активен, исходящая защита Happ Guard выключена.'}
            }elseif(-not $tunnel.AdapterUp){New-GuardFinding 'TunnelAdapter' 'Адаптер happ-tun недоступен.'}
            elseif(-not $tunnel.DefaultRoute){New-GuardFinding 'TunnelRoute' 'Через действующий happ-tun отсутствует маршрут IPv4 по умолчанию.'}
            elseif(-not $running){New-GuardFinding 'HappService' 'Служба HappService остановлена.'}
            elseif(-not $healthy){New-GuardFinding 'HappCore' "VPN-ядра Happ не готовы (Xray: $($tunnel.Xray), sing-box: $($tunnel.SingBox))."}
            elseif($tunnel.ConfigDns -eq 'Unknown'){New-GuardFinding 'HappDnsConfig' 'Конфигурация DNS в Happ отсутствует или ещё загружается.'}
            elseif(-not $dns){New-GuardFinding 'FreshDns' 'DNS-серверы happ-tun не ответили на свежий запрос.'}
            else{$onCandidate=$true}
        }
    }else{$finding=New-GuardFinding 'Off' 'Happ остановлен. Правила Happ Guard сняты.'}
    $torrent=$null
    try{$torrent=Get-QBitStatus ([bool]$guard) $state.Exceptions}catch{}
    # Probes and torrent diagnostics may take time. Re-read ActiveStore before publishing On.
    if($onCandidate){
        try{$finalPolicy=Get-LiveGuardPolicy $state}
        catch{$finalPolicy=New-GuardFinding 'FirewallPolicyRead' 'Не удалось повторно прочитать действующую политику брандмауэра; защита не подтверждена.' @($_.Exception.Message)}
        if($finalPolicy){
            $guard=$false
            $finding=$finalPolicy
            if($torrent -and $torrent.PSObject.Properties.Name -contains 'TunnelOnly'){$torrent.TunnelOnly=$false}
        }else{$finding=New-GuardFinding 'On' 'Туннель, DNS и исходящая политика подтверждены.'}
    }
    if($guard){$finding.Details=@($finding.Details)+@(Get-GuardExceptionDetails $state.Exceptions)}
    [pscustomobject]@{
        Mode=$(if($finding.Code -in @('On','Off')){$finding.Code}else{'Attention'})
        Tunnel=[bool]$healthy;Dns=[bool]$dns;Guard=[bool]$guard;Rules=$rules.Count
        Phase=$(if($session){$session.Phase}else{'Off'})
        SessionId=$(if($session){[string]$session.Id}else{''})
        DnsMode=$tunnel.ConfigDns;DnsVariant=$session.DnsVariant;RecoveryNeeded=$recovery;Torrent=$torrent
        AllowLocalNetwork=[bool]($guard -and $state.Exceptions.Lan)
        AllowTailscale=[bool]($guard -and $state.Exceptions.TailscaleProgram)
        RequestedLocalNetwork=$state.Exceptions.AllowLocalNetwork
        RequestedTailscale=$state.Exceptions.AllowTailscale
        ReasonCode=$finding.Code;Reason=$finding.Reason;ReasonDetails=$finding.Details
        Time=[DateTimeOffset]::UtcNow.ToString('o')
    }
}

function Wait-LiveStatus([string]$PendingSessionId='',[long]$DeadlineUtcTicks=0,[scriptblock]$OnSample) {
    if(-not $DeadlineUtcTicks){
        return (Wait-GuardCheck {Get-LiveStatus $PendingSessionId} {param($sample) $sample.Mode -in @('On','Off')} -Attempts 8 -DelaySeconds 2)
    }
    $last=$null
    for($attempt=1;$attempt -le 8;$attempt++){
        $beforeAttempt=[int][Math]::Floor(($DeadlineUtcTicks-[DateTime]::UtcNow.Ticks)/[TimeSpan]::TicksPerMillisecond)
        if($beforeAttempt -le 0 -or ($attempt -gt 1 -and $beforeAttempt -lt 5000)){break}
        $last=Get-LiveStatus $PendingSessionId $DeadlineUtcTicks
        if($OnSample){$null=& $OnSample $last}
        if($last.Mode -in @('On','Off')){return $last}
        $remaining=[int][Math]::Floor(($DeadlineUtcTicks-[DateTime]::UtcNow.Ticks)/[TimeSpan]::TicksPerMillisecond)
        if($remaining -le 5000){break}
        if($attempt -lt 8){Start-Sleep -Milliseconds ([Math]::Min(2000,$remaining-5000))}
    }
    if($last){return $last}
    $session=Read-Json $script:SessionFile
    [pscustomobject]@{Mode='Attention';Tunnel=$false;Dns=$false;Guard=$false;Rules=0;Phase=$(if($session){$session.Phase}else{'Off'});SessionId=$(if($session){[string]$session.Id}else{''});RecoveryNeeded=$true;ReasonCode='Deadline';Reason='Срок проверки состояния истёк до завершения чтения.';ReasonDetails=@();Time=[DateTimeOffset]::UtcNow.ToString('o')}
}
