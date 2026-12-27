function Get-LocalPort([int]$Preferred=0) {
    # The core's DNS and mixed listeners need both protocols on the same port.
    for($attempt=0;$attempt -lt 8;$attempt++){
        $socket=[Net.Sockets.TcpListener]::new([ipaddress]::Loopback,$Preferred)
        $socket.ExclusiveAddressUse=$true
        $udp=[Net.Sockets.UdpClient]::new([Net.Sockets.AddressFamily]::InterNetwork)
        try{
            $socket.Start()
            $udp.ExclusiveAddressUse=$true
            $udp.Client.Bind($socket.LocalEndpoint)
            return $socket.LocalEndpoint.Port
        }catch{
            $why=$_.Exception.GetBaseException()
            if($Preferred -or $why -isnot [Net.Sockets.SocketException] -or
                $why.SocketErrorCode -notin 'AddressAlreadyInUse','AccessDenied'){throw}
        }finally{$udp.Dispose();$socket.Stop()}
    }
    throw '无法分配可同时监听 TCP 和 UDP 的本地端口。'
}
function Request-Core([string]$Method,[string]$Path,[string]$Body='') {
    $request=[Net.HttpWebRequest]::Create("$api/$Path")
    $request.Proxy=$null
    $request.AllowAutoRedirect=$false
    $request.Method=$Method
    $request.Timeout=if($Path -like 'proxies/*/delay*'){6500}elseif($Method -eq 'PUT'){9000}else{2200}
    $request.ReadWriteTimeout=$request.Timeout
    $request.Headers['Authorization']="Bearer $secret"
    if($Body){
        $data=[Text.Encoding]::UTF8.GetBytes($Body)
        $request.ContentType='application/json'
        $request.ContentLength=$data.Length
        $stream=$request.GetRequestStream()
        try{$stream.Write($data,0,$data.Length)}finally{$stream.Dispose()}
    }
    $response=$request.GetResponse()
    try{
        $reader=[IO.StreamReader]::new($response.GetResponseStream())
        try{$text=$reader.ReadToEnd()}finally{$reader.Dispose()}
        if($text){return ($text|ConvertFrom-Json)}
    }finally{$response.Dispose()}
}
$exitSites=@('https://ipv4.icanhazip.com','https://api4.ipify.org','https://4.ipw.cn')

function Invoke-ExitRequest([string]$Url,[string]$Address,[switch]$ThroughProxy,[switch]$HeadOnly) {
    $site=[uri]$Url
    if($site.Scheme -ne 'https' -or !$site.IsDefaultPort){throw '出口核验限用 HTTPS。'}
    $mode='本机'
    $options=@('-q','-s','-4','--connect-timeout','4','--max-time','7','--ssl-revoke-best-effort')
    if($ThroughProxy){
        $mode='UU'
        $options+=@('--socks5-hostname',"127.0.0.1:$checkPort",'--noproxy','localhost,127.0.0.1')
    }else{
        $options+=@('--noproxy','*')
        if($Address){
            $mode='TUN'
            # Connect only to the synthetic address. The URL still supplies SNI and certificate identity.
            Assert-ProbePath $Address
            $options+=@('--resolve',"$($site.DnsSafeHost):443:$Address")
        }
    }
    if($HeadOnly){$options+=@('--head','--output','NUL')}
    else{$options+=@('--max-filesize','4096')}
    $options+=@('--write-out','\nHLRESULT:%{http_code}|%{local_ip}|%{remote_ip}|%{time_connect}|%{time_appconnect}|%{errormsg}',$Url)
    $lines=@(& "$env:windir\System32\curl.exe" @options)
    $code=$LASTEXITCODE
    $last=[string]$lines[-1]
    if($last -notmatch '^HLRESULT:([0-9]{3})\|([^|]*)\|([^|]*)\|([\d.]+)\|([\d.]+)\|(.*)$'){
        Note "$mode $Url  curl=$code，缺少连接信息。"
        return
    }
    $http=[int]$Matches[1]
    $localIP=$Matches[2]
    $remoteIP=$Matches[3]
    $tcpTime=$Matches[4]
    $tlsTime=$Matches[5]
    $reason=$Matches[6]
    if($reason.Length -gt 150){$reason=$reason.Substring(0,150)}
    if($Address -and (($localIP -and $localIP -ne $tunSource) -or ($remoteIP -and $remoteIP -ne $Address))){
        throw "探测路径不符  $localIP → $remoteIP，应为 $tunSource → $Address。"
    }
    if($code -ne 0 -or $http -lt 200 -or $http -ge 400){
        Note "$mode $Url  curl=$code HTTP=$http  TCP=$tcpTime TLS=$tlsTime  $reason"
        return
    }
    if($Address -and (!$localIP -or !$remoteIP)){throw 'TUN 缺少实际源地址或目标地址。'}
    if($ThroughProxy -and $remoteIP -ne '127.0.0.1'){throw 'UU 检测未连接本机代理。'}
    if($HeadOnly){return $true}
    $value=([string]$lines[0]).Trim()
    $ip=$null
    if($http -ne 200 -or $lines.Count -lt 2 -or ![ipaddress]::TryParse($value,[ref]$ip) -or
        $ip.AddressFamily -ne 'InterNetwork' -or $ip.ToString() -ne $value -or
        ($lines.Count -gt 2 -and (($lines[1..($lines.Count-2)] -join '').Trim().Length -gt 0))){
        Note "$mode $Url  HTTP=$http，响应不是单个 IPv4 地址。"
        return
    }
    return $value
}
function Read-PublicIP([string]$Url,[switch]$ThroughProxy) {
    Invoke-ExitRequest -Url $Url -ThroughProxy:$ThroughProxy
}
function Get-HostExit($Exits) {
    foreach($url in @($Exits.URL)+$exitSites | Select-Object -Unique){
        $seen=Read-PublicIP $url
        if($seen){return $seen}
    }
}

