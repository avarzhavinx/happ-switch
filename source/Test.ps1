# Local unit-style checks. No firewall, VPN or registry mutation.
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot
$scriptFiles=@(Get-ChildItem -LiteralPath (Join-Path $root 'scripts') -Recurse -File -Force -Filter '*.ps1')
$scriptAsts=@{}
$parseFailures=@(foreach($file in $scriptFiles){
    $tokens=$null; $errors=$null
    $scriptAsts[$file.FullName]=[Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$tokens,[ref]$errors)
    foreach($errorRecord in $errors){
        '{0}:{1}: {2}' -f $file.FullName,$errorRecord.Extent.StartLineNumber,$errorRecord.Message
    }
})
if($parseFailures.Count){throw ($parseFailures -join [Environment]::NewLine)}
"PASS: PowerShell syntax in all $($scriptFiles.Count) scripts."

. (Join-Path $root 'scripts\Guard.Common.ps1')
. (Join-Path $root 'scripts\Torrent.Common.ps1')

function Assert($Condition,[string]$Message) {
    if(-not $Condition){throw $Message}
}

& {
    $controllerAst=$scriptAsts[(Join-Path $root 'scripts\Controller.ps1')]
    $stopping=$controllerAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Set-SessionStopping'},$false)
    $dispatch=$controllerAst.Find({param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -eq '$Action -eq ''Off'''},$false)
    . ([scriptblock]::Create($stopping.Extent.Text))
    $off=[scriptblock]::Create(($dispatch.Clauses[0].Item2.Statements.Extent.Text -join [Environment]::NewLine))
    $Action='Off'
    $OperationId='0123456789abcdef0123456789abcdef'
    $ExpectedSid='S-1-5-21-1'
    $result=@{}
    $mock=@{Session='{"Id":"older-session","OwnerSid":"S-1-5-21-1","Phase":"On"}' | ConvertFrom-Json; Restored=$false}
    function Assert-QBitClosed {}
    function Set-Progress {param($Message)}
    function Read-Json {param($Path) $mock.Session}
    function Write-Json {
        param($Path,$Value)
        Assert ($Path -eq $script:SessionFile -and $Value.Phase -eq 'Stopping' -and $Value.ShutdownOperationId -eq $OperationId -and
            $Value.ShutdownAction -eq 'Off') 'Off did not persist the shutdown identity in the legacy session before rollback.'
        $mock.Session=$Value
    }
    function Restore-SwitchSession {
        param([scriptblock]$BeforeRestore)
        & $BeforeRestore
        Assert ($mock.Session.Phase -eq 'Stopping' -and $mock.Session.ShutdownOperationId -eq $OperationId) 'Off reached rollback without the upgraded stopping session.'
        $mock.Restored=$true
    }
    function Wait-LiveStatus {[pscustomobject]@{Mode='Off'}}
    function Invoke-IPProbe {[pscustomobject]@{Valid=$true}}
    & $off
    Assert ($mock.Restored -and $result.Status.Mode -eq 'Off') 'Off did not finish through the mocked rollback.'
}
'PASS: Off upgrades a legacy JSON session before rollback.'

& {
    $wrapperAst=$scriptAsts[(Join-Path $root 'scripts\Emergency-Off.ps1')]
    foreach($name in @('Invoke-Controller','Write-LaunchFailure')){
        $definition=$wrapperAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$false)
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $OperationId='0123456789abcdef0123456789abcdef'
    $ExpectedSid='S-1-5-21-1'
    $DeadlineUtcTicks=[DateTime]::UtcNow.AddSeconds(-1).Ticks
    $ps='fake-powershell'; $controller='fake-controller.ps1'
    $resultPath=Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')+'.result.json')
    $launchPath=Join-Path $script:DataDirectory ($OperationId+'.launch.json')
    $writes=[Collections.Generic.List[object]]::new()
    $mock=@{LaunchFails=$false}
    $child=[pscustomobject]@{Id=42;StartTime=[DateTime]::UtcNow;Waited=$false;Disposed=$false}
    $child | Add-Member ScriptMethod WaitForExit {param($timeout) if($null -ne $timeout){throw 'Wrapper limited its wait on the real child.'}; $this.Waited=$true}
    $child | Add-Member ScriptMethod Dispose {$this.Disposed=$true}
    function Start-Process {
        param($FilePath,$ArgumentList,$WindowStyle,[switch]$PassThru)
        if($mock.LaunchFails){throw 'Simulated launch failure.'}
        $child
    }
    function New-Item {param($ItemType,$Path,[switch]$Force)}
    function Write-Json {param($Path,$Value) $writes.Add(@{Path=$Path;Record=$Value})}
    function Write-Host {param($Object)}
    Assert (-not (Invoke-Controller)) 'A child without a result was reported as successful.'
    Assert ($child.Waited -and $child.Disposed -and $writes.Count -eq 1 -and
        [IO.Path]::GetFileName($writes[0].Path) -eq ($OperationId+'.child.json') -and
        $writes[0].Record.ControllerPid -eq $child.Id -and
        $writes[0].Record.ControllerStartTimeUtcTicks -eq $child.StartTime.Ticks) 'The wrapper did not publish and wait on the child, or wrote a competing result.'
    $mock.LaunchFails=$true
    $writes.Clear()
    Assert (-not (Invoke-Controller) -and $writes.Count -eq 1 -and $writes[0].Path -eq $launchPath -and
        -not $writes[0].Record.Success) 'A pre-launch failure was not isolated from the controller result.'
}
'PASS: emergency handoff tracks the child, leaves the final result to the controller, and reports launch failures separately.'

# Pure state-machine checks. These instantiate only the UI lifecycle model and
# never launch the app, child processes, firewall commands or file mutations.
Add-Type -Path (Join-Path $PSScriptRoot 'OperationState.cs')
& {
    $state=[HappSwitch.OperationState]::new()
    Assert ($state.Mode -eq 'Unknown' -and $state.MayBeActive -and -not $state.Busy -and -not $state.Checking) 'Operation state did not start conservatively in Unknown.'
    Assert ($state.CanDisable -and -not $state.CanEnable -and $state.CanEmergency -and $state.CloseDecision -eq 'Prompt') 'Initial action availability or close prompt was incorrect.'

    Assert ($state.BeginOperation('op-1','On') -and $state.Busy -and -not $state.PendingOperationId) 'A fresh operation did not enter Busy state with no stale pending id.'
    Assert (-not $state.BeginOperation('op-2','Off') -and $state.CanDisable) 'Busy state accepted a second operation or hid the safe disable action.'
    $state.EndOperation($false)
    Assert (-not $state.Busy -and -not $state.PendingOperationId) 'A non-timeout completion retained an obsolete pending correlation id.'
    $state.CompletePending('op-1')
    $state.Observe('On',$false)
    Assert ($state.Mode -eq 'On' -and $state.MayBeActive -and $state.CanDisable -and -not $state.CanEnable) 'A verified On state exposed incorrect actions.'
    Assert ($state.CloseDecision -eq 'Prompt') 'An active session was allowed to close without a decision.'

    $state.Observe('Off',$false)
    Assert ($state.Mode -eq 'Off' -and -not $state.MayBeActive -and $state.CanEnable -and $state.CanDisable -and -not $state.CanEmergency) 'A verified Off state retained active-session risk actions or hid idle shutdown.'
    Assert ($state.CloseDecision -eq 'Exit') 'A clean verified Off state still required a close prompt.'

    Assert ($state.BeginCheck() -and $state.Checking -and -not $state.BeginOperation('during-check','On')) 'Checking did not exclude a concurrent operation.'
    $state.EndCheck()
    Assert (-not $state.Checking -and $state.BeginOperation('timed-op','On')) 'Ending a check did not release the operation gate.'
    $state.EndOperation($true)
    Assert (-not $state.Busy -and $state.TimedOut -and $state.MayBeActive -and $state.CanDisable -and $state.CanEmergency) 'Timeout did not clear Busy while preserving conservative recovery actions.'
    $state.Observe('Off',$false)
    Assert ($state.TimedOut -and $state.MayBeActive -and $state.CloseDecision -eq 'Prompt') 'A late Off observation cleared timeout risk before operation correlation completed.'
    $state.CompletePending('timed-op')
    $state.Observe('Off',$false)
    Assert (-not $state.TimedOut -and -not $state.MayBeActive -and $state.CanEnable -and $state.CanDisable -and -not $state.CanEmergency) 'A correlated, verified Off observation did not clear timeout recovery state.'

    Assert ($state.BeginOperation('cancelled-uac','On')) 'Could not begin the UAC cancellation case.'
    $uac=[Threading.Tasks.Task]::FromException([ComponentModel.Win32Exception]::new(1223))
    Assert ([HappSwitch.OperationState]::WaitWithin($uac,100).GetAwaiter().GetResult()) 'UAC cancellation was not recognized as a completed launch attempt.'
    $state.EndOperation($false)
    Assert ($state.Mode -eq 'Off' -and $state.CanEnable -and $state.CanDisable -and -not $state.PendingOperationId) 'UAC cancellation invalidated the verified state or kept the gate closed.'

    Assert ($state.BeginOperation('no-result','On')) 'Could not begin the missing-result case.'
    $state.EndOperation($true)
    Assert ($state.IsPending('no-result','On') -and -not $state.IsPending('no-result','Off') -and $state.CanDisable) 'The timeout lost its action or made recovery unavailable.'
    $state.CompletePending('other-operation')
    Assert ($state.TimedOut -and $state.IsPending('no-result','On')) 'An unrelated completion released the pending operation.'
    $state.CompletePending('no-result')
    Assert (-not $state.TimedOut -and -not $state.PendingOperationId) 'Process exit without a result left a timeout gate.'
    $state.Observe('Attention',$false)
    Assert ($state.CanEnable -and $state.CanDisable) 'Confirmed GuardOff after a missing result still blocked the controls.'

    Assert ($state.BeginOperation('late-result','Off')) 'Could not begin the late-result case.'
    $state.EndOperation($true)
    $state.CompletePending('late-result')
    $state.Observe('Off',$false)
    Assert ($state.BeginOperation('new-action','On')) 'A completed late result left the old gate closed.'
    $state.CompletePending('late-result')
    Assert ($state.Busy -and $state.OperationId -eq 'new-action') 'An older late completion released a newer operation.'
    $state.EndOperation($false)

    $stateType=[HappSwitch.OperationState]
    Assert ($stateType::MatchesOperationRecord('op','Off','session','op','Off','session',$true,$false) -and
        -not $stateType::MatchesOperationRecord('op','Off','session','other-op','Off','session',$true,$false) -and
        -not $stateType::MatchesOperationRecord('op','Off','session','op','On','session',$true,$false) -and
        -not $stateType::MatchesOperationRecord('op','Off','session','op','Off','other-session',$true,$false) -and
        -not $stateType::MatchesOperationRecord('op','Off','session','op','Off','',$true,$true) -and
        $stateType::MatchesOperationRecord('op','Off','session','op','Off','',$false,$true) -and
        -not $stateType::MatchesOperationRecord('op','Off','session','op','Off','',$false,$false)) 'Progress/result correlation accepted an unrelated or invalid record.'

    $recovery=[HappSwitch.OperationState]::new()
    $recovery.Observe('On',$true)
    Assert ($recovery.MayBeActive -and $recovery.CanDisable -and $recovery.CanEmergency -and $recovery.CloseDecision -eq 'Prompt') 'Recovery-needed status did not preserve emergency actions.'
    Assert ([HappSwitch.OperationState]::ResolveClose('Yes',$true,$false) -eq 'Disable' -and
        [HappSwitch.OperationState]::ResolveClose('No',$true,$false) -eq 'Minimize' -and
        [HappSwitch.OperationState]::ResolveClose('No',$false,$false) -eq 'Exit' -and
        [HappSwitch.OperationState]::ResolveClose('No',$false,$true) -eq 'Minimize' -and
        [HappSwitch.OperationState]::ResolveClose('Yes',$false,$true) -eq 'Disable' -and
        [HappSwitch.OperationState]::ResolveClose('Cancel',$true,$false) -eq 'Cancel') 'Close decision choices were mapped incorrectly.'
    Assert ([HappSwitch.OperationState]::NeedsStartupRecovery('Starting',$false,'Unknown',$false,$false) -and
        [HappSwitch.OperationState]::NeedsStartupRecovery('Stopping',$true,'On',$false,$false) -and
        [HappSwitch.OperationState]::NeedsStartupRecovery('On',$true,'Off',$false,$false) -and
        [HappSwitch.OperationState]::NeedsStartupRecovery('Off',$false,'Off',$true,$false) -and
        [HappSwitch.OperationState]::NeedsStartupRecovery('Off',$false,'Off',$false,$true)) 'Startup recovery missed incomplete phases, active-state mismatches, recovery flags or stale progress.'
    Assert (-not [HappSwitch.OperationState]::NeedsStartupRecovery('On',$true,'On',$false,$false) -and
        -not [HappSwitch.OperationState]::NeedsStartupRecovery('Off',$false,'Off',$false,$false)) 'Healthy matching On/Off startup states were treated as interrupted.'

    $source=[Threading.Tasks.TaskCompletionSource[object]]::new()
    $pending=[HappSwitch.OperationState]::WaitWithin($source.Task,5)
    Assert (-not $pending.GetAwaiter().GetResult()) 'WaitWithin reported an incomplete operation as finished.'
    $source.SetResult([pscustomobject]@{Ok=$true})
    Assert ([HappSwitch.OperationState]::WaitWithin($source.Task,100).GetAwaiter().GetResult()) 'WaitWithin failed to report a completed operation.'
    $faulted=[Threading.Tasks.Task]::FromException([InvalidOperationException]::new('mock child/UAC failure'))
    Assert ([HappSwitch.OperationState]::WaitWithin($faulted,100).GetAwaiter().GetResult()) 'WaitWithin treated a completed faulted child/UAC task as still running.'
}
'PASS: UI lifecycle, UAC cancellation, missing and late results, stale record correlation, and recovery actions.'

