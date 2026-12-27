# Sample adapter counters, not client requests or hostnames. Exclude intervals
# containing our own tunnel probes before attributing bytes to a client.
function Get-FlowSnapshot {
    $wifi=$null
    $vpn=$null
    foreach($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()){
        if([guid]$nic.Id -eq [guid]$downstream.InterfaceGuid){$wifi=$nic.GetIPv4Statistics()}
        if([guid]$nic.Id -eq [guid]$tun.InterfaceGuid){$vpn=$nic.GetIPv4Statistics()}
    }
    if(!$wifi -or !$vpn){throw '无法读取热点或 TUN 计数器。'}
    $coreStats=Request-Core GET 'connections'
    if($null -eq $coreStats.downloadTotal -or $null -eq $coreStats.uploadTotal){throw '核心未提供流量计数器。'}
    $ipStats=[Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetIPv4GlobalStatistics()
    $active=@($coreStats.connections | Where-Object {
        $_.metadata.type -eq 'Tun' -and $_.chains -contains 'Remote'
    })
    return [pscustomobject]@{
        WifiIn=[long]$wifi.BytesReceived;WifiOut=[long]$wifi.BytesSent
        TunOut=[long]$vpn.BytesSent;TunIn=[long]$vpn.BytesReceived
        Up=[long]$coreStats.uploadTotal;Down=[long]$coreStats.downloadTotal
        Forwarded=[long]$ipStats.ReceivedPacketsForwarded
        Active=$active.Count
    }
}
function Reset-FlowSample {
    $script:sampleTime=[datetime]::UtcNow
    try{$script:sample=Get-FlowSnapshot}
    catch{$script:sample=$null;Note ("流量统计暂不可用  "+$_.Exception.GetBaseException().Message)}
}
function Read-FlowInterval {
    $previous=$script:sample
    $since=$script:sampleTime
    Reset-FlowSample
    if(!$previous -or !$sample){return}
    $diff=@{}
    foreach($name in 'WifiIn','WifiOut','TunOut','TunIn','Up','Down'){
        $diff[$name]=$sample.$name-$previous.$name
        if($diff[$name] -lt 0){Note '计数器已重置，重建统计基线。';return}
    }
    Note "终端 $($manager.ClientCount) 台 · 区间字节  热点收/发 $($diff.WifiIn)/$($diff.WifiOut)  TUN 发/收 $($diff.TunOut)/$($diff.TunIn)  核心上/下 $($diff.Up)/$($diff.Down)"
    $forwarded=$sample.Forwarded-$previous.Forwarded
    Note "系统 IPv4 转发增量 $forwarded 包    当前核心 TUN → 远端出口连接 $($sample.Active)"
    # Exclude drops before this sample, including the protected radio startup.
    # Guard counters are diagnostic. A blocked path can coexist with a healthy TUN.
    if($script:guardSince -gt $since){$since=$script:guardSince}
    $script:guardSince=[datetime]::UtcNow
    if(!$since -or $since -lt $guardSince.AddSeconds(-90)){$since=$guardSince.AddSeconds(-90)}
    try{
        $hits=$guard.CountDrops($since)
        if($hits[0]+$hits[1]+$hits[2] -gt 0){
            Note "WFP 出口保护命中计数  有线下一跳 $($hits[0])  热点入口 $($hits[1])  热点源网段 $($hits[2])"
        }
    }catch{
        if(!$script:dropLogError){Note ("系统未提供 WFP 丢包记录。"+$_.Exception.GetBaseException().Message)}
        $script:dropLogError=$true
    }
    if($diff.WifiIn -eq 0){return '等待热点设备发包'}
    if($diff.WifiIn -lt 1000){return '少量热点数据，等待访问网页'}
    if($diff.TunOut -eq 0){return '热点有收包，尚未观察到 TUN 发包'}
    if($diff.Up -eq 0){return 'TUN 有流量，尚未观察到代理上传'}
    if($diff.Down -eq 0){return '代理已上传，尚未观察到回包'}
    if($diff.TunIn -eq 0){return '核心已收包，TUN 暂未返回'}
    if($diff.WifiOut -eq 0){return '核心已收包，热点暂未发回'}
    if($diff.Down -lt 65536 -or $diff.TunIn -lt 65536 -or $diff.WifiOut -lt 65536){return '已观察到少量双向流量'}
    return '近期有持续传输'
}

function Test-HotspotDns {
    # Local checks only. Neither one proves that a packet crossed the Wi-Fi link.
    $name='www.baidu.com'
    if(!$dhcp){
        try{
            $answer=[TunnelProbe]::Query($name,'192.168.137.1',53)
            $kind=if($answer -like '198.19.246.*'){'TUN 映射地址'}else{'普通 IPv4 地址'}
            Note "本机查询共享网关 DNS 192.168.137.1 返回$kind。"
        }catch{Note ("本机查询共享网关 DNS 192.168.137.1 无结果。"+$_.Exception.GetBaseException().Message)}
    }
    try{
        Assert-ProbePath $tunPeer
        $mapped=[TunnelProbe]::Query($name,$tunPeer,53)
        if($mapped -notmatch '^198\.19\.246\.\d+$'){throw '未收到保留网段的地址。'}
        Assert-ProbePath $mapped
        Note "本机已验证隧道 DNS $tunPeer。手机自动 DNS 应以 Wi-Fi 详情实际显示为准。"
    }catch{Note ("隧道 DNS 对照失败。"+$_.Exception.GetBaseException().Message)}
}
function Test-ProxyTransport {
    # This controller request connects via the named proxy, independently of
    # TUN, ICS and the client's DNS. It never enables a second LAN listener.
    foreach($site in 'https://www.baidu.com/','https://www.qq.com/'){
        try{
            $path='proxies/Remote/delay?timeout=4500&url='+[uri]::EscapeDataString($site)
            $reply=Request-Core GET $path
            if($null -ne $reply.delay){
                Note "对照检查  核心直接经 UU → 远端出口访问 $site 成功  $($reply.delay) ms"
                return $true
            }
        }catch{Note "对照检查  远端代理 $site 失败  $($_.Exception.GetBaseException().Message)"}
    }
    return $false
}
