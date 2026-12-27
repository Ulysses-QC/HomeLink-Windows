# Configuration is JSON, a subset of YAML accepted by Mihomo.
function Test-OverlayIP([string]$Value) {
    $ip=$null
    if($Value -notmatch '^100\.\d{1,3}\.\d{1,3}\.\d{1,3}$' -or ![ipaddress]::TryParse($Value,[ref]$ip)){return $false}
    return ($ip.ToString() -eq $Value -and $ip.GetAddressBytes()[1] -ge 64 -and $ip.GetAddressBytes()[1] -le 127)
}
function Test-GatewayIP([string]$Value) {
    $ip=$null
    if(![ipaddress]::TryParse($Value,[ref]$ip) -or
       $ip.AddressFamily -ne 'InterNetwork' -or $ip.ToString() -ne $Value){return $false}
    # Accept the gateway's LAN address on any RFC 1918 subnet.
    $octets=$ip.GetAddressBytes()
    return ($octets[0] -eq 10 -or
        ($octets[0] -eq 172 -and $octets[1] -in 16..31) -or
        ($octets[0] -eq 192 -and $octets[1] -eq 168))
}
function Get-AppNames([string]$Text) {
    foreach($item in ($Text -split '[,，;；\r\n]+')){
        $name=$item.Trim()
        if(!$name){continue}
        if($name -notmatch '^[\p{L}\p{N}_.() @+-]+\.exe$'){throw "请填写进程文件名，例如 firefox.exe。无法识别 $name"}
        if($name -match '^(HomeLink-Desktop|GameViewer.*|uuyc-.*|tailscale.*|mstsc)\.exe$'){throw "$name 是控制通道保留进程。"}
        $name
    }
}
function New-ClientConfig {
    param([string]$Key,[string]$Link,[string]$Server,[string]$Mode,[string]$Apps,[int]$ListenPort,
          [int]$ApiPort,[string]$ApiSecret,[string]$TailInterface='Tailscale',[int]$RelayPort=0)
    if($Key -notmatch '^[a-fA-F0-9]{64}$'){throw '请粘贴远端出口显示的 64 位配对码。'}
    if($Mode -notin 'Test','Global','Apps'){throw '未知模式。'}
    if($Link -notin 'UU','TS','Gateway'){throw '未知通道。'}
    $relay = $Link -ne 'TS'
    if($Link -eq 'Gateway' -and (!(Test-GatewayIP $Server) -or $RelayPort -lt 1 -or $RelayPort -gt 65535)){throw '热点网关中转参数无效。'}
    if(!$relay -and !(Test-OverlayIP $Server)){throw '请填写远端出口主机的 Tailscale 100.x 地址。'}
    $node=[ordered]@{
        name='Remote'; type='ss'; server=$Server; port=19876; cipher='aes-256-gcm'
        password=$Key.ToUpperInvariant(); udp=$true
    }
    if($relay){
        $node.server='127.0.0.1'
        $node.port=if($Link -eq 'Gateway'){$RelayPort}else{29876}
        $node['udp-over-tcp']=$true
        $node['udp-over-tcp-version']=2
    }elseif($Mode -ne 'Test'){
        $node['interface-name']=$TailInterface
    }
    $rules=@(
        'PROCESS-NAME,HomeLink-Desktop.exe,DIRECT',
        'PROCESS-NAME-REGEX,(?i)^gameviewer.*\.exe$,DIRECT',
        'PROCESS-NAME-REGEX,(?i)^uuyc-.*\.exe$,DIRECT',
        'PROCESS-NAME-REGEX,(?i)^tailscale.*\.exe$,DIRECT',
        'PROCESS-NAME,mstsc.exe,DIRECT'
    )
    $bypass=@('127.0.0.0/8','10.0.0.0/8','172.16.0.0/12','192.168.0.0/16','100.64.0.0/10','169.254.0.0/16','224.0.0.0/4',
              '::1/128','fe80::/10','fc00::/7','ff00::/8')
    foreach($network in $bypass){
        $kind=if($network.Contains(':')){'IP-CIDR6'}else{'IP-CIDR'}
        $rules+="$kind,$network,DIRECT,no-resolve"
    }
    if($Mode -eq 'Apps'){
        $names=@(Get-AppNames $Apps | Select-Object -Unique)
        if(!$names.Count){throw '请先填要走远端出口的进程名。'}
        $rules+='PROCESS-NAME,HomeLink-Probe.exe,Remote'
        foreach($name in $names){$rules+="PROCESS-NAME,$name,Remote"}
        $rules+='MATCH,DIRECT'
    }else{$rules+='MATCH,Remote'}
    $config=[ordered]@{
        mode='rule'; 'log-level'='warning'; 'allow-lan'=$false; 'find-process-mode'='always'
        'external-controller'="127.0.0.1:$ApiPort"; secret=$ApiSecret
        proxies=@($node)
        listeners=@(@{name='check'; type='mixed'; listen='127.0.0.1'; port=$ListenPort; proxy='Remote'; udp=$true})
        rules=$rules
        tun=@{enable=$false}
    }
    if($Mode -ne 'Test'){
        $config.ipv6=$true
        $config.tun=[ordered]@{
            enable=$true; device='HomeLink-Desktop'; stack='mixed'; mtu=1350
            'auto-route'=$true; 'auto-detect-interface'=$true; 'strict-route'=$true
            'dns-hijack'=@('any:53','tcp://any:53'); 'route-exclude-address'=$bypass
        }
        $config.dns=[ordered]@{
            enable=$true; ipv6=$false; 'enhanced-mode'='fake-ip'; 'fake-ip-range'='198.18.0.1/16'
            'fake-ip-filter'=@('*.lan','*.local','*.ts.net','localhost','+.in-addr.arpa','+.ip6.arpa')
            'proxy-server-nameserver'=@('https://1.1.1.1/dns-query')
            nameserver=@('https://223.5.5.5/dns-query#Remote','https://1.12.12.12/dns-query#Remote')
            'direct-nameserver'=@('https://1.1.1.1/dns-query#DIRECT','https://8.8.8.8/dns-query#DIRECT')
        }
    }
    return $config
}

