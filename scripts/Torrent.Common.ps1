$script:ConfigFile=Join-Path (Split-Path $PSScriptRoot) 'config.json'
$script:ConfigExampleFile=Join-Path (Split-Path $PSScriptRoot) 'config.example.json'
$script:QBitIni=Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'qBittorrent\qBittorrent.ini'

function Get-QBitSavePath {
    $config=$null
    foreach($file in @($script:ConfigFile,$script:ConfigExampleFile)){
        try{
            if([IO.File]::Exists($file)){$config=Read-Json $file;break}
        }catch{}
    }
    $path=if($config -and $config.QBitSavePath){[string]$config.QBitSavePath}else{'D:\Media\Shows'}
    if(-not [IO.Path]::IsPathRooted($path)){throw 'The qBittorrent save path in config must be an absolute path.'}
    $path
}
$script:QBitSavePath=Get-QBitSavePath

function Assert-QBitClosed {
    if(Get-Process -Name qbittorrent,qbittorrent-nox -ErrorAction SilentlyContinue){
        throw 'Закройте qBittorrent через «Файл → Выход», в том числе из области уведомлений.'
    }
}

function Get-QBitExe([switch]$All) {
    $paths=@(
        (Join-Path $env:ProgramFiles 'qBittorrent\qbittorrent.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\qBittorrent\qbittorrent.exe')
    )
    if(${env:ProgramFiles(x86)}){$paths+=Join-Path ${env:ProgramFiles(x86)} 'qBittorrent\qbittorrent.exe'}
    $key=Get-Item 'HKLM:\Software\Microsoft\Windows\CurrentVersion\App Paths\qbittorrent.exe' -ErrorAction SilentlyContinue
    if($key){$paths+=$key.GetValue('')}
    $installed=@($paths | Where-Object {$_ -and [IO.File]::Exists($_)} | Select-Object -Unique)
    if($All){return $installed}
    $installed | Select-Object -First 1
}