$v4=[pscustomobject]@{RemoteAddress='203.0.113.17';RemotePort=443}
$v6=[pscustomobject]@{RemoteAddress='2001:db8::17';RemotePort=8443}

# Optional LAN, Tailscale and qBittorrent exceptions are exercised only against
# mocked Windows inventory. These checks never query or modify the live firewall.
& {
    $mock=[pscustomobject]@{
        AdapterCalls=0;RouteCalls=0;AddressCalls=0;CimCalls=0;QBitCalls=0
        Adapters=@(
            [pscustomobject]@{Name='Ethernet';Status='Up';ifIndex=5},
            [pscustomobject]@{Name='Wi-Fi';Status='Up';ifIndex=9}
        )
        Routes=@(
            [pscustomobject]@{InterfaceIndex=5;DestinationPrefix='0.0.0.0/0';NextHop='10.0.0.1';RouteMetric=80;InterfaceMetric=10},
            [pscustomobject]@{InterfaceIndex=5;DestinationPrefix='10.0.0.0/24';NextHop='0.0.0.0';RouteMetric=256;InterfaceMetric=10},
            [pscustomobject]@{InterfaceIndex=5;DestinationPrefix='172.16.0.0/16';NextHop='172.16.0.1';RouteMetric=10;InterfaceMetric=10},
            [pscustomobject]@{InterfaceIndex=9;DestinationPrefix='0.0.0.0/0';NextHop='10.12.4.1';RouteMetric=10;InterfaceMetric=5},
            [pscustomobject]@{InterfaceIndex=9;DestinationPrefix='10.12.4.0/24';NextHop='0.0.0.0';RouteMetric=256;InterfaceMetric=5},
            [pscustomobject]@{InterfaceIndex=10;DestinationPrefix='0.0.0.0/0';NextHop='100.100.100.100';RouteMetric=0;InterfaceMetric=1}
        )
        Addresses=@(
            [pscustomobject]@{InterfaceIndex=5;IPAddress='10.0.0.40';PrefixLength=24},
            [pscustomobject]@{InterfaceIndex=5;IPAddress='172.16.4.7';PrefixLength=16},
            [pscustomobject]@{InterfaceIndex=9;IPAddress='10.12.4.22';PrefixLength=24}
        )
        Service=[pscustomobject]@{PathName='"C:\Program Files\Tailscale\tailscaled.exe" service'}
        ExistingTailscalePath=$true;ServiceError=$false;TailscaleAdapter=$true
    }
    function Get-NetAdapter {
        param([switch]$Physical,$Name,[switch]$IncludeHidden)
        $mock.AdapterCalls++
        if($Name){
            Assert ($Name -eq 'Tailscale' -and $IncludeHidden) 'Tailscale discovery checked the wrong interface.'
            if($mock.TailscaleAdapter){[pscustomobject]@{Name='Tailscale'}}
        }else{
            Assert $Physical 'LAN discovery did not request physical adapters.'
            $mock.Adapters
        }
    }
    function Get-NetRoute {param($AddressFamily) $mock.RouteCalls++;Assert ($AddressFamily -eq 'IPv4') 'LAN discovery queried non-IPv4 routes.';$mock.Routes}
    function Get-NetIPAddress {
        param($InterfaceIndex,$AddressFamily)
        $mock.AddressCalls++;Assert ($AddressFamily -eq 'IPv4') 'LAN discovery queried non-IPv4 addresses.'
        $mock.Addresses | Where-Object InterfaceIndex -eq $InterfaceIndex
    }
    function Get-CimInstance {
        param($ClassName,$Filter,$ErrorAction)
        $mock.CimCalls++
        Assert ($ClassName -eq 'Win32_Service' -and $Filter -eq "Name = 'Tailscale'") 'Tailscale lookup used a broad or incorrect service query.'
        if($mock.ServiceError){throw 'mock service lookup failed'}
        $mock.Service
    }
    function Test-Path {
        param($LiteralPath,$PathType)
        Assert ($PathType -eq 'Leaf') 'Tailscale binary check did not require a file.'
        return ($mock.ExistingTailscalePath -and $LiteralPath -eq 'C:\Program Files\Tailscale\tailscaled.exe')
    }
    function Get-QBitExe {param([switch]$All) $mock.QBitCalls++;Assert $All 'qBittorrent discovery did not request all active instances.';@('C:\Apps\qBittorrent\qbittorrent.exe')}

    $lan=Get-GuardLanScope
    Assert ($lan.InterfaceAlias -eq 'Wi-Fi' -and @($lan.LocalAddresses) -contains '10.12.4.22') 'The lowest-metric physical default interface or local address was not selected.'
    Assert (@($lan.RemoteAddresses) -contains '10.12.4.2-10.12.4.254' -and
        @($lan.RemoteAddresses | Where-Object {$_ -match '\.0(?:/|$)|\.255(?:-|$)' }).Count -eq 0) 'LAN host range did not exclude network and broadcast addresses.'
    Assert (@($lan.RemoteAddresses | Where-Object {$_ -like '172.16.*'}).Count -eq 0) 'A non-on-link private route was included as LAN scope.'
    $ts=Get-TailscaleServicePath
    Assert ($ts -eq 'C:\Program Files\Tailscale\tailscaled.exe') 'Quoted Tailscale service path was not resolved.'
    $mock.Service=[pscustomobject]@{PathName='C:\Program Files\Tailscale\tailscaled.exe service --state=state.db'}
    Assert ((Get-TailscaleServicePath) -eq 'C:\Program Files\Tailscale\tailscaled.exe') 'Unquoted absolute Tailscale service path was not resolved.'
    $mock.Service=$null
    Assert (-not (Get-TailscaleServicePath)) 'A missing Tailscale service did not cleanly skip the exception.'
    $mock.Service=[pscustomobject]@{PathName='-bad command line'}
    Assert (-not (Get-TailscaleServicePath)) 'A malformed Tailscale service path was accepted.'
    $mock.ServiceError=$true
    Assert (-not (Get-TailscaleServicePath)) 'An unavailable Tailscale service did not cleanly skip the exception.'

    $disabled=Get-GuardExceptions ([pscustomobject]@{AllowLocalNetwork=$false;AllowTailscale=$false})
    Assert (-not $disabled.Lan -and -not $disabled.TailscaleProgram -and @($disabled.QBitPrograms).Count -eq 0) 'Disabled exception toggles retained discovered rules.'
    Assert ($mock.AdapterCalls -eq 1 -and $mock.CimCalls -eq 5) 'Disabled toggles triggered additional LAN or Tailscale discovery.'
    $mock.ServiceError=$false
    $mock.Service=$null
    $noService=Get-GuardExceptions ([pscustomobject]@{AllowLocalNetwork=$false;AllowTailscale=$true})
    Assert (@(New-GuardRules @($v4) $false $noService).Count -eq 3) 'An absent Tailscale service generated extra rules.'
    $mock.Service=[pscustomobject]@{PathName='"C:\Program Files\Tailscale\tailscaled.exe" service'}
    $enabled=Get-GuardExceptions ([pscustomobject]@{AllowLocalNetwork=$true;AllowTailscale=$true})
    Assert ($enabled.AllowLocalNetwork -and $enabled.AllowTailscale -and $enabled.Lan.InterfaceAlias -eq 'Wi-Fi' -and
        $enabled.TailscaleProgram -eq 'C:\Program Files\Tailscale\tailscaled.exe' -and $enabled.TailscaleOverlay -and
        $enabled.QBitPrograms.Count -eq 1) 'Enabled exception discovery did not return settings, LAN, Tailscale and qBittorrent data.'
    $mock.TailscaleAdapter=$false
    $noOverlay=Get-GuardExceptions ([pscustomobject]@{AllowLocalNetwork=$false;AllowTailscale=$true})
    $transportOnly=@(New-GuardRules @($v4) $false $noOverlay)
    Assert (@($transportOnly | Where-Object Name -like '*TailscaleTransport*').Count -eq 2 -and
        -not @($transportOnly | Where-Object InterfaceAlias -eq 'Tailscale').Count) 'An absent interface prevented Tailscale startup or produced overlay rules.'
    $mock.TailscaleAdapter=$true
    $defaults=Get-GuardExceptions ([pscustomobject]@{})
    Assert ($defaults.AllowLocalNetwork -and $defaults.AllowTailscale) 'Missing exception settings did not default to enabled.'
    $mock.Routes+=@([pscustomobject]@{InterfaceIndex=9;DestinationPrefix='0.0.0.0/0';NextHop='10.12.4.55';RouteMetric=20;InterfaceMetric=5})
    $split=Get-GuardLanScope
    Assert (($split.RemoteAddresses -join ',') -eq '10.12.4.2-10.12.4.54,10.12.4.56-10.12.4.254') 'A second gateway inside the LAN was not excluded.'

    $exceptions=[pscustomobject]@{
        AllowLocalNetwork=$true;AllowTailscale=$true;Lan=$lan
        TailscaleProgram='C:\Program Files\Tailscale\tailscaled.exe';TailscaleOverlay=$true
        QBitPrograms=@('C:\Apps\qBittorrent\qbittorrent.exe')
    }
    $new=@(New-GuardRules @($v4,$v6) $true $exceptions)
    $qbit=@($new | Where-Object Name -like '*QBitExceptionBlock*')
    Assert ($qbit.Count -eq 1 -and $qbit[0].Name -like '*QBitExceptionBlock0' -and $qbit[0].Action -eq 'Block' -and
        $qbit[0].Program -eq 'C:\Apps\qBittorrent\qbittorrent.exe' -and
        (@($qbit[0].InterfaceAlias) -join ',') -eq 'Wi-Fi,Tailscale') 'qBittorrent exception block or its active interface scope was malformed.'
    Assert (@($new | Where-Object Name -like '*Lan').Count -gt 0 -and @($new | Where-Object Name -like '*LanMDNS').Count -gt 0 -and
        @($new | Where-Object Name -like '*LanSSDP').Count -gt 0) 'LAN, mDNS or SSDP rule family was incomplete.'
    Assert (@($new | Where-Object {$_.Name -like '*TailscaleTransportTCP' -and $_.Program -eq $exceptions.TailscaleProgram -and $_.Protocol -eq 'TCP' -and $_.RemotePort -eq 443}).Count -eq 1 -and
        @($new | Where-Object {$_.Name -like '*TailscaleTransportUDP' -and $_.Program -eq $exceptions.TailscaleProgram -and $_.Protocol -eq 'UDP' -and ($_.RemotePort -join ',') -eq '1-52,54-852,854-65535'}).Count -eq 1 -and
        @($new | Where-Object {$_.Name -like '*TailscaleGatewayBlock' -and $_.Program -eq $exceptions.TailscaleProgram -and $_.Action -eq 'Block' -and $_.RemoteAddress -eq 'DefaultGateway'}).Count -eq 1 -and
        @($new | Where-Object {$_.Name -like '*TailscaleOverlay' -and $_.InterfaceAlias -eq 'Tailscale' -and $_.LocalAddress -eq '100.64.0.0/10' -and $_.RemoteAddress -eq '100.64.0.0/10'}).Count -eq 1) 'Tailscale transport or overlay rules were not tightly scoped.'
    Assert (@($new | Where-Object {$_.Name -like '*LanDNS*' -and $_.Action -eq 'Block' -and $_.Protocol -in @('TCP','UDP') -and ($_.RemotePort -join ',') -eq '53,853' -and $_.InterfaceAlias -eq 'Wi-Fi' -and $_.LocalAddress -eq '10.12.4.22'}).Count -eq 2 -and
        @($new | Where-Object {$_.Name -like '*TailscaleDNS*' -and $_.Action -eq 'Block' -and $_.Protocol -in @('TCP','UDP') -and ($_.RemotePort -join ',') -eq '53,853' -and $_.InterfaceAlias -eq 'Tailscale' -and $_.LocalAddress -eq '100.64.0.0/10' -and $_.RemoteAddress -eq '100.64.0.0/10'}).Count -eq 2) 'DNS leak blocks did not cover LAN and overlay interfaces.'
    $offRules=@(New-GuardRules @($v4,$v6) $true $disabled)
    Assert (@($offRules | Where-Object {$_.Name -match 'Lan|Tailscale|QBitException'}).Count -eq 0) 'Disabled exception toggles still generated optional rules.'

    function Get-NetFirewallApplicationFilter {process{$_}}
    function Get-NetFirewallServiceFilter {process{$_}}
    function Get-NetFirewallPortFilter {process{$_}}
    function Get-NetFirewallInterfaceFilter {process{$_}}
    function Get-NetFirewallInterfaceTypeFilter {process{$_}}
    function Get-NetFirewallAddressFilter {process{$_}}
    $profiles=@('Domain','Private','Public' | ForEach-Object {[pscustomobject]@{Name=$_;Enabled='True';DefaultOutboundAction='Block';AllowLocalFirewallRules='True'}})
    $policyState=[pscustomobject]@{Active=$true;Schema=2;Endpoints=@($v4,$v6);Exceptions=$exceptions}
    $policyRules=@($new | ForEach-Object {
        $fields=$_.Clone();$fields.Group=$script:GuardGroup;$fields.Profile='Any';$fields.Enabled='True';$fields.Direction='Outbound'
        if(-not $fields.Action){$fields.Action='Allow'}
        $fields.PolicyStoreSourceType='Local';[pscustomobject]$fields
    })
    Assert (Test-GuardPolicy $policyState $profiles $policyRules) 'A valid policy with required qBittorrent blocking was rejected.'
    $withoutQBit=@($policyRules | Where-Object Name -notlike '*QBitExceptionBlock*')
    Assert (-not (Test-GuardPolicy $policyState $profiles $withoutQBit)) 'A missing required qBittorrent block was accepted.'
    $modifiedQBit=@($policyRules | ForEach-Object {$copy=$_.PSObject.Copy();if($copy.Name -like '*QBitExceptionBlock*'){$copy.Action='Allow'};$copy})
    Assert (-not (Test-GuardPolicy $policyState $profiles $modifiedQBit)) 'A modified qBittorrent block action was accepted.'
}
'PASS: mocked LAN scope, Tailscale service resolution, exception toggles and policy-verified scoped qBittorrent rules.'

