param(
    [Parameter(Mandatory=$true)]$Session,
    [Parameter(Mandatory=$true)]$Diagnostics,
    [Parameter(Mandatory=$true)][bool]$BootstrapDoH
)
. (Join-Path $PSScriptRoot 'Guard.Common.ps1')
Assert-Administrator
if($Session.Id -ne (Read-Json $script:SessionFile).Id -or $Session.Phase -ne 'Starting' -or $Session.ControllerPid -ne $PID){
    throw 'Start guard setup through Happ Switch.'
}
$existingGuard=@(Get-FirewallRules PersistentStore | Where-Object Group -eq $script:GuardGroup)
if($existingGuard.Count){
    $previous=Read-Json $script:StateFile
    if(-not $previous -or -not $previous.Active -or $previous.Id -ne $Session.Id){
        throw 'Правила защиты уже принадлежат другой копии Happ Switch или не совпадают с её журналом. Они не изменены; выключите защиту из этой копии.'
    }
    Assert-GuardOwnership $previous ([string]$Session.Id) | Out-Null
    throw 'В этом сеансе уже есть правила Happ Guard. Повторный запуск остановлен до изменения резервной копии.'
}

$profiles=@(Get-NetFirewallProfile -PolicyStore PersistentStore |
    Select-Object Name,@{Name='DefaultOutboundAction';Expression={[string]$_.DefaultOutboundAction}})
$activeProfiles=@(Get-NetFirewallProfile -PolicyStore ActiveStore)
if($profiles.Count -ne 3 -or $activeProfiles.Count -ne 3 -or @($activeProfiles | Where-Object {
    [string]$_.Enabled -ne 'True' -or [string]$_.AllowLocalFirewallRules -eq 'False'
}).Count){throw 'Включите брандмауэр Windows и разрешите локальные правила во всех трёх профилях.'}
$tunnel=Wait-GuardCheck {Get-HappTunnelHealth} {
    param($sample) $sample.AdapterUp -and $sample.DefaultRoute -and $sample.Xray -eq 1 -and $sample.SingBox -eq 1 -and $sample.ConfigDns -ne 'Unknown'
} -Attempts 16 -DelaySeconds 1
if(-not ($tunnel.AdapterUp -and $tunnel.DefaultRoute -and $tunnel.Xray -eq 1 -and $tunnel.SingBox -eq 1 -and $tunnel.ConfigDns -ne 'Unknown')){
    Throw-HappConnectivity 'Happ ещё не восстановил адаптер, маршрут, VPN-ядра или конфигурацию DNS.'
}

$endpoints=@(Wait-GuardCheck {
    $core=@(Get-HappProcesses | Where-Object ExecutablePath -eq $script:XrayExe)
    if($core.Count -ne 1){return}
    Get-NetTCPConnection -OwningProcess $core[0].ProcessId -State Established -ErrorAction SilentlyContinue | Where-Object {
        $_.RemoteAddress -notmatch '^(127\.|::1$|192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|f[cd][0-9a-f]{2}:|fe[89ab][0-9a-f]:)'
    } | Select-Object RemoteAddress,RemotePort -Unique
} {param($sample) @($sample | Where-Object {$_}).Count -in (1..8)} | Where-Object {$_})
if($endpoints.Count -notin (1..8)){Throw-HappConnectivity 'Не удалось определить узкий список активных TCP-адресов Xray.'}
$exceptions=Get-GuardExceptions $Session.GuardSettings
$specs=@(New-GuardRules $endpoints $BootstrapDoH $exceptions -BlockTransitionTunnels)
$localRules=@(Get-FirewallRules PersistentStore)
$oldAllows=@(Get-OutboundAllows $localRules)
$unmanaged=@(Get-UnmanagedGuardAllows @(Get-FirewallRules ActiveStore) $oldAllows)
if($unmanaged.Count){
    $Diagnostics.Policy=[ordered]@{Code='UnmanagedAllow';Details=@($unmanaged | ForEach-Object {Format-PolicyRule $_})}
    Throw-GuardFinding (New-GuardFinding 'UnmanagedAllow' 'Часть исходящих разрешений нельзя отключить в локальном хранилище.' $Diagnostics.Policy.Details) 'Сверьте правила в журнале. Правила из групповой политики может изменить администратор.'
}

