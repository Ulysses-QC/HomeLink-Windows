# All changes are limited to the test TUN and the Wi-Fi Direct adapter created by this session.
$testRoute=$null
$probeRoute=$null
$probePrefix='198.19.246.0/24'
$tunSource='198.19.246.1'
$tunPeer='198.19.246.2'
$downstream=$null
$routeCost=9000
$hostGlobal=$false

function Get-Connections {
    $sharing=New-Object -ComObject HNetCfg.HNetShare
    foreach($conn in $sharing.EnumEveryConnection){
        $cfg=$sharing.INetSharingConfigurationForINetConnection.Invoke($conn)
        $info=$sharing.NetConnectionProps.Invoke($conn)
        $role=if($cfg.SharingEnabled){[int]$cfg.SharingConnectionType}else{-1}
        [pscustomobject]@{Id=[guid]$info.Guid;Name=$info.Name;Role=$role}
    }
}

function Assert-HostRoute {
    $expected=if($hostGlobal){$tun.ifIndex}else{$wired.ifIndex}
    foreach($target in '223.5.5.5','8.8.8.8'){
        $path=Find-NetRoute -RemoteIPAddress $target | Where-Object DestinationPrefix | Select-Object -First 1
        if(!$path -or $path.InterfaceIndex -ne $expected){throw "公网选路异常，目标 $target 的首选接口应为 $expected。"}
    }
    if(!$tun){return}
    $routes=@(Get-NetRoute -InterfaceIndex $tun.ifIndex -AddressFamily IPv4 -PolicyStore ActiveStore)
    $found=$false
    foreach($r in $routes){
        if($r.DestinationPrefix -match '^(198\.19\.246\.|224\.0\.0\.0/4|255\.255\.255\.255/32|169\.254\.)'){continue}
        if($testRoute -and $r.DestinationPrefix -eq '0.0.0.0/0' -and $r.NextHop -eq $testRoute.NextHop -and $r.RouteMetric -eq $routeCost){
            $found=$true
            continue
        }
        throw "虚拟网卡上出现意外路由 $($r.DestinationPrefix)，已暂停。"
    }
    if($testRoute -and !$found){throw '虚拟网卡的默认路由已经消失。'}
}

function Add-ProbeRoute {
    Assert-HostRoute
    $addr=@(Get-NetIPAddress -InterfaceIndex $tun.ifIndex -AddressFamily IPv4 |
        Where-Object {$_.IPAddress -eq $tunSource -and $_.AddressState -eq 'Preferred'})
    if($addr.Count -ne 1){throw "虚拟网卡缺少预期的 IPv4 地址 $tunSource。"}
    $script:probeRoute=New-NetRoute -DestinationPrefix $probePrefix -InterfaceIndex $tun.ifIndex -NextHop $tunPeer -RouteMetric $routeCost -PolicyStore ActiveStore
    Assert-HostRoute
    foreach($index in $wired.ifIndex,$tun.ifIndex){
        $ip=Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4
        Note "接口 $index    转发 $($ip.Forwarding)    弱主机收/发 $($ip.WeakHostReceive)/$($ip.WeakHostSend)    接口跃点 $($ip.InterfaceMetric)"
    }
}

function Assert-ProbePath([string]$Destination) {
    if($Destination -notmatch '^198\.19\.246\.\d{1,3}$'){throw '测试目标超出保留地址范围。'}
    $route=Find-NetRoute -RemoteIPAddress $Destination | Where-Object DestinationPrefix | Select-Object -First 1
    if(!$route -or $route.InterfaceIndex -ne $tun.ifIndex){throw "测试目标 $Destination 没有指向本次 TUN，停止探测。"}
}

function Add-TestRoute([string]$NextHop) {
    Assert-HostRoute
    $defaults=@(Get-NetRoute -InterfaceIndex $wired.ifIndex -DestinationPrefix '0.0.0.0/0' -PolicyStore ActiveStore)
    $nic=Get-NetIPInterface -InterfaceIndex $wired.ifIndex -AddressFamily IPv4
    if($defaults.Count -ne 1 -or $defaults[0].NextHop -ne $wired.NextHop -or
        ([int]$defaults[0].RouteMetric+[int]$nic.InterfaceMetric) -ge $routeCost){
        throw '有线默认路由优先级无法确认。'
    }
    $script:testRoute=New-NetRoute -DestinationPrefix '0.0.0.0/0' -InterfaceIndex $tun.ifIndex -NextHop $NextHop -RouteMetric $routeCost -PolicyStore ActiveStore
    Assert-HostRoute
    Note "TUN 网卡索引 $($tun.ifIndex)，下一跳 $NextHop，跃点数 $routeCost。网关本机首选仍为 $($wired.Name)。"
}