$specs=@(New-GuardRules @($v4,$v6))
Assert ($specs.Count -eq 5) 'Unexpected rule count.'
Assert ($specs[0].InterfaceAlias -ceq 'happ-tun' -and -not $specs[0].Program) 'Tunnel rule was not scoped to the adapter.'
Assert ($specs[1].Service -eq 'Dhcp' -and $specs[1].Program -like '*\svchost.exe' -and $specs[1].LocalPort -eq 68 -and $specs[1].RemotePort -eq 67) 'DHCP rule was not scoped.'
Assert ($specs[2].RemoteAddress -eq '1.1.1.1' -and $specs[2].RemotePort -eq 443 -and $specs[2].Program -eq $script:HappExe) 'Bootstrap rule was not scoped.'
Assert ($specs[3].Program -eq $script:XrayExe -and $specs[3].Protocol -eq 'TCP' -and $specs[3].RemoteAddress -eq $v4.RemoteAddress) 'Xray IPv4 rule was not scoped.'
Assert ($specs[4].RemoteAddress -eq $v6.RemoteAddress -and $specs[4].RemotePort -eq 8443) 'Xray IPv6 rule was not scoped.'
$withoutBootstrap=@(New-GuardRules @($v4,$v6) $false)
Assert ($withoutBootstrap.Count -eq 4 -and -not @($withoutBootstrap | Where-Object Program -eq $script:HappExe).Count) 'An unused bootstrap exception was retained.'
$refused=$false
try{$null=New-GuardRules @([pscustomobject]@{RemoteAddress='::1';RemotePort=443})}catch{$refused=$true}
Assert $refused 'The rule generator accepted a loopback endpoint.'
Assert (Compare-FirewallField '203.0.113.17/32' '203.0.113.17' -Address) 'Host mask comparison failed.'
Assert (Compare-FirewallField '100.64.0.0/255.192.0.0' '100.64.0.0/10' -Address) 'Tailscale subnet mask comparison failed.'
Assert (Compare-FirewallField '2001:0db8:0:0::17/128' '2001:db8::17' -Address) 'IPv6 host mask comparison failed.'
Assert (-not (Compare-FirewallField '2001:db8::/32' '2001:db8::' -Address)) 'Broad IPv6 range was treated as a single host.'