# Save the full emergency export and journal before the first firewall mutation.
$export=Join-Path $script:StateDirectory ('firewall-'+$Session.Id+'.wfw')
$backup=Join-Path $script:StateDirectory 'firewall-before.wfw'
try {
    & (Join-Path $env:WINDIR 'System32\netsh.exe') advfirewall export $export | Out-Null
    if($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists($export)){throw 'Could not export the existing firewall policy.'}
    if([IO.File]::Exists($backup)){[IO.File]::Replace($export,$backup,[NullString]::Value)}
    else{[IO.File]::Move($export,$backup)}
}finally{if([IO.File]::Exists($export)){[IO.File]::Delete($export)}}
$state=[pscustomobject]@{
    Schema=2;Active=$true;Id=$Session.Id;RuleOwnerMarker=('HappSwitchSession='+$Session.Id);Profiles=$profiles;DisabledAllowRules=@()
    Endpoints=$endpoints;BootstrapDoH=$BootstrapDoH;CreatedAt=[DateTimeOffset]::UtcNow.ToString('o')
    TunnelInterfaceGuid=$null;Exceptions=$exceptions;BlockTransitionTunnels=$true
}
Write-Json $script:StateFile $state
$common=@{Direction='Outbound';Enabled='True';Profile='Any';Group=$script:GuardGroup;PolicyStore='PersistentStore';Description=('HappSwitchSession='+$Session.Id)}
foreach($spec in $specs){
    if(-not $spec.Action){$spec.Action='Allow'}
    if($spec.Name -eq ($script:GuardPrefix+'Tunnel')){Sync-GuardTunnelBinding $state -Spec $spec -Common $common}
    else{New-NetFirewallRule @common @spec | Out-Null}
}
Disable-GuardLocalAllows $state
Set-NetFirewallProfile -PolicyStore PersistentStore -Name Domain,Private,Public -DefaultOutboundAction Block

$samples=[Collections.Generic.List[object]]::new()
try{$finding=Wait-GuardPolicy $state $samples}finally{$Diagnostics.Policy=$samples.ToArray()}
if($finding){Throw-GuardFinding $finding 'Сверьте действующие правила в журнале и повторите включение вручную.'}
Assert-GuardDnsPolicy

$null=Wait-HappConnection $Session $Diagnostics 'Guarded' -TimeoutSeconds 18 -BeforeProbe {
    $guardedSamples=[Collections.Generic.List[object]]::new()
    try{$recheck=Wait-GuardPolicy $state $guardedSamples}finally{$Diagnostics.PolicyBeforeProbe=$guardedSamples.ToArray()}
    if($recheck){Throw-GuardFinding $recheck 'Сверьте действующие правила в журнале и повторите включение вручную.'}
}
$Diagnostics.Guarded.FreshDns=Wait-GuardCheck {Test-HappFreshDns} {param($sample) $sample}
if(-not $Diagnostics.Guarded.FreshDns){Throw-HappConnectivity 'DNS-серверы happ-tun не ответили при активной защите.'}
$pinned=(Resolve-DnsName api4.ipify.org -Type A -DnsOnly -NoHostsFile -ErrorAction SilentlyContinue |
    Where-Object Type -eq A | Select-Object -First 1 -ExpandProperty IPAddress)
if(-not $pinned -or -not (Invoke-IPProbe -PinnedIPv4 $pinned).Valid -or -not (Test-DirectTCP $pinned 443)){
    Throw-HappConnectivity 'The guarded tunnel failed the IPv4 HTTPS positive control.'
}
$ipv6Control=(Invoke-IPProbe -IPv6).Valid
Use-HappRestartAttempt $Session
$Diagnostics.OutageStarted=$true
$coldOutage=$false
try{Disconnect-HappTunnel}catch{Stop-Happ; $coldOutage=$true}
if(Test-DirectTCP $pinned 443){throw 'IPv4 TCP traffic escaped while Happ was stopped.'}
if(Test-DirectTCP '2606:4700:4700::1111' 443){throw 'IPv6 TCP traffic escaped while Happ was stopped.'}
if((Test-DirectTCP '1.1.1.1' 53) -or (Test-PlainDNS)){throw 'Plain DNS traffic escaped while Happ was stopped.'}
if($coldOutage){Start-HappGui $Session.Selection}
$null=Wait-HappConnection $Session $Diagnostics 'AfterOutage' -Connect -BeforeProbe {
    $samples=[Collections.Generic.List[object]]::new()
    try{$recheck=Wait-GuardPolicy $state $samples}finally{$Diagnostics.PolicyAfterOutage=$samples.ToArray()}
    if($recheck){Throw-GuardFinding $recheck 'Сверьте действующие правила в журнале и повторите включение вручную.'}
    Assert-GuardDnsPolicy
}
$Diagnostics.AfterOutage.GuiRestarted=$coldOutage
$Diagnostics.AfterOutage.FreshDns=Wait-GuardCheck {Test-HappFreshDns} {param($sample) $sample}
if(-not $Diagnostics.AfterOutage.FreshDns){Throw-HappConnectivity 'DNS-серверы happ-tun не ответили после переподключения Happ.'}
$finalSamples=[Collections.Generic.List[object]]::new()
try{$finding=Wait-GuardPolicy $state $finalSamples}finally{$Diagnostics.PolicyFinal=$finalSamples.ToArray()}
if($finding){Throw-GuardFinding $finding 'Сверьте действующие правила в журнале и повторите включение вручную.'}
[pscustomobject]@{IPv4Block=$true;IPv6BlockProbe=$true;IPv6PositiveControl=$ipv6Control;PlainDnsBlockProbe=$true;FreshDns=$true}