function Set-ComputerRoute([bool]$GlobalMode) {
    $metric=if($GlobalMode){1}else{9000}
    $current=Get-NetAdapter -Name $tunName -IncludeHidden -ErrorAction Stop
    if($current.InterfaceGuid -ne $tun.InterfaceGuid -or $current.ifIndex -ne $tun.ifIndex){throw 'TUN 身份已变更。'}
    $owned=@(Get-NetRoute -InterfaceIndex $tun.ifIndex -DestinationPrefix '0.0.0.0/0' -NextHop $tunPeer -PolicyStore ActiveStore)
    if($owned.Count -ne 1 -or $owned[0].RouteMetric -notin 1,9000){throw '无法唯一确定本程序的临时路由。'}
    if($GlobalMode){$guard.SetHostGlobal($true)}
    if($owned[0].RouteMetric -ne $metric){
        $owned[0] | Set-NetRoute -RouteMetric $metric -Confirm:$false -ErrorAction Stop
    }
    $script:routeCost=$metric
    $script:hostGlobal=$GlobalMode
    if(!$GlobalMode){$guard.SetHostGlobal($false)}
    Assert-HostRoute
}

function Remove-TestRoute {
    if(!$testRoute -and !$probeRoute){return}
    $current=Get-NetAdapter -Name $tunName -IncludeHidden -ErrorAction SilentlyContinue
    if(!$current -or $current.InterfaceGuid -ne $tun.InterfaceGuid -or $current.ifIndex -ne $tun.ifIndex){return}
    foreach($route in $testRoute,$probeRoute){
        if(!$route){continue}
        $owned=Get-NetRoute -InterfaceIndex $tun.ifIndex -DestinationPrefix $route.DestinationPrefix -NextHop $route.NextHop -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
            Where-Object RouteMetric -in 1,9000
        if($owned){$owned | Remove-NetRoute -Confirm:$false}
    }
    $script:probeRoute=$null
    $script:testRoute=$null
}

function Find-HotspotAdapter {
    for($i=0;$i -lt 12;$i++){
        $ip=@(Get-NetIPAddress -IPAddress '192.168.137.1' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object {$_.AddressState -eq 'Preferred' -and $_.PrefixLength -eq 24})
        if($ip.Count -eq 1){
            $ap=Get-NetAdapter -IncludeHidden -InterfaceIndex $ip[0].InterfaceIndex
            if($ap.Status -eq 'Up' -and ($ap.InterfaceDescription -match 'Wi-?Fi Direct' -or $ap.PnPDeviceID -match 'VWIFIMP') -and
               $ap.InterfaceGuid -ne $tun.InterfaceGuid -and $ap.InterfaceGuid -ne $wired.InterfaceGuid){return $ap}
        }
        Start-Sleep -Milliseconds 500
    }
    throw '未能将 192.168.137.1 唯一定位到 Wi-Fi Direct 热点网卡。'
}

# The WinRT tethering manager is bound to the TUN by GUID. The legacy ICS
# API may show no roles for an active mobile hotspot. Only read it for conflicts.
function Assert-HotspotBinding {
    $ap=Find-HotspotAdapter
    if($ap.InterfaceGuid -ne $downstream.InterfaceGuid -or $ap.ifIndex -ne $downstream.ifIndex){throw '共享后热点网卡发生变化。'}
    $shared=@(Get-Connections | Where-Object Role -ge 0)
    foreach($entry in $shared){
        $expected=if($entry.Role -eq 0){$tun.InterfaceGuid}else{$ap.InterfaceGuid}
        if($entry.Id -ne [guid]$expected){throw "发现其他共享接口 $($entry.Name)，停止热点。"}
    }
}

function Connect-SharePair {
    $script:downstream=Find-HotspotAdapter
    if($dhcp){$dhcp.Bind($downstream.ifIndex)}
    Note "热点网卡  $($downstream.Name)    网关 192.168.137.1"
    Assert-HotspotBinding
    $pair=@(Get-Connections | Where-Object Role -ge 0)
    if($pair.Count -eq 2 -and ($pair | Where-Object {$_.Id -eq [guid]$tun.InterfaceGuid -and $_.Role -eq 0}) -and
        ($pair | Where-Object {$_.Id -eq [guid]$downstream.InterfaceGuid -and $_.Role -eq 1})){
        Note 'Windows 共享列表已确认上游 TUN 和下游热点。'
    }else{
        Note 'WinRT 已请求共享 TUN，Windows 共享列表未返回完整的上下游。'
    }
}