& {
    function Get-NetFirewallApplicationFilter { process{$_} }
    function Get-NetFirewallServiceFilter { process{$_} }
    function Get-NetFirewallPortFilter { process{$_} }
    function Get-NetFirewallInterfaceFilter { process{$_} }
    function Get-NetFirewallInterfaceTypeFilter { process{$_} }
    function Get-NetFirewallAddressFilter { process{$_} }
    $rules=@($specs | ForEach-Object {
        $fields=$_.Clone()
        $fields.Group=$script:GuardGroup
        $fields.Profile='Any'
        $fields.Enabled='True'
        $fields.Direction='Outbound'
        $fields.Action='Allow'
        $fields.PolicyStoreSourceType='Local'
        [pscustomobject]$fields
    })
    $profiles=@('Domain','Private','Public' | ForEach-Object {
        [pscustomobject]@{Name=$_;Enabled='True';DefaultOutboundAction='Block';AllowLocalFirewallRules='True'}
    })
    $state=[pscustomobject]@{Active=$true;Schema=2;Endpoints=@($v4,$v6)}
    Assert (Test-GuardPolicy $state $profiles $rules) 'Valid fixture policy was rejected.'
    $state | Add-Member -NotePropertyName BootstrapDoH -NotePropertyValue $false
    Assert (Test-GuardPolicy $state $profiles ($rules | Where-Object Program -ne $script:HappExe)) 'A policy with bootstrap disabled was rejected.'
    Assert (-not (Test-GuardPolicy $state $profiles $rules)) 'A redundant bootstrap rule was accepted.'
    $state.PSObject.Properties.Remove('BootstrapDoH')
    Assert (-not (Test-GuardPolicy $state $profiles ($rules+@($rules[0])))) 'Extra allow rule accepted.'
    Assert (-not (Test-GuardPolicy $state $profiles $rules[1..4])) 'Missing tunnel rule accepted.'
    $rules[0].InterfaceAlias='Any'
    Assert (-not (Test-GuardPolicy $state $profiles $rules)) 'Broadened tunnel scope accepted.'
    $mismatch=Get-GuardPolicyFinding $state $profiles $rules
    Assert ($mismatch.Code -eq 'GuardRules' -and ($mismatch.Details -join '') -like '*InterfaceAlias*') 'The rejected interface filter was omitted from diagnostics.'
    $rules[0].InterfaceAlias='happ-tun'
    $profiles[1].DefaultOutboundAction='Allow'
    Assert (-not (Test-GuardPolicy $state $profiles $rules)) 'Open firewall profile accepted.'
    $profiles[1].DefaultOutboundAction='Block'
    $profiles[1] | Add-Member -NotePropertyName DisabledInterfaceAliases -NotePropertyValue @('Tailscale')
    Assert ((Get-GuardPolicyFinding $state $profiles $rules).Code -eq 'FirewallProfiles') 'Firewall-disabled adapters were accepted.'
}
'PASS: rule generation and policy validation (IPv4, IPv6, qualifiers, extra/missing rules, profile precedence).'

& {
    function Get-NetFirewallApplicationFilter {process{[pscustomobject]@{Program=$_.Program}}}
    function Get-NetFirewallServiceFilter {process{$_}}
    function Get-NetFirewallPortFilter {process{$_}}
    function Get-NetFirewallInterfaceFilter {process{$_}}
    function Get-NetFirewallInterfaceTypeFilter {process{$_}}
    function Get-NetFirewallAddressFilter {process{$_}}
    $profiles=@('Domain','Private','Public' | ForEach-Object {[pscustomobject]@{Name=$_;Enabled='True';DefaultOutboundAction='Block';AllowLocalFirewallRules='True'}})
    $state=[pscustomobject]@{Active=$true;Schema=2;Endpoints=@($v4);BootstrapDoH=$false;BlockTransitionTunnels=$true}
    $specs=@(New-GuardRules @($v4) $false $null -BlockTransitionTunnels)
    $transition=@($specs | Where-Object Name -like '*Transition*')
    Assert ($transition.Count -eq 4 -and @($transition | Where-Object Action -ne 'Block').Count -eq 0 -and
        @($transition | Where-Object {$_.Name -like '*TransitionProtocol41' -and $_.Protocol -eq '41'}).Count -eq 1 -and
        @($transition | Where-Object {$_.Name -like '*TransitionTeredoServer' -and $_.Program -eq 'System' -and $_.RemotePort -eq '3544'}).Count -eq 1 -and
        @($transition | Where-Object {$_.Name -like '*TransitionIPHelperTCP' -and $_.Service -eq 'iphlpsvc' -and $_.Protocol -eq 'TCP'}).Count -eq 1 -and
        @($transition | Where-Object {$_.Name -like '*TransitionIPHelperUDP' -and $_.Service -eq 'iphlpsvc' -and $_.Protocol -eq 'UDP'}).Count -eq 1) 'Versioned transition tunnel block rules were incomplete or broadened.'
    $rules=@($specs | ForEach-Object {$fields=$_.Clone();$fields.Group=$script:GuardGroup;$fields.Profile='Any';$fields.Enabled='True';$fields.Direction='Outbound';if(-not $fields.Action){$fields.Action='Allow'};$fields.PolicyStoreSourceType='Local';[pscustomobject]$fields})
    Assert (Test-GuardPolicy $state $profiles $rules) 'A complete transition-block policy was rejected.'
    Assert (-not (Test-GuardPolicy $state $profiles @($rules | Where-Object Name -notlike '*TransitionIPHelperUDP'))) 'A missing required versioned transition block was accepted.'
    $modified=@($rules | ForEach-Object {$copy=$_.PSObject.Copy();if($copy.Name -like '*TransitionProtocol41'){$copy.Action='Allow'};$copy})
    $finding=Get-GuardPolicyFinding $state $profiles $modified
    Assert ($finding.Code -eq 'UnexpectedAllow' -and
        ($finding.Details -join ' ') -like '*Happ Guard: block 6to4 and ISATAP*' -and
        ($finding.Details -join ' ') -like '*Group=Happ VPN Guard*' -and ($finding.Details -join ' ') -like '*Program=Any*' -and
        ($finding.Details -join ' ') -like '*Name=CodexHappGuard-TransitionProtocol41*' -and ($finding.Details -join ' ') -like '*Store=Local*') 'Transition block modification diagnostics omitted the policy rule identity or program.'
}
'PASS: versioned transition block specs, required-policy validation, and actionable policy identity diagnostics.'

& {
    $overlays=@('Tailscale','ZeroTier One','Radmin VPN' | ForEach-Object {
        [pscustomobject]@{Name=$_+'-out';DisplayName=$_;Direction='Outbound';Action='Allow';Enabled='True';PolicyStoreSourceType='Local';Group=$_}
    })
    $inbound=[pscustomobject]@{Name='MediaServer-Inbound';Direction='Inbound';Action='Allow';Enabled='True';Group='Tailscale'}
    $managed=[pscustomobject]@{Name='domain-allow';Direction='Outbound';Action='Allow';Enabled='True';PolicyStoreSourceType='GroupPolicy';Group='Domain'}
    $mockLocal=[Collections.Generic.List[object]]::new()
    foreach($rule in ($overlays+@($inbound))){$mockLocal.Add($rule)}
    $state=[pscustomobject]@{Schema=2;Active=$true;Endpoints=@($v4);DisabledAllowRules=@('previously-disabled')}
    $profiles=@('Domain','Private','Public' | ForEach-Object {
        [pscustomobject]@{Name=$_;Enabled='True';DefaultOutboundAction='Block';AllowLocalFirewallRules='True'}
    })
    $journal=[Collections.Generic.List[string]]::new()
    function Get-FirewallRules {
        param($Store) Assert ($Store -eq 'PersistentStore') 'Local quarantine read the wrong policy store.'
        $mockLocal
    }
    function Write-Json {param($Path,$Value) $journal.Add(($Value.DisabledAllowRules -join ','))}
    function Get-NetFirewallApplicationFilter {process{$_}}
    function Disable-NetFirewallRule {
        process {
            Assert ($journal[$journal.Count-1] -like ('*'+$_.Name+'*')) 'Rule was changed before the journal write.'
            $_.Enabled='False'
        }
    }
    $extra=Get-GuardPolicyFinding $state $profiles (Get-OutboundAllows ($overlays+@($inbound)))
    Assert ($extra.Code -eq 'UnexpectedAllow' -and $extra.Details.Count -eq 3 -and $extra.Reason -like '*исходящие разрешения*') 'Overlay allows were omitted or an inbound rule was misclassified.'
    Assert (@(Get-UnmanagedGuardAllows ($overlays+@($inbound,$managed)) ($overlays+@($inbound,$managed))).Name -eq 'domain-allow') 'Group Policy was accepted as a mutable local rule.'
    Disable-GuardLocalAllows $state
    Assert (@(Get-OutboundAllows $mockLocal).Count -eq 0 -and $inbound.Enabled -eq 'True') 'Quarantine did not disable every local outbound allow, or it touched inbound.'
    $late=@('Teredo','6to4','IP-HTTPS','ISATAP' | ForEach-Object {
        [pscustomobject]@{Name=$_+'-recreated';DisplayName=$_;Direction='Outbound';Action='Allow';Enabled='True';Group='Core Networking';Program='System';PolicyStoreSourceType='Local'}
    })
    foreach($rule in $late){$mockLocal.Add($rule)}
    function Get-TunnelAdapter {}
    function Sync-GuardTunnelBinding {param($State) }
    function Start-Sleep {param($Seconds) Assert ($Seconds -eq 2) 'Unexpected settle delay.'}
    function Get-LiveGuardPolicy {
        param($State)
        $extra=@(Get-OutboundAllows $mockLocal | ForEach-Object {Format-PolicyRule $_})
        if($extra.Count){New-GuardFinding 'UnexpectedAllow' 'Новое исходящее разрешение.' $extra}
    }
    $samples=[Collections.Generic.List[object]]::new()
    $finding=Wait-GuardPolicy $state $samples
    Assert (-not $finding -and $samples.Count -eq 2 -and $samples[0].Finding.Code -eq 'UnexpectedAllow' -and
        ($samples[0].Finding.Details -join ' ') -like '*Teredo*Group=Core Networking*Program=System*') 'On did not identify the transition allows before quarantining them.'
    Assert (@($late | Where-Object Enabled -ne 'False').Count -eq 0 -and $journal.Count -eq 2 -and $state.DisabledAllowRules.Count -eq 8) 'Late transition rules were not journaled and neutralized.'
}
'PASS: overlay and late transition allows are journaled and disabled, unrelated inbound survives, and GPO allows are rejected.'