function Get-ProbeDestination([string]$Site) {
    $name=([uri]$Site).DnsSafeHost
    try{$address=[TunnelProbe]::Query($name,'127.0.0.1',$dnsPort)}
    catch{
        $problem=$_.Exception.GetBaseException()
        if($problem -isnot [Net.Sockets.SocketException] -or $problem.SocketErrorCode -notin 'TimedOut','ConnectionReset','ConnectionRefused'){throw}
        Note "本地核心 DNS 查询 $name 失败 $($problem.SocketErrorCode)，原地重试一次。"
        Start-Sleep -Milliseconds 250
        $address=[TunnelProbe]::Query($name,'127.0.0.1',$dnsPort)
    }
    if($address -notmatch '^198\.19\.246\.\d+$'){throw '核心未能分配测试地址。'}
    Assert-ProbePath $address
    Assert-ProbePath $tunPeer
    try{
        $viaTun=[TunnelProbe]::Query($name,$tunPeer,53)
        if($viaTun -eq $address){Note "TUN 内部 UDP DNS 往返成功  $name → $address"}
        else{Note "TUN 内部 DNS 返回与本地核心不一致，继续独立测试 TCP。"}
    }catch{
        Note "本地核心 DNS 正常，TUN 内部 UDP DNS 失败  $($_.Exception.GetBaseException().Message)。继续独立测试 TCP。"
    }
    return $address
}

function Test-TunnelExit($Exits) {
    foreach($site in @($Exits.URL)+$exitSites | Select-Object -Unique){
        $address=Get-ProbeDestination $site
        $seen=Invoke-ExitRequest -Url $site -Address $address
        if(!$seen){continue}
        if($seen -ne $Exits.Remote){throw "TUN 出口 $seen 与本次 UU 出口 $($Exits.Remote) 不一致，停止共享。"}
        Note "已核验 TUN 源地址和远端出口  $site"
        return $true
    }
    return $false
}

function Test-TunnelWeb($Exits) {
    # Check the same authenticated tunnel with a small, certificate-verified request.
    foreach($site in 'https://www.baidu.com/','https://www.qq.com/'){
        $address=Get-ProbeDestination $site
        if(Invoke-ExitRequest -Url $site -Address $address -HeadOnly){return $true}
    }
    Note '站点 HTTPS 检测无响应，改用完整出口比对。'
    return Test-TunnelExit $Exits
}

function Measure-Exits {
    foreach($url in $exitSites){
        $remoteIP=Read-PublicIP $url -ThroughProxy
        if(!$remoteIP){continue}
        $localIP=Read-PublicIP $url
        if(!$localIP){continue}
        if($localIP -eq $remoteIP){throw '有线出口与 UU 出口相同，停止共享。'}
        Note "已区分本机和 UU 出口  $url"
        return [pscustomobject]@{Local=$localIP;Remote=$remoteIP;URL=$url}
    }
    throw '无法核验有线与 UU 的公网 IPv4，请查看上方 curl 和 HTTP 错误码。'
}