function Get-QtInterfaceName([uint32]$Index) {
    if(-not ('HappSwitch.NetworkInterface' -as [type])){
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
namespace HappSwitch {
    public static class NetworkInterface {
        [DllImport("iphlpapi.dll")]
        static extern uint ConvertInterfaceIndexToLuid(uint index, out ulong luid);
        [DllImport("iphlpapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
        static extern uint ConvertInterfaceLuidToNameW(ref ulong luid, StringBuilder name, UIntPtr length);
        public static string QtName(uint index) {
            ulong luid;
            StringBuilder name = new StringBuilder(257);
            if (ConvertInterfaceIndexToLuid(index, out luid) != 0 ||
                ConvertInterfaceLuidToNameW(ref luid, name, (UIntPtr)name.Capacity) != 0)
                throw new InvalidOperationException("Windows could not resolve the TUN interface identifier.");
            return name.ToString();
        }
    }
}
'@
    }
    return [HappSwitch.NetworkInterface]::QtName($Index)
}

function Get-QBitSettings([string]$InterfaceName) {
    return [ordered]@{
        BitTorrent=[ordered]@{
            'Session\Interface'=$InterfaceName
            'Session\InterfaceName'=$script:TunnelAlias
            'Session\InterfaceAddress'=''
            'Session\DefaultSavePath'=$script:QBitSavePath.Replace('\','/')
            'Session\Encryption'='1'
            'Session\AnonymousModeEnabled'='true'
            'Session\LSDEnabled'='false'
            'Session\DHTEnabled'='true'
            'Session\PeXEnabled'='true'
        }
        Network=[ordered]@{'PortForwardingEnabled'='false'}
        Preferences=[ordered]@{'Connection\UPnP'='false';'WebUI\Enabled'='false';'WebUI\UseUPnP'='false'}
        GUI=[ordered]@{'DownloadTrackerFavicon'='false'}
        Application=[ordered]@{'FileLogger\Enabled'='false'}
        AddNewTorrentDialog=[ordered]@{'SavePathHistoryLength'='0'}
    }
}

function Merge-QBitIni([string]$Text,$Settings) {
    $output=[Collections.Generic.List[string]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $section=''
    foreach($line in ($Text -split '\r?\n')){
        if($line -match '^\s*\[([^\]]+)\]\s*$'){
            if($Settings.Contains($section)){
                foreach($key in $Settings[$section].Keys){
                    if($seen.Add($section+'/'+$key)){$output.Add($key+'='+$Settings[$section][$key])}
                }
            }
            $section=$Matches[1]
            $null=$seen.Add($section)
        } elseif($section -and $Settings.Contains($section) -and $line -match '^\s*([^=;#]+?)\s*=' -and $Settings[$section].Contains($Matches[1])){
            $key=$Matches[1]
            if($seen.Add($section+'/'+$key)){$output.Add($key+'='+$Settings[$section][$key])}
            continue
        }
        $output.Add($line)
    }
    if($Settings.Contains($section)){
        foreach($key in $Settings[$section].Keys){
            if($seen.Add($section+'/'+$key)){$output.Add($key+'='+$Settings[$section][$key])}
        }
    }
    foreach($name in $Settings.Keys){
        if($seen.Contains($name)){continue}
        $output.Add('')
        $output.Add('['+$name+']')
        foreach($key in $Settings[$name].Keys){$output.Add($key+'='+$Settings[$name][$key])}
    }
    return (($output -join [Environment]::NewLine).Trim([char]13,[char]10)+[Environment]::NewLine)
}

function Get-QBitIniValues([string]$Path) {
    $values=@{}
    if(-not [IO.File]::Exists($Path)){return $values}
    $section=''
    foreach($line in [IO.File]::ReadAllLines($Path)){
        if($line -match '^\s*\[([^\]]+)\]\s*$'){$section=$Matches[1]}
        elseif($line -match '^\s*([^=;#]+?)\s*=(.*)$'){
            $key=$section+'/'+$Matches[1]
            if($values.ContainsKey($key)){$values[$key]=$null}
            else{$values[$key]=$Matches[2].Trim()}
        }
    }
    return $values
}

function Set-QBitConfiguration([switch]$DryRun) {
    Assert-QBitClosed
    $tun=@(Get-TunnelAdapter)
    # While TUN is absent, a nonempty invalid alias makes the client fail closed.
    $interfaceName=if($tun.Count -eq 1){Get-QtInterfaceName $tun[0].ifIndex}else{$script:TunnelAlias}
    $pending=Join-Path (Split-Path $script:QBitIni) 'qBittorrent_new.ini'
    if(Test-Path -LiteralPath $pending){throw 'Откройте и штатно закройте qBittorrent под защитой. Найден незавершённый файл настроек qBittorrent_new.ini.'}
    $original=if([IO.File]::Exists($script:QBitIni)){[IO.File]::ReadAllText($script:QBitIni,[Text.UTF8Encoding]::new($false,$true))}else{''}
    $updated=Merge-QBitIni $original (Get-QBitSettings $interfaceName)
    if(-not $DryRun){
        New-Item -ItemType Directory -Path (Split-Path $script:QBitIni),$script:QBitSavePath -Force | Out-Null
        Assert-QBitClosed
        if($updated -cne $original){Write-AtomicText $script:QBitIni $updated}
        $registration='HKLM:\Software\Classes\qBittorrent.File.Torrent'
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        $isAdmin=([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if($isAdmin -and (Test-Path -LiteralPath (Join-Path $registration 'shell\open\command'))){
            New-ItemProperty -LiteralPath $registration -Name NoRecentDocs -Value '' -PropertyType String -Force | Out-Null
        }
        # qBittorrent's default profile registers login startup in this HKCU Run key.
        $run='HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        $runKey=Get-Item -LiteralPath $run -ErrorAction SilentlyContinue
        if($runKey){
            foreach($name in $runKey.GetValueNames()){
                if([string]$runKey.GetValue($name) -match '^\s*(?:"[^"]*[\\/]qbittorrent(?:-nox)?\.exe"|[^"]*?[\\/]qbittorrent(?:-nox)?\.exe)(?:\s|$)'){
                    Remove-ItemProperty -LiteralPath $run -Name $name
                }
            }
        }
    }
    [pscustomobject]@{SettingsPath=$script:QBitIni;SavePath=$script:QBitSavePath;AdapterReady=($tun.Count -eq 1);DryRun=[bool]$DryRun}
}

function Get-QBitStatus([bool]$GuardVerified,$Exceptions) {
    $installed=@(Get-QBitExe -All)
    $clients=@(Get-CimInstance Win32_Process -Filter "Name='qbittorrent.exe' OR Name='qbittorrent-nox.exe'")
    $running=$clients.Count -gt 0
    $tun=@(Get-TunnelAdapter)
    $ini=Get-QBitIniValues $script:QBitIni
    $pending=Test-Path -LiteralPath (Join-Path (Split-Path $script:QBitIni) 'qBittorrent_new.ini')
    $custom=@($clients | Where-Object {-not $_.CommandLine -or $_.CommandLine -match '(?i)--(?:profile|configuration|portable|webui-port)(?:[=\s"]|$)'}).Count -gt 0
    $bound=-not $custom -and -not $pending -and $tun.Count -eq 1 -and $ini.ContainsKey('BitTorrent/Session\InterfaceAddress') -and
        $ini['BitTorrent/Session\InterfaceAddress'] -ceq '' -and $ini['BitTorrent/Session\InterfaceName'] -eq $script:TunnelAlias -and
        $ini['BitTorrent/Session\Interface'] -ceq (Get-QtInterfaceName $tun[0].ifIndex)
    $tunnelOnly=$GuardVerified
    if($tunnelOnly -and ($Exceptions.Lan -or $Exceptions.TailscaleOverlay)){
        $programs=@($installed)+@($clients | ForEach-Object ExecutablePath)
        $tunnelOnly=-not @($programs | Where-Object {-not $_ -or $_ -notin $Exceptions.QBitPrograms}).Count
    }
    [pscustomobject]@{
        Installed=($installed.Count -gt 0 -or $running);Running=$running;Bound=[bool]$bound;CustomProfile=$custom;TunnelOnly=$tunnelOnly
        Configured=[IO.File]::Exists($script:QBitIni)
    }
}
