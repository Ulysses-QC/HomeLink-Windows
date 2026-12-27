. "$PSScriptRoot\Probe.ps1"
$core=Join-Path $PSScriptRoot 'HomeLink-Hotspot.exe'
$tunName='HL-Remote-WiFi'
$proc=$null
$runDir=$null

function Get-WiredLink {
    # IANA ifType 6 is Ethernet. Inspect physical NICs even when the temporary
    # tunnel has the lower route metric in host-wide mode.
    $adapters=@(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object {
        $_.Status -eq 'Up' -and $_.InterfaceType -eq 6
    })
    $defaults=@(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -PolicyStore ActiveStore -ErrorAction Stop |
        Where-Object {$_.InterfaceIndex -in $adapters.ifIndex -and $_.NextHop -and $_.NextHop -ne '0.0.0.0'})
    if($defaults.Count -ne 1){throw '需要一条明确的有线 IPv4 默认路由，请检查以太网连接和网关。'}
    $route=$defaults[0]
    $nic=$adapters | Where-Object ifIndex -eq $route.InterfaceIndex
    return [pscustomobject]@{
        Name=$nic.Name
        InterfaceGuid=[guid]$nic.InterfaceGuid
        ifIndex=$nic.ifIndex
        NextHop=$route.NextHop
    }
}

