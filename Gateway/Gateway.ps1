. "$PSScriptRoot\DhcpDns.ps1"

. "$PSScriptRoot\Monitor.ps1"

function Find-TunnelManager {
    $lastError=''
    for($i=0;$i -lt 24;$i++){
        if($proc.HasExited){throw '虚拟网卡启动失败，核心已退出。'}
        $script:tun=Get-NetAdapter -Name $tunName -IncludeHidden -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up' | Select-Object -First 1
        if($tun){
            try{
                $mgr=Get-ShareManager $tun.InterfaceGuid
                if($mgr){return $mgr}
            }catch{$lastError=$_.Exception.GetBaseException().Message}
        }
        Start-Sleep -Milliseconds 500
    }
    if(!$tun){throw '未找到已连接的 HL-Remote-WiFi 虚拟网卡。请检查管理员权限或虚拟网卡驱动。'}
    throw "Windows 未提供可共享的 TUN 网络配置文件。$lastError"
}

function Assert-CoreRules($Actual) {
    # The source rule has to precede every host process exception.
    $types=@{'IP-CIDR6'='IPCIDR';'SRC-IP-CIDR'='SrcIPCIDR';'PROCESS-NAME-REGEX'='ProcessNameRegex';'PROCESS-NAME'='ProcessName';'MATCH'='Match'}
    if($expectedRules.Count -lt 2 -or $Actual.Count -ne $expectedRules.Count -or
        $expectedRules[-1] -cne 'MATCH,Remote'){throw '核心转发规则数量或默认出口不符。'}
    for($i=0;$i -lt $expectedRules.Count;$i++){
        $parts=$expectedRules[$i].Split(',')
        $item=$Actual[$i]
        $payload=if($parts[0] -eq 'MATCH'){''}else{$parts[1]}
        $proxy=if($parts[0] -eq 'MATCH'){$parts[1]}else{$parts[2]}
        if(!$types.ContainsKey($parts[0]) -or $item.type -cne $types[$parts[0]] -or
            [string]$item.payload -cne $payload -or $item.proxy -cne $proxy){
            throw "核心第 $($i+1) 条转发规则不符。"
        }
    }
}

function Assert-TunnelCore {
    if(!$proc -or $proc.HasExited -or !(Test-Mapping)){throw 'UU 映射或核心已停止。'}
    $live=Request-Core GET configs
    $rules=Request-Core GET rules
    if(!$live.tun.enable -or $live.tun.'auto-route' -or $live.tun.device -ne $tunName -or
        $live.tun.stack -ne 'gvisor' -or $live.'find-process-mode' -ne $expectedProcessMode -or
        $live.mode -ne 'rule'){throw '核心实际加载的 TUN 或分流模式与预期不符。'}
    Assert-CoreRules $rules.rules
}

function Start-CheckedTunnel($Config) {
    $Config.listeners=@()
    $Config.dns.enable=$true
    $Config.tun.enable=$true
    $Config.tun.stack='gvisor'
    Set-CoreConfig $Config
    $script:directConfig=$Config
    $script:manager=Find-TunnelManager
    Assert-TunnelCore
    Add-ProbeRoute
    Note '先测试独立保留网段 198.19.246.0/24。此时没有添加 TUN 默认路由。'
    if(!(Invoke-LineCheck Exit)){
        Note '查 IP 站点暂未返回可用结果，保留当前 TUN，稍后原地复核。'
        Start-Sleep -Seconds 3
        Assert-TunnelCore
        if(!(Invoke-LineCheck Exit)){throw '共享之前，TUN 公网出口未能核验。'}
    }
    $script:verifiedProcess=$proc
    $script:verifiedAdapter=$tun.InterfaceGuid
    Add-TestRoute $tunPeer
}