& {
    $mock=[pscustomobject]@{Entries=@();Fail=$false}
    function Get-DnsClientNrptPolicy {
        param([switch]$Effective)
        Assert $Effective 'DNS check did not request policy Windows actually applies.'
        if($mock.Fail){throw 'mock NRPT access denied'}
        $mock.Entries
    }
    $mock.Entries=@([pscustomobject]@{Namespace='.corp.test';NameServers=@()})
    Assert (-not (Get-ForeignDnsFinding)) 'An NRPT entry without alternate DNS servers was treated as a redirect.'
    $mock.Entries=@(
        [pscustomobject]@{Namespace='.';NameServers='10.4.3.2; 10.4.3.3'},
        [pscustomobject]@{Namespace='.tailnet.ts.net';NameServers=@('100.100.100.100')}
    )
    $finding=Get-ForeignDnsFinding
    Assert ($finding.Code -eq 'MagicDns' -and $finding.Reason -like '*MagicDNS перехватывает DNS*' -and
        $finding.Reason -like '*tailscale set --accept-dns=false*' -and $finding.Details[0] -like '*.tailnet.ts.net*') 'MagicDNS diagnosis or Russian fix hint missing.'
    $mock.Entries[1].NameServers='fd7a:115c:a1e0:0:0:0:0:53'
    Assert ((Get-ForeignDnsFinding).Code -eq 'MagicDns') 'Quad100 IPv6 was not recognized.'
    $mock.Entries=@($mock.Entries[0])
    Assert ((Get-ForeignDnsFinding).Code -eq 'ForeignNrpt') 'A foreign DNS resolver escaped detection.'
    $mock.Entries=@([pscustomobject]@{Namespace='.corp.test';DirectAccessEnabled=$true;DirectAccessDnsServers=@('2001:db8::53')})
    Assert ((Get-ForeignDnsFinding).Code -eq 'ForeignNrpt') 'DirectAccess DNS redirection was missed.'
    $mock.Fail=$true
    Assert ((Get-ForeignDnsFinding).Code -eq 'NrptUnavailable') 'Inaccessible NRPT was treated as clear.'
}
'PASS: effective NRPT detection, IPv4/IPv6 MagicDNS, and Russian remediation.'

& {
    $adapters=@('Tailscale','ZeroTier One','Radmin VPN','happ-tun' | ForEach-Object {
        [pscustomobject]@{Name=$_;Status='Up';ifIndex=18;InterfaceGuid=[guid]::NewGuid()}
    })
    $tun=$adapters[3]
    $mock=[pscustomobject]@{RouteIndex=18;Writes=0;Updates=0;RouteChecks=0;RouteFailures=0;Sleeps=0;AdapterMisses=0;InterfaceErrors=0;Creates=0;Owned=$null}
    $owned=[pscustomobject]@{Name=$script:GuardPrefix+'Tunnel';Group=$script:GuardGroup;Direction='Outbound';Action='Allow';Enabled='True'}
    $state=[pscustomobject]@{TunnelInterfaceGuid=[string]$tun.InterfaceGuid}
    function Get-NetAdapter {param([switch]$IncludeHidden) $adapters}
    function Get-NetRoute {param($AddressFamily) [pscustomobject]@{InterfaceAlias='happ-tun';InterfaceIndex=$mock.RouteIndex;DestinationPrefix='0.0.0.0/0'}}
    function Get-FirewallRules {param($Store) $owned}
    function Set-NetFirewallRule {
        [CmdletBinding()]
        param($PolicyStore,$Name,$InterfaceAlias)
        Assert ($PolicyStore -eq 'PersistentStore' -and $Name -eq $owned.Name -and $InterfaceAlias -ceq $tun.Name) 'Rebinding broadened the policy.'
        $mock.Updates++
    }
    function Write-Json {param($Path,$Value) $mock.Writes++}
    Assert (@(Get-TunnelAdapter).Count -eq 1 -and (Test-TunnelRoute)) 'The overlay adapters interfered with choosing happ-tun.'
    $tun.ifIndex=29
    Assert (-not (Test-TunnelRoute)) 'A stale route from the old interface index was accepted.'
    $mock.RouteIndex=29
    Assert ((Test-TunnelRoute) -and (New-GuardRules @($v4) $false)[0].InterfaceAlias -ceq 'happ-tun') 'A changed index broke the alias-scoped rule.'
    $mock.RouteChecks=0;$mock.RouteFailures=1;$mock.Sleeps=0;$mock.AdapterMisses=0;$mock.InterfaceErrors=0;$mock.Creates=0
    function Get-TunnelAdapter {if($mock.AdapterMisses -gt 0){$mock.AdapterMisses--;return};$tun}
    function Test-TunnelRoute {
        param($Adapter)
        Assert ($Adapter -and $Adapter.ifIndex -eq $tun.ifIndex) 'Tunnel route validation did not use the sampled adapter.'
        $mock.RouteChecks++
        if($mock.RouteFailures -gt 0){$mock.RouteFailures--;return $false}
        $true
    }
    function Get-NetFirewallApplicationFilter {process{$_}}
    function Get-NetFirewallServiceFilter {process{$_}}
    function Get-NetFirewallPortFilter {process{$_}}
    function Get-NetFirewallInterfaceFilter {process{$_}}
    function Get-NetFirewallInterfaceTypeFilter {process{$_}}
    function Get-NetFirewallAddressFilter {process{$_}}
    function Start-Sleep {param($Seconds) Assert ($Seconds -eq 1) 'Tunnel stabilization used the wrong retry interval.';$mock.Sleeps++}
    Sync-GuardTunnelBinding $state
    Assert ($mock.RouteChecks -eq 2 -and $mock.Sleeps -eq 1 -and $mock.Updates -eq 0 -and $mock.Writes -eq 0) 'Tunnel synchronization did not wait for a stable existing route.'
    $tun.InterfaceGuid=[guid]::NewGuid()
    $mock.InterfaceErrors=1;$mock.AdapterMisses=1
    function Set-NetFirewallRule {
        param($PolicyStore,$Name,$InterfaceAlias)
        Assert ($PolicyStore -eq 'PersistentStore' -and $Name -eq $owned.Name -and $InterfaceAlias -ceq $tun.Name) 'Rebinding broadened the policy.'
        if($mock.InterfaceErrors -gt 0){$mock.InterfaceErrors--;throw 'The specified interface was not found.'}
        $mock.Updates++
    }
    Sync-GuardTunnelBinding $state
    Assert ($mock.Updates -eq 1 -and $mock.Writes -eq 1 -and $mock.Sleeps -eq 3 -and $state.TunnelInterfaceGuid -eq [string]$tun.InterfaceGuid) 'An empty adapter sample or known transient bind error was not retried to a stable binding.'
    $owned=$null
    $mock.Owned=$null
    $spec=@{Name=$script:GuardPrefix+'Tunnel';InterfaceAlias='happ-tun'}
    $common=@{DisplayName='Happ Guard tunnel';Direction='Outbound';Action='Allow'}
    function Get-FirewallRules {param($Store) $mock.Owned}
    function New-NetFirewallRule {
        [CmdletBinding()]
        param($Name,$InterfaceAlias,$DisplayName,$Direction,$Action)
        Assert ($Name -eq $spec.Name -and $InterfaceAlias -eq 'happ-tun' -and $Direction -eq 'Outbound' -and $Action -eq 'Allow') 'Tunnel creation did not apply the supplied rule spec and common qualifiers.'
        $mock.Creates++
        $mock.Owned=[pscustomobject]@{Name=$Name;Group=$script:GuardGroup;Direction=$Direction;Action=$Action;Enabled='True'}
    }
    $tun.InterfaceGuid=[guid]::NewGuid()
    Sync-GuardTunnelBinding $state -Spec $spec -Common $common
    Assert ($mock.Creates -eq 1 -and $mock.Writes -eq 2 -and $state.TunnelInterfaceGuid -eq [string]$tun.InterfaceGuid) 'A missing tunnel rule was not created before its interface GUID was journaled.'
    $mock.AdapterMisses=20;$mock.Sleeps=0
    $unstable=$false
    try{Sync-GuardTunnelBinding $state}catch{$unstable=$_.Exception.Data['GuardFinding'].Code -eq 'TunnelUnstable'}
    Assert ($unstable -and $mock.Sleeps -eq 15) 'Tunnel synchronization did not return the structured timeout after 16 samples.'
}
'PASS: adapter-specific route stabilization, transient rebind retry, creation, journaling order and structured timeout.'