function Test-Mapping {
    try{
        $listeners=[Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        return [bool]($listeners | Where-Object { $_.Port -eq 29876 -and $_.Address.ToString() -in '127.0.0.1','0.0.0.0','::' })
    }catch{
        return [bool](Get-NetTCPConnection -LocalPort 29876 -State Listen -ErrorAction SilentlyContinue |
            Where-Object LocalAddress -in '127.0.0.1','0.0.0.0','::')
    }
}

function New-HotspotConfig($Key) {
    if($Key -notmatch '^[a-fA-F0-9]{64}$'){throw '请使用远端出口的 64 位配对码。'}
    $node=[ordered]@{
        name='Remote'; type='ss'; server='127.0.0.1'; port=29876; cipher='aes-256-gcm'
        password=$Key.ToUpperInvariant(); udp=$true; 'udp-over-tcp'=$true; 'udp-over-tcp-version'=2
    }
    do{$script:dnsPort=Get-LocalPort}while($dnsPort -in $apiPort,$checkPort)
    $config=[ordered]@{
        mode='rule'; 'log-level'='warning'; 'allow-lan'=$false; 'find-process-mode'='off'; ipv6=$false
        'external-controller'="127.0.0.1:$apiPort"; secret=$secret
        proxies=@($node)
        listeners=@(@{name='check';type='mixed';listen='127.0.0.1';port=$checkPort;proxy='Remote';udp=$true})
        rules=@('IP-CIDR6,::/0,REJECT,no-resolve','MATCH,Remote')
    }
    $config.tun=[ordered]@{
        enable=$false; device=$tunName; stack='gvisor'; mtu=1350
        'auto-route'=$false; 'auto-detect-interface'=$false; 'strict-route'=$false
        'dns-mode'='disabled'; 'dns-hijack'=@('any:53','tcp://any:53')
    }
    $config.dns=[ordered]@{
        enable=$false; ipv6=$false; 'enhanced-mode'='fake-ip'; listen="127.0.0.1:$dnsPort"
        'fake-ip-range'='198.19.246.1/24'; 'use-hosts'=$false; 'use-system-hosts'=$false
        nameserver=@('https://223.5.5.5/dns-query#Remote','https://1.12.12.12/dns-query#Remote')
    }
    return $config
}

function Set-UUControlPath($Config,[string]$WiredName,[string]$Owner) {
    # UU itself needs the physical uplink when this PC uses the tunnel.
    $Config['find-process-mode']='strict'
    $Config.proxies+=@([ordered]@{name='UU-Wired';type='direct';'interface-name'=$WiredName;udp=$true})
    $Config.rules=@(
        'IP-CIDR6,::/0,REJECT,no-resolve',
        'SRC-IP-CIDR,192.168.137.0/24,Remote',
        'PROCESS-NAME-REGEX,(?i)^(gameviewer.*|uuyc-.*)\.exe$,UU-Wired'
    )
    if($Owner -match '^[a-zA-Z0-9_. -]+\.exe$' -and $Owner -notmatch '^(svchost|system|powershell|cmd|pwsh)\.exe$'){
        $Config.rules+="PROCESS-NAME,$Owner,UU-Wired"
    }
    $Config.rules+='MATCH,Remote'
}

function Get-UUOwner {
    $socket=Get-NetTCPConnection -State Listen -LocalPort 29876 -ErrorAction Stop |
        Where-Object LocalAddress -in '127.0.0.1','0.0.0.0','::' | Select-Object -First 1
    if(!$socket){throw 'UU 映射已关闭。'}
    return (Get-Process -Id $socket.OwningProcess -ErrorAction Stop).ProcessName+'.exe'
}

function Start-LocalCore($Config) {
    if((Get-FileHash -LiteralPath $core).Hash -ne '91252A65F22B21FE9185872F38B58E793C994BD2A3749DF2327612C827EEF292'){
        throw 'HomeLink 核心校验失败，请重新解压。'
    }
    $tempRoot=if($runtimeRoot){$runtimeRoot}else{$env:TEMP}
    $script:runDir=Join-Path $tempRoot ('HL-WiFi-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -Type Directory -Path $runDir
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $grants=@('*S-1-5-18:(OI)(CI)F','*S-1-5-32-544:(OI)(CI)F')
    if($sid -ne 'S-1-5-18'){$grants+=("*"+$sid+':(OI)(CI)F')}
    & "$env:windir\System32\icacls.exe" $runDir '/inheritance:r' '/grant:r' @grants | Out-Null
    if($LASTEXITCODE -ne 0){throw '无法保护临时目录。'}
    $file=Join-Path $runDir 'init.yaml'
    # Only the local controller bootstrap goes to disk. Supply the pairing key via the loopback API.
    $init=@{'external-controller'=$Config['external-controller'];secret=$Config.secret;rules=@('MATCH,REJECT');'log-level'='warning'}
    [IO.File]::WriteAllText($file,($init|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
    $arguments='-d "'+$runDir+'" -f "'+$file+'"'
    $start=[Diagnostics.ProcessStartInfo]::new($core,$arguments)
    $start.UseShellExecute=$false
    $start.CreateNoWindow=$true
    $start.WorkingDirectory=$runDir
    $script:proc=[Diagnostics.Process]::Start($start)
    for($i=0;$i -lt 45;$i++){
        if($proc.HasExited){throw 'HomeLink 核心启动失败。'}
        try{$ready=Request-Core GET 'version'}catch{$ready=$null}
        if($ready){break}
        Start-Sleep -Milliseconds 150
    }
    if(!$ready){throw '本地核心未就绪。'}
    Set-CoreConfig $Config
}

function Set-CoreConfig($Config) {
    $body=@{payload=($Config | ConvertTo-Json -Depth 16 -Compress)} | ConvertTo-Json -Compress
    $null=Request-Core PUT 'configs?force=true' $body
    $script:expectedRules=@($Config.rules)
    $script:expectedProcessMode=$Config['find-process-mode']
}

function Assert-WiredExit($Exits,[switch]$Monitor) {
    $seen=Invoke-LineCheck HostIP -Monitor:$Monitor
    if($seen -eq $Exits.Local){return}
    throw "无法确认网关本机仍走有线直连，实际 $seen，预期 $($Exits.Local)。"
}

function Stop-LocalCore {
    if($proc -and !$proc.HasExited){
        try{$null=Request-Core PATCH 'configs' '{"tun":{"enable":false}}'}catch{}
        if(!$proc.HasExited){$proc.Kill();$null=$proc.WaitForExit(3500)}
    }
    if($proc){$proc.Dispose();$script:proc=$null}
    if($runDir -and (Test-Path -LiteralPath $runDir)){
        foreach($name in 'init.yaml','cache.db','cache.db-shm','cache.db-wal','config.yaml','core.log'){
            $path=Join-Path $runDir $name
            if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Force}
        }
        if(!(Get-ChildItem -LiteralPath $runDir -Force)){[IO.Directory]::Delete($runDir)}
        $script:runDir=$null
    }
}