function Start-Gateway($Settings) {
    $script:sessionRevision=$Settings.Revision
    $script:sessionAutoDns=[bool]$Settings.AutoDns
    if(!(Test-Mapping)){throw '请先在热点网关打开 UU 映射  TCP 29876 → 远端出口 127.0.0.1:19876。'}
    $script:wired=Get-WiredLink
    Assert-HostRoute
    if(Get-NetAdapter -Name $tunName -IncludeHidden -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up'){throw '虚拟网卡已在使用，请先关闭旧版热点测试。'}
    Note "HomeLink 2.7  有线网卡  $($wired.Name)    UU 29876 正在监听  会话 $([Diagnostics.Process]::GetCurrentProcess().SessionId)"
    $base=Get-ShareManager $wired.InterfaceGuid
    $script:plan=New-RadioPlan $base $Settings
    $active=@(Get-Connections | Where-Object Role -ge 0)
    if($active.Count){throw "检测到已有共享连接 $($active.Name -join '、')，等待空闲。"}
    if(Get-NetIPAddress -AddressFamily IPv4 -IPAddress '192.168.137.1' -ErrorAction SilentlyContinue | Where-Object AddressState -eq 'Preferred'){
        throw '192.168.137.1 已被其他网卡占用，无法安全识别新热点。'
    }
    foreach($testIP in '198.19.246.1','198.19.246.4'){
        $path=Find-NetRoute -RemoteIPAddress $testIP | Where-Object DestinationPrefix | Select-Object -First 1
        if(!$path -or $path.InterfaceIndex -ne $wired.ifIndex -or $path.DestinationPrefix -ne '0.0.0.0/0'){
            throw '测试地址范围已有专用路由，停止以免影响已有连接。'
        }
    }
    Note "已准备 2.4 GHz 热点会话。"
    $script:secret=[guid]::NewGuid().ToString('N')
    $script:apiPort=Get-LocalPort
    $script:api="http://127.0.0.1:$apiPort"
    do{$script:checkPort=Get-LocalPort}while($apiPort -eq $checkPort)
    $conf=New-HotspotConfig $Settings.Pair
    Note '热点使用独立 TUN，网关本机初始直连。'
    Status '正在验证 UU 及远端出口'
    Start-LocalCore $conf
    $script:exits=Invoke-LineCheck Compare
    Start-CheckedTunnel $conf
    Status '正在复核有线出口与低优先级 TUN 路由'
    Assert-WiredExit $exits
    if(!(Test-VerifiedLink)){throw '增加共享路由后，TUN 未通过 HTTPS 核验。'}
    $latest=Read-Settings
    if(!$latest.Enabled -or $latest.Revision -ne $Settings.Revision){throw '热点设置已经更新。'}
    Set-RadioIdle $true
    $guard.BeforeRadio($wired.ifIndex,$tun.ifIndex)
    Note "已在广播前核验并放行远端 TUN $($tun.ifIndex)，其他热点出口受限。"
    if($Settings.AutoDns){Start-DhcpDns}
    Assert-SessionWanted
    $script:radioSession=[guid]::NewGuid().ToString('N')
    Save-RadioMarker
    Start-Radio $manager $plan
    Connect-SharePair
    Save-RadioMarker
    $guard.Bind($downstream.ifIndex,$tun.ifIndex)
    $script:guardSince=[datetime]::UtcNow
    $script:dropLogError=$false
    Status '正在复核已启动的热点和远端隧道'
    Assert-HostRoute
    $script:verifyAt=[datetime]::MinValue
    Assert-RunningGateway
    $seen=Invoke-LineCheck HostIP -Monitor
    if($seen -ne $exits.Local){throw '开启热点后，网关本机有线出口复核失败。'}
    if(!(Invoke-LineCheck Web -Monitor)){throw '开启热点后，站点 HTTPS 和备用出口核验均未通过。'}
    Note '共享后已确认原核心、TUN 网卡、HTTPS 和有线选路。'
    $latest=Read-Settings
    if(!$latest.Enabled -or $latest.Revision -ne $Settings.Revision){throw '热点设置已经更新。'}
    Assert-HotspotBinding
    Assert-TunnelIdentity
    $guard.Verify()
    Note "热点接口 $($downstream.ifIndex)  →  TUN 接口 $($tun.ifIndex)。已核对保护规则，等待终端验证。"
}

function Reset-GatewayState {
    $script:sessionRevision=$null
    $script:sessionAutoDns=$false
    $script:radioSession=$null
    $script:expectedRules=@()
    $script:expectedProcessMode=$null
    $script:exits=$null
    $script:dhcp=$null
    $script:dhcpCounts=''
    $script:manager=$null
    $script:plan=$null
    $script:tun=$null
    $script:downstream=$null
    $script:testRoute=$null
    $script:probeRoute=$null
    $script:hostGlobal=$false
    $script:routeCost=9000
    $script:guard=$null
    $script:verifiedProcess=$null
    $script:verifiedAdapter=$null
    $script:directConfig=$null
    $script:lastMode=''
    $script:nextMode=[datetime]::MinValue
}

function Save-RadioMarker {
    # Written before broadcasting and refined once Windows assigns the AP identity.
    $record=[ordered]@{
        Session=$radioSession
        Upstream=([guid]$tun.InterfaceGuid).ToString('D')
        Downstream=if($downstream){([guid]$downstream.InterfaceGuid).ToString('D')}else{''}
    }
    Save-Bytes $radioMarker ($utf8.GetBytes(($record | ConvertTo-Json -Compress)))
}

function Get-ActiveHotspot {
    # Disconnected Wi-Fi Direct adapters can keep the old gateway address.
    $gateway=@(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
        Where-Object {$_.IPAddress -eq '192.168.137.1' -and $_.AddressState -ne 'Invalid'})
    foreach($ip in $gateway){
        $ap=Get-NetAdapter -InterfaceIndex $ip.InterfaceIndex -IncludeHidden -ErrorAction Stop
        if($ap.Status -eq 'Up'){return $ap}
    }
}

function Recover-PreviousRadio {
    if([IO.File]::Exists($radioMarker)){
        $guard.LockSubnet()
        $raw=$utf8.GetString((Read-Bytes $radioMarker)).Trim()
        $record=$null
        if($raw -ne 'HomeLink'){
            $record=$raw | ConvertFrom-Json
            if($record.Session -notmatch '^[a-f0-9]{32}$' -or [guid]$record.Upstream -eq [guid]::Empty){
                throw '热点记录不完整，保留转发保护。'
            }
        }
        $ap=Get-ActiveHotspot
        if($ap -and (!$record.Downstream -or [guid]$ap.InterfaceGuid -ne [guid]$record.Downstream)){
            throw '当前网关与原热点身份无法匹配。请先关闭 Windows 移动热点，后台将自动重试。'
        }
        # Only stop the exact recorded TUN/AP pair. Never stop a different profile.
        $original=if($record){Get-ShareManager ([guid]$record.Upstream)}
        if($original -and $original.TetheringOperationalState.ToString() -ne 'Off'){
            if(!$ap){throw '原热点仍在切换，等待网卡状态稳定。'}
            Wait-Radio ($original.StopTetheringAsync())
            if($original.TetheringOperationalState.ToString() -ne 'Off'){throw '等待上次热点关闭。'}
        }
        if(Get-ActiveHotspot){throw '上次热点的网关仍在使用，请先关闭 Windows 移动热点。'}
        # Legacy 2.6 markers lack interface IDs. A crashed worker can also lose
        # its TUN. In either case require positive confirmation of radio shutdown.
        if(!$original){
            $confirmed=$false
            foreach($profile in $networkInfo::GetConnectionProfiles()){
                if(!$profile.NetworkAdapter){continue}
                try{$managerCheck=$managerType::CreateFromConnectionProfile($profile)}catch{continue}
                if(!$managerCheck){continue}
                if($managerCheck.TetheringOperationalState.ToString() -ne 'Off'){
                    throw '检测到其他热点会话。请先关闭 Windows 移动热点，保留转发保护等待重试。'
                }
                $confirmed=$true
            }
            if(!$confirmed){throw '等待可用网卡以确认上次移动热点已关闭。'}
        }
        [IO.File]::Delete($radioMarker)
        Note '已核实上次热点关闭。'
    }
    $guard.RadioStopped()
    Set-RadioIdle $false
}

function Stop-Gateway {
    # Drop the dynamic permit BEFORE changing any route or stopping either adapter.
    $clean=$true
    if($guard){
        try{$guard.Seal()}catch{Note $_.Exception.Message;$clean=$false}
    }
    if($plan -and $plan.Started){
        try{
            Stop-Radio $manager $plan
            [IO.File]::Delete($radioMarker)
        }catch{Note $_.Exception.Message;$clean=$false}
    }
    try{Stop-DhcpDns}catch{Note $_.Exception.Message;$clean=$false}
    try{Remove-TestRoute}catch{Note $_.Exception.Message;$clean=$false}
    try{Stop-LocalCore}catch{Note $_.Exception.Message;$clean=$false}
    if($guard){
        try{
            $guard.SetHostGlobal($false)
            if(![IO.File]::Exists($radioMarker)){
                $guard.RadioStopped()
                Set-RadioIdle $false
            }else{$clean=$false}
        }catch{Note $_.Exception.Message;$clean=$false}
        finally{$guard.Dispose()}
    }
    if(!$clean){Note '清理未完成，将保留保护并重试。'}
    Reset-GatewayState
    return $clean
}

function Set-ProcessPolicy([bool]$Enable) {
    # In direct mode the original, process-independent configuration is sufficient.
    # Change only the rules for host-wide mode. Keep forwarding sealed until verified.
    $guard.Seal()
    $config=$directConfig
    if($Enable){
        $config=[ordered]@{}
        foreach($key in $directConfig.Keys){$config[$key]=$directConfig[$key]}
        Set-UUControlPath $config $wired.Name (Get-UUOwner)
    }
    Set-CoreConfig $config
    Assert-HostRoute
    Assert-HotspotBinding
    if(!(Test-VerifiedLink)){throw '切换本机分流后隧道未就绪。'}
    Assert-HotspotBinding
    Assert-HostRoute
    $guard.AllowTunnel()
    Note "本机全局分流  $Enable，已复核热点转发。"
}

function Set-RequestedMode($Mode) {
    $want=$Mode -eq 'Remote'
    if($want -eq $hostGlobal){$script:lastMode=$Mode;return}
    if($Mode -eq $lastMode -and [datetime]::UtcNow -lt $nextMode){return}
    $script:lastMode=$Mode
    Status '正在切换网关本机线路并核对出口'
    if(!$want){
        Set-ComputerRoute $false
        Set-ProcessPolicy $false
        Assert-WiredExit $exits -Monitor
        return
    }
    try{
        Set-ProcessPolicy $true
        Set-ComputerRoute $true
        $seen=Invoke-LineCheck HostIP -Monitor
        if($seen -ne $exits.Remote){throw '网关本机公网地址与远端出口不符。'}
        Note '已确认网关本机使用远端 IPv4 出口。'
    }catch{
        Assert-SessionWanted
        Note "本机全局切换失败，恢复本地直连并稍后重试。$($_.Exception.Message)"
        Set-ComputerRoute $false
        Set-ProcessPolicy $false
        Assert-WiredExit $exits -Monitor
        $script:nextMode=[datetime]::UtcNow.AddMinutes(2)
    }
}

function Assert-TunnelIdentity {
    if(!$verifiedProcess -or ![object]::ReferenceEquals($verifiedProcess,$proc) -or $verifiedProcess.HasExited){
        throw '已核验的核心进程已改变。'
    }
    $currentTun=Get-NetAdapter -Name $tunName -IncludeHidden -ErrorAction Stop
    if($currentTun.Status -ne 'Up' -or $currentTun.InterfaceGuid -ne $verifiedAdapter -or $currentTun.ifIndex -ne $tun.ifIndex){
        throw '已核验的 TUN 网卡已改变。'
    }
    Assert-TunnelCore
}

function Test-VerifiedLink {
    Assert-TunnelIdentity
    $ok=Invoke-LineCheck Web
    Assert-SessionWanted
    Assert-TunnelIdentity
    return $ok
}

function Watch-Gateway($Initial) {
    $script:verifyAt=[datetime]::UtcNow.AddSeconds(15)
    $probeAt=[datetime]::UtcNow.AddSeconds(75)
    $ipCheckAt=[datetime]::UtcNow.AddMinutes(10)
    $lastClients=0
    $flowText='等待终端流量'
    $compareAt=[datetime]::MinValue
    $dnsAt=[datetime]::MinValue
    $misses=0
    Reset-FlowSample
    while($true){
        $current=Read-Settings
        if(!$current -or !$current.Enabled -or $current.Revision -ne $Initial.Revision){return}
        if($proc.HasExited -or !(Test-Mapping)){throw 'UU 映射或核心已停止。'}
        Assert-RunningGateway
        $wasGlobal=$hostGlobal
        Set-RequestedMode $current.Mode
        if($wasGlobal -ne $hostGlobal){Reset-FlowSample}
        $clients=[int]$manager.ClientCount
        if($clients -and !$lastClients){
            $flowText='等待终端流量'
            $probeAt=[datetime]::UtcNow.AddSeconds(15)
            if(!$sessionAutoDns -and [datetime]::UtcNow -ge $dnsAt){
                $null=Invoke-LineCheck WindowsDns -Monitor
                $dnsAt=[datetime]::UtcNow.AddMinutes(2)
            }
            Reset-FlowSample
        }
        $lastClients=$clients
        $interval=if($flowText -eq '近期有持续传输'){45}else{10}
        if($clients -and [datetime]::UtcNow -ge $sampleTime.AddSeconds($interval)){
            $report=Read-FlowInterval
            if($report){$flowText=$report}
            $normal=@('近期有持续传输','等待热点设备发包','少量热点数据，等待访问网页','已观察到少量双向流量')
            if($report -and $report -notin $normal -and [datetime]::UtcNow -ge $compareAt){
                Note $report
                $null=Invoke-LineCheck Proxy -Monitor
                $compareAt=[datetime]::UtcNow.AddSeconds(90)
                Reset-FlowSample
            }
        }
        if([datetime]::UtcNow -ge $probeAt){
            if(Invoke-LineCheck Web -Monitor){
                $misses=0
                Note '网关本机经 TUN 主动探测成功。'
                if([datetime]::UtcNow -ge $ipCheckAt){
                    if(Invoke-LineCheck Exit -Monitor){
                        $ipCheckAt=[datetime]::UtcNow.AddMinutes(10)
                    }else{
                        Note '远端隧道 HTTPS 正常，查 IP 暂无结果，下轮重新核验。'
                        $ipCheckAt=[datetime]::UtcNow.AddSeconds(75)
                    }
                }
                $probeAt=[datetime]::UtcNow.AddSeconds(75)
            }else{
                # Only an unavailable test site can be retried here. Changed IP,
                # routes, rules or adapter identity throw and immediately seal.
                $misses++
                $grace=($clients -gt 0 -and $flowText -eq '近期有持续传输')
                if($misses -ge 3 -or ($misses -ge 2 -and !$grace)){
                    throw '连续多轮 HTTPS 探测均无响应，将重新核验线路。'
                }
                Note "第 $misses 轮外部探测无响应，保持保护并原地复测。"
                $probeAt=[datetime]::UtcNow.AddSeconds(10)
            }
            Reset-FlowSample
        }
        $line=if($hostGlobal){'远端全局'}elseif($current.Mode -eq 'Remote'){'本地直连（切换远端待重试）'}else{'本地直连'}
        $traffic=if($clients){" · $flowText"}else{''}
        $dnsStatus=if($current.AutoDns){Get-DhcpStatus}else{'Windows 自动 DNS'}
        $health=if($misses){' · 正在复测线路'}else{''}
        Status "热点 $clients 台 · 远端出口 $($exits.Remote)$health · 热点网关 $line · $dnsStatus$traffic"
        Start-Sleep -Seconds 3
    }
}