& {
    $mock=[pscustomobject]@{Samples=0;Waits=0;Probes=0;ReadyAfter=3;ForeignDns=$false;ExtraAllow=$false
        ChangeDuringDns=$false;HttpsReady=$true;ProbeTimeouts=[Collections.Generic.List[int]]::new()}
    $state=[pscustomobject]@{Active=$true;Id='mock-guard';TunnelInterfaceGuid='interface'}
    $session=[pscustomobject]@{Id=$state.Id;Phase='On';DnsVariant='TunneledDns'}
    function Read-Json {param($Path) if($Path -eq $script:StateFile){$state}else{$session}}
    function Get-FirewallRules {param($Store) [pscustomobject]@{Group=$script:GuardGroup}}
    function Get-Service {param($Name) [pscustomobject]@{Status='Running'}}
    function Get-HappTunnelHealth {
        $mock.Samples++
        [pscustomobject]@{AdapterUp=$true;DefaultRoute=($mock.Samples -ge $mock.ReadyAfter);InterfaceGuid='interface'
            Xray=1;SingBox=1;ConfigDns='Proxy';ProcessCount=2}
    }
    function Get-LiveGuardPolicy {
        param($State)
        if($mock.ExtraAllow){New-GuardFinding 'UnexpectedAllow' 'Лишнее исходящее правило.'}
    }
    function Get-DnsClientNrptPolicy {
        param([switch]$Effective)
        if($mock.ForeignDns){[pscustomobject]@{Namespace='.';NameServers='100.100.100.100'}}
    }
    function Invoke-IPProbe {
        param([switch]$AlternateIPv4,[int]$TimeoutSeconds=5)
        $mock.Probes++;$mock.ProbeTimeouts.Add($TimeoutSeconds)
        [pscustomobject]@{Valid=$mock.HttpsReady}
    }
    function Test-HappFreshDns {param([long]$DeadlineUtcTicks) if($mock.ChangeDuringDns){$mock.ExtraAllow=$true};$true}
    function Get-QBitStatus {param($GuardVerified) [pscustomobject]@{TunnelOnly=$GuardVerified}}
    function Start-Sleep {param($Seconds,$Milliseconds) Assert ($Seconds -eq 2 -or $Milliseconds -in (1..2000)) 'Unexpected settle delay.'; $mock.Waits++}
    $status=Wait-LiveStatus
    Assert ($status.Mode -eq 'On' -and $mock.Samples -eq 3 -and $mock.Waits -eq 2 -and $mock.Probes -eq 1) 'Retry did not recover a verified transient route failure.'
    $mock.Samples=0;$mock.Waits=0;$mock.Probes=0;$mock.ReadyAfter=9
    $status=Wait-LiveStatus
    Assert ($status.Mode -eq 'Attention' -and $status.Guard -and $status.ReasonCode -eq 'TunnelRoute' -and
        $status.Reason -like '*маршрут IPv4*' -and [DateTimeOffset]::Parse($status.Time) -and $mock.Probes -eq 0 -and $mock.Waits -eq 7) 'Persistent Attention was not timestamped and actionable.'
    $mock.ReadyAfter=0;$mock.ForeignDns=$true
    $status=Wait-LiveStatus
    Assert ($status.Mode -eq 'Attention' -and $status.Guard -and -not $status.Dns -and $status.ReasonCode -eq 'MagicDns' -and $mock.Probes -eq 0) 'MagicDNS was displayed as On or probed while the check was unresolved.'
    $mock.ExtraAllow=$true
    $status=Wait-LiveStatus
    Assert ($status.Mode -eq 'Attention' -and -not $status.Guard -and $status.ReasonCode -eq 'UnexpectedAllow' -and
        ($status.ReasonDetails -join ' ') -like '*MagicDNS*' -and $mock.Probes -eq 0) 'Simultaneous firewall and DNS problems were not reported together.'
    $mock.ExtraAllow=$false;$mock.ForeignDns=$false;$state.TunnelInterfaceGuid='old-interface'
    $status=Wait-LiveStatus
    Assert ($status.Mode -eq 'Attention' -and $status.ReasonCode -eq 'TunnelRecreated' -and $status.Reason -like '*Выключить*' -and $mock.Probes -eq 0) 'A new GUID outside setup was reported as an active, verified binding.'
    $state.TunnelInterfaceGuid='interface';$mock.ChangeDuringDns=$true
    $status=Get-LiveStatus
    Assert ($status.Mode -eq 'Attention' -and -not $status.Guard -and $status.ReasonCode -eq 'UnexpectedAllow') 'An outbound allow added during DNS probing was published as On.'

    $mock.ChangeDuringDns=$false;$mock.ExtraAllow=$false;$mock.HttpsReady=$false;$mock.ProbeTimeouts.Clear()
    $samples=[Collections.Generic.List[object]]::new()
    $status=Wait-LiveStatus -DeadlineUtcTicks ([DateTime]::UtcNow.AddSeconds(4).Ticks) -OnSample {param($sample) $samples.Add($sample)}
    Assert ($samples.Count -gt 0 -and $samples[$samples.Count-1].ReasonCode -eq 'VpnHttps' -and
        $status.Mode -eq 'Attention' -and $status.ReasonCode -eq 'VpnHttps' -and $status.SessionId -eq $session.Id -and
        $mock.ProbeTimeouts.Count -gt 0 -and ($mock.ProbeTimeouts | Measure-Object -Maximum).Maximum -lt 5) 'The deadline did not limit HTTPS probes or retain the diagnosed failure.'
}
'PASS: status retries within its deadline, retains diagnosed failures, and detects firewall drift during probes.'

& {
    function Start-Sleep {param($Seconds)}
    function Get-HappProcesses { [pscustomobject]@{ExecutablePath=$script:HappExe} }
    $endpoints=@(Wait-GuardCheck {
        $core=@(Get-HappProcesses | Where-Object ExecutablePath -eq $script:XrayExe)
        if($core.Count -ne 1){return}
        [pscustomobject]@{RemoteAddress='203.0.113.17';RemotePort=443}
    } {param($sample) @($sample | Where-Object {$_}).Count -in (1..8)})
    Assert ($endpoints.Count -eq 0) 'A missing Xray core leaked a null endpoint past the narrow-list guard.'
}
'PASS: a missing Xray core yields an empty endpoint list, not a null element.'

$settings=Get-QBitSettings 'tunnel_123'
$before="[BitTorrent]"+[Environment]::NewLine+"Session\Interface=old"+[Environment]::NewLine+"Session\Other=keep"
$after=Merge-QBitIni $before $settings
Assert ($after.Contains('Session\Interface=tunnel_123') -and $after.Contains('Session\Other=keep')) 'INI merge changed an unrelated setting.'
Assert ($after -ceq (Merge-QBitIni $after $settings)) 'INI merge was not idempotent.'
Assert ($after.Contains('PortForwardingEnabled=false')) 'Current UPnP/NAT-PMP key missing.'

$temp=Join-Path ([IO.Path]::GetTempPath()) ('happ-switch-test-'+[guid]::NewGuid().ToString('N')+'.json')
try {
    Write-Json $temp @{Phase='Starting'}
    Write-Json $temp @{Phase='Off'}
    Assert ((Read-Json $temp).Phase -eq 'Off') 'Atomic journal replacement failed.'
} finally {[IO.File]::Delete($temp)}
'PASS: qBittorrent settings merge and atomic journal.'

$listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
try {
    $listener.Start()
    $port=$listener.LocalEndpoint.Port
    Assert (Test-DirectTCP '127.0.0.1' $port) 'TCP probe missed an open listener.'
} finally {$listener.Stop()}
Assert (-not (Test-DirectTCP '127.0.0.1' $port)) 'TCP probe reported a closed listener as open.'
'PASS: TCP probe positive and negative controls (loopback only).'

& {
    $script:StateFile=Join-Path ([IO.Path]::GetTempPath()) ('happ-recovery-test-'+[guid]::NewGuid().ToString('N')+'.json')
    $fixture=[pscustomobject]@{
        Active=$true;Id='owned-session';Endpoints=@($v4,$v6);BootstrapDoH=$true
        Profiles=@('Domain','Private','Public' | ForEach-Object {[pscustomobject]@{Name=$_;DefaultOutboundAction='Allow'}})
        DisabledAllowRules=@('restore-me')
    }
    $mockProfiles=@('Domain','Private','Public' | ForEach-Object {[pscustomobject]@{Name=$_;DefaultOutboundAction='Block'}})
    $ownedRules=@(New-GuardRules $fixture.Endpoints $fixture.BootstrapDoH | ForEach-Object {
        $fields=$_.Clone();$fields.Group=$script:GuardGroup;$fields.Profile='Any';$fields.Enabled='True';$fields.Direction='Outbound'
        if(-not $fields.Action){$fields.Action='Allow'}
        $fields.Description=''
        [pscustomobject]$fields
    })
    $mockRules=@(
        [pscustomobject]@{Name='restore-me';Group='original';Enabled='False';Direction='Outbound';Action='Allow'},
        [pscustomobject]@{Name='always-disabled';Group='original';Enabled='False';Direction='Outbound';Action='Allow'}
    )+$ownedRules
    $wrongSession=[pscustomobject]@{Id='old-session';Phase='Off'}
    function Read-Json {param($Path) if($Path -eq $script:SessionFile){$wrongSession}else{Microsoft.PowerShell.Utility\ConvertFrom-Json ([IO.File]::ReadAllText($Path))}}
    function Get-NetFirewallApplicationFilter {process{$_}}
    function Get-NetFirewallServiceFilter {process{$_}}
    function Get-NetFirewallPortFilter {process{$_}}
    function Get-NetFirewallInterfaceFilter {process{$_}}
    function Get-NetFirewallInterfaceTypeFilter {process{$_}}
    function Get-NetFirewallAddressFilter {process{$_}}
    function Get-FirewallRules {param($Store) $mockRules | Where-Object {-not $_.Removed}}
    function Set-NetFirewallProfile {
        param($PolicyStore,$Name,$DefaultOutboundAction)
        ($mockProfiles | Where-Object Name -eq $Name).DefaultOutboundAction=$DefaultOutboundAction
    }
    function Get-NetFirewallProfile {param($PolicyStore) $mockProfiles}
    function Enable-NetFirewallRule {process{$_.Enabled='True'}}
    function Remove-NetFirewallRule {process{$_ | Add-Member -NotePropertyName Removed -NotePropertyValue $true}}
    function Stop-Happ {throw 'Happ must not be stopped in the ownership refusal test.'}
    try {
        Write-Json $script:StateFile $fixture
        $refused=$false
        try{Restore-SwitchSession -BeforeRestore {throw 'Stopping phase changed before ownership check.'}}catch{$refused=$_.Exception.Message -like '*другая копия*'}
        Assert $refused 'A different saved session was allowed to restore this guard.'
        $ownedRules[0].Description='HappSwitchSession=foreign-session'
        $refused=$false
        try{Restore-GuardBackup $fixture}catch{$refused=$_.Exception.Message -match 'друг(ая|ой) копи'}
        Assert ($refused -and $fixture.Active -and $mockRules[0].Enabled -eq 'False' -and -not $ownedRules[0].Removed -and
            @($mockProfiles | Where-Object DefaultOutboundAction -ne 'Block').Count -eq 0) 'Foreign rules reached a firewall restore mutation.'
        $ownedRules[0].Description=''
        $ownedRules[0].InterfaceAlias='Ethernet'
        $refused=$false
        try{Restore-GuardBackup $fixture}catch{$refused=$_.Exception.Message -like '*другая копия*'}
        Assert $refused 'A legacy guard rule with different filters was accepted.'
        $ownedRules[0].InterfaceAlias=$script:TunnelAlias

        $ownedRules[0] | Add-Member NoteProperty Removed $true
        $refused=$false
        try{Assert-GuardOwnership $fixture | Out-Null}catch{$refused=$_.Exception.Message -like '*другая копия*'}
        Assert $refused 'An incomplete unmarked rule set was treated as proof of legacy ownership.'
        $ownedRules[0].PSObject.Properties.Remove('Removed')

        $marked=$fixture.PSObject.Copy()
        $marked | Add-Member NoteProperty RuleOwnerMarker ('HappSwitchSession='+$fixture.Id)
        $refused=$false
        try{Assert-GuardOwnership $marked | Out-Null}catch{$refused=$_.Exception.Message -like '*другая копия*'}
        Assert $refused 'Unmarked rules were accepted for a marked guard session.'
        foreach($rule in $ownedRules){$rule.Description=$marked.RuleOwnerMarker}
        $ownedRules[0] | Add-Member NoteProperty Removed $true
        Assert-GuardOwnership $marked $fixture.Id | Out-Null
        $ownedRules[0].PSObject.Properties.Remove('Removed')
        foreach($rule in $ownedRules){$rule.Description=''}
        Restore-GuardBackup $fixture
        Assert ((Read-Json $script:StateFile).Active -eq $false) 'An interrupted guard was not marked inactive after restore.'
        Assert ($mockRules[0].Enabled -eq 'True' -and $mockRules[1].Enabled -eq 'False' -and
            @($ownedRules | Where-Object {-not $_.Removed}).Count -eq 0) 'Incorrect rule restore.'
        Assert (@($mockProfiles | Where-Object DefaultOutboundAction -ne 'Allow').Count -eq 0) 'Firewall defaults were not restored.'
    } finally {[IO.File]::Delete($script:StateFile)}
}
'PASS: rollback refuses mismatched sessions and foreign rules, and restores a matching legacy policy.'

& {
    $mockResults=@{
        broken=$null
        failed=[pscustomobject]@{Action='On';Success=$false;DnsVariant='TunneledDns';Status=@{Mode='Off'}}
        unknown=[pscustomobject]@{Action='On';Success=$true;DnsVariant='FutureVariant';Status=@{Mode='On'}}
        latest=[pscustomobject]@{Action='On';Success=$true;DnsVariant='TunneledDnsWithBootstrapDoH';Status=@{Mode='On'}}
        older=[pscustomobject]@{Action='On';Success=$true;DnsVariant='FirewallDns';Status=@{Mode='On'}}
    }
    function Get-ChildItem {
        param($LiteralPath,[switch]$File,$Filter)
        Assert ($LiteralPath -eq $script:DataDirectory -and $File -and $Filter -eq '*.result.json') 'DNS history enumerated unexpected inputs.'
        $order=@('older','latest','unknown','failed','broken')
        foreach($i in 0..4){[pscustomobject]@{FullName=$order[$i];LastWriteTimeUtc=$i}}
    }
    function Read-Json {
        param($Path)
        if($Path -eq 'broken'){throw 'Simulated truncated operation result.'}
        $mockResults[$Path]
    }
    Assert ((Get-LastSuccessfulHappDnsVariant) -eq 'TunneledDnsWithBootstrapDoH') 'The latest verified DNS variant did not survive intervening failures.'
}
'PASS: the latest successful, supported DNS variant is recovered from the existing result journal.'

& {
    $attempts=[Collections.Generic.List[object]]::new()
    $events=[Collections.Generic.List[string]]::new()
    $session=[pscustomobject]@{Id='test-session';Selection=@();PreviousExit=$null;HappRestartAttempts=0;BootstrapOriginal=@()}
    $firewall=[pscustomobject]@{Id=$session.Id;Active=$false}
    $mock=[pscustomobject]@{ActiveVariant=@{LocalDns=$true;Bootstrap=$true}}
    function Get-HappSetting {param($Name) [pscustomobject]@{Value=$(if($Name -eq 'localDns'){[int]$mock.ActiveVariant.LocalDns}else{[int]$mock.ActiveVariant.Bootstrap})}}
    function Get-HappDnsMode {if($mock.ActiveVariant.LocalDns){'Proxy'}else{'Hijacked'}}
    function Test-TunnelRoute {$true}
    function Write-Json {param($Path,$Value) $events.Add('Persist restart '+$Value.HappRestartAttempts)}
    function Disconnect-HappTunnel {$events.Add('Disconnect')}
    function Open-HappForSelection {param($Selection) $events.Add('Open GUI');$true}
    function Set-HappDnsVariant {
        param($Session,$Variant)
        Assert (-not $firewall.Active) 'Firewall was left blocked between DNS variants.'
        $mock.ActiveVariant=$Variant
        $events.Add('Prepare '+$Variant.Name)
    }
    function Wait-HappConnection {
        param($Session,$Diagnostics,$Stage,[switch]$Connect)
        Assert ([bool]$Connect -eq ($attempts.Count -gt 1)) 'Only the changed DNS mode should request a controlled connect.'
        $mode=if($mock.ActiveVariant.LocalDns){'Proxy'}else{'Hijacked'}
        $Diagnostics[$Stage]=@{Tunnel=@{ConfigDns=$mode}}
    }
    function Read-Json {param($Path) $firewall}
    function Restore-GuardBackup {
        param($State)
        $events.Add('Restore firewall')
        $State.Active=$false
    }
    $chosen=Enable-HappGuardWithFallback $session $attempts {
        param($Session,$Diagnostics,$BootstrapDoH)
        $events.Add('Install guard')
        $firewall.Active=$true
        if($attempts.Count -eq 1){Throw-HappConnectivity 'Simulated pre-outage connectivity failure.'}
        Use-HappRestartAttempt $Session
        [pscustomobject]@{FreshDns=$true;IPv4Block=$true}
    } {}
    Assert ($chosen.Variant -eq 'FirewallDnsWithBootstrapDoH' -and $chosen.Checks.FreshDns) 'Fallback failed to return the working DNS variant.'
    Assert (($attempts.Variant -join ',') -eq 'TunneledDnsWithBootstrapDoH,FirewallDnsWithBootstrapDoH' -and ($attempts.Outcome -join ',') -eq 'Failed,Accepted') 'Preferred and fallback variant order or outcomes were wrong.'
    Assert ($session.HappRestartAttempts -eq 2 -and ($events -join ',') -like '*Persist restart 1,Disconnect*Persist restart 2' -and
        ($events | Where-Object {$_ -eq 'Restore firewall'}).Count -eq 1) 'Restart budget was not persisted before restart or the failed owned policy was not restored before fallback.'
}

& {
    $attempts=[Collections.Generic.List[object]]::new()
    $session=[pscustomobject]@{Id='test-session';Selection=@();PreviousExit=$null;HappRestartAttempts=0;BootstrapOriginal=@()}
    function Get-HappSetting {param($Name) [pscustomobject]@{Value=$null}}
    function Test-TunnelRoute {$false}
    function Write-Json {param($Path,$Value)}
    function Disconnect-HappTunnel {}
    function Open-HappForSelection {param($Selection) $true}
    function Set-HappDnsVariant {param($Session,$Variant)}
    function Wait-HappConnection {
        param($Session,$Diagnostics,$Stage,[switch]$Connect)
        Throw-HappConnectivity 'Simulated incompatible connection.'
    }
    function Read-Json {param($Path) $null}
    $failed=$false
    try {
        $null=Enable-HappGuardWithFallback $session $attempts {throw 'Firewall setup must not run.'} {}
    } catch {
        $failed=$_.Exception.Data['HappConnectivity']
    }
    Assert ($failed -and $attempts.Count -eq 1 -and $session.HappRestartAttempts -eq 1) 'A second restart started despite needing another one for the outage test.'
}

& {
    $mock=[pscustomobject]@{Variant=$null;Disconnects=0;GuiOpens=0;Connects=0;Writes=0}
    $attempts=[Collections.Generic.List[object]]::new()
    $session=[pscustomobject]@{Id='reuse-session';Selection=@();PreviousExit='203.0.113.17';HappRestartAttempts=0;BootstrapOriginal=@()}
    function Test-TunnelRoute {$true}
    function Get-HappSetting {param($Name) [pscustomobject]@{Value=$(if($Name -eq 'localDns'){1}else{0})}}
    function Get-HappDnsMode {'Proxy'}
    function Write-Json {param($Path,$Value) $mock.Writes++}
    function Disconnect-HappTunnel {$mock.Disconnects++}
    function Open-HappForSelection {param($Selection) $mock.GuiOpens++;$true}
    function Set-HappDnsVariant {param($Session,$Variant) $mock.Variant=$Variant}
    function Wait-HappConnection {
        param($Session,$Diagnostics,$Stage,[switch]$Connect)
        if($Connect){$mock.Connects++}
        $Diagnostics[$Stage]=@{Tunnel=@{ConfigDns='Proxy'}}
    }
    $chosen=Enable-HappGuardWithFallback $session $attempts {param($Session,$Diagnostics,$BootstrapDoH) [pscustomobject]@{Installed=$true}} {} 'TunneledDnsWithBootstrapDoH'
    Assert ($chosen.Variant -eq 'TunneledDnsWithBootstrapDoH' -and $mock.Variant.Bootstrap -and $session.HappRestartAttempts -eq 0 -and
        $mock.Disconnects -eq 0 -and $mock.GuiOpens -eq 0 -and $mock.Connects -eq 0 -and $mock.Writes -eq 0) 'Matching active TUN/DNS did not reuse the tunnel and GUI while applying the bootstrap preference.'
}

& {
    $mock=[pscustomobject]@{Samples=0;Connects=0}
    $session=[pscustomobject]@{Selection=@();PreviousExit=$null}
    function Get-HappTunnelHealth {
        $mock.Samples++
        [pscustomobject]@{AdapterUp=$true;DefaultRoute=($mock.Samples -gt 1);Xray=1;SingBox=1;ConfigDns='Proxy';ProcessCount=2}
    }
    function Test-HappSelection {param($Selection) $true}
    function Start-Process {param($FilePath,$ArgumentList,$WindowStyle) Assert ($ArgumentList -eq 'happ://connect' -and $WindowStyle -eq 'Hidden') 'Connect request did not use the hidden Happ URI.';$mock.Connects++}
    function Start-Sleep {param($Seconds)}
    function Invoke-IPProbe {param([switch]$AlternateIPv4) [pscustomobject]@{Valid=$true;Address='203.0.113.17';ExitCode=0}}
    $diagnostics=[ordered]@{}
    Wait-HappConnection $session $diagnostics 'SingleRequest' -Connect | Out-Null
    Assert ($diagnostics.SingleRequest.ConnectRequests -eq 1 -and $mock.Connects -eq 1 -and $diagnostics.SingleRequest.HttpsOk) 'Wait-HappConnection sent more than one connect request for the stage or failed to verify the recovered tunnel.'
}

& {
    $session=[pscustomobject]@{Selection=@();PreviousExit='203.0.113.17'}
    function Test-HappSelection {param($Selection) $true}
    function Get-HappTunnelHealth {[pscustomobject]@{AdapterUp=$true;DefaultRoute=$true;Xray=1;SingBox=1;ConfigDns='Proxy'}}
    function Invoke-IPProbe {param([switch]$AlternateIPv4) [pscustomobject]@{Valid=$true;Address='203.0.113.18';ExitCode=0}}
    $diagnostics=[ordered]@{}
    $rejected=$false
    try{$null=Wait-HappConnection $session $diagnostics 'BeforeGuard'}catch{
        $rejected=$_.Exception.Data['GuardFinding'].Code -eq 'ExitChanged'
    }
    Assert ($rejected -and $diagnostics.BeforeGuard.HttpsOk -and -not $diagnostics.BeforeGuard.ExitMatches) 'A working connection to a different exit was accepted.'
}
'PASS: DNS fallback, firewall rollback between attempts, exhausted variants and exit pinning.'

& {
    $mock=[pscustomobject]@{Variant=$null}
    function Test-TunnelRoute {$true}
    function Get-HappSetting {param($Name) [pscustomobject]@{Value=[int]$mock.Variant.LocalDns}}
    function Get-HappDnsMode {if($mock.Variant.LocalDns){'Proxy'}else{'Hijacked'}}
    function Write-Json {param($Path,$Value)}
    function Disconnect-HappTunnel {}
    function Stop-Happ {}
    function Set-HappDnsVariant {param($Session,$Variant) $mock.Variant=$Variant}
    function Open-HappForSelection {param($Selection) $true}
    function Wait-HappConnection {
        param($Session,$Diagnostics,$Stage,[switch]$Connect)
        $Diagnostics[$Stage]=@{Tunnel=@{ConfigDns=$(if($mock.Variant.LocalDns){'Proxy'}else{'Hijacked'})}}
    }
    function Read-Json {param($Path) $null}
    foreach($case in @(
        [pscustomobject]@{Preferred='TunneledDns';Expected='TunneledDns,TunneledDnsWithBootstrapDoH'},
        [pscustomobject]@{Preferred='FirewallDns';Expected='FirewallDns,FirewallDnsWithBootstrapDoH'},
        [pscustomobject]@{Preferred='FirewallDnsWithBootstrapDoH';Expected='FirewallDnsWithBootstrapDoH,TunneledDnsWithBootstrapDoH'}
    )){
        $mock.Variant=@{LocalDns=$case.Preferred -like 'TunneledDns*'}
        $attempts=[Collections.Generic.List[object]]::new()
        $session=[pscustomobject]@{Id='variant-test';Selection=@();PreviousExit=$null;HappRestartAttempts=0;BootstrapOriginal=@()}
        $null=Enable-HappGuardWithFallback $session $attempts {
            param($Session,$Diagnostics,$BootstrapDoH)
            if($attempts.Count -eq 1){Throw-HappConnectivity 'Force the mapped fallback.'}
            [pscustomobject]@{Installed=$true}
        } {} $case.Preferred
        Assert (($attempts.Variant -join ',') -eq $case.Expected) "Preferred DNS variant fallback mapping was incorrect for $($case.Preferred)."
    }
}
'PASS: preferred DNS variants map to the intended single fallback.'

& {
    $attempts=[Collections.Generic.List[object]]::new()
    $session=[pscustomobject]@{Id='outage-session';Selection=@();PreviousExit=$null;HappRestartAttempts=0;BootstrapOriginal=@()}
    function Test-TunnelRoute {$false}
    function Get-HappSetting {param($Name) [pscustomobject]@{Value=$null}}
    function Write-Json {param($Path,$Value)}
    function Disconnect-HappTunnel {}
    function Stop-Happ {}
    function Set-HappDnsVariant {param($Session,$Variant)}
    function Open-HappForSelection {param($Selection) $true}
    function Wait-HappConnection {param($Session,$Diagnostics,$Stage,[switch]$Connect) $Diagnostics[$Stage]=@{Tunnel=@{ConfigDns='Proxy'}}}
    $stopped=$false
    try {
        $null=Enable-HappGuardWithFallback $session $attempts {
            param($Session,$Diagnostics,$BootstrapDoH)
            $attempts[$attempts.Count-1].Stages.OutageStarted=$true
            Throw-HappConnectivity 'Controlled outage began; do not retry another variant.'
        } {}
    } catch {$stopped=$_.Exception.Data['HappConnectivity']}
    Assert ($stopped -and $attempts.Count -eq 1) 'Fallback continued after a controlled outage had started.'
}
'PASS: DNS fallback stops after a controlled outage begins.'

& {
    $session=[pscustomobject]@{
        Id='own-session';Phase='Starting';Selection=@();PreviousExit='203.0.113.17';HappRestartAttempts=2
        DnsOriginal=[pscustomobject]@{Name='localDns'};BootstrapOriginal=@()
    }
    $firewall=[pscustomobject]@{Active=$true;Id=$session.Id;Endpoints=@($v4,$v6);BootstrapDoH=$true}
    $events=[Collections.Generic.List[string]]::new()
    function Read-Json {
        param($Path)
        if($Path -eq $script:SessionFile){$session}else{$firewall}
    }
    function Get-FirewallRules {param($Store)}
    function Restore-GuardBackup {param($State) $State.Active=$false; $events.Add('Firewall restored')}
    function Stop-Happ {$events.Add('Stopped Happ')}
    function Disconnect-HappTunnel {$events.Add('Tunnel disconnected')}
    function Restore-HappSetting {param($Setting) $events.Add('Preference restored')}
    function Open-HappForSelection {param($Selection) $events.Add('GUI reopened');$true}
    function Restore-HappSelection {param($Selection)}
    function Wait-HappConnection {
        param($Session,$Diagnostics,$Stage,[switch]$Connect)
        throw 'Rollback attempted a connection despite exhausted restart budget.'
    }
    function Write-Json {param($Path,$Value)}
    Restore-SwitchSession -ReconnectPrevious
    Assert ($session.Phase -eq 'Off') 'Rollback did not close the guard session.'
    Assert (($events -join ',') -eq 'Firewall restored,Stopped Happ,Preference restored') 'Exhausted restart budget did not restore firewall/preferences while stopping Happ without reconnecting.'
}
'PASS: rollback restores firewall/preferences and stops without reconnecting when the shared restart budget is exhausted.'
