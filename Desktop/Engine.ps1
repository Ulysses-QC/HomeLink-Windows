$ErrorActionPreference='Stop'
. "$PSScriptRoot\ClientConfig.ps1"
$script:core=Join-Path $PSScriptRoot 'HomeLink-Desktop.exe'
$script:probe=Join-Path $PSScriptRoot 'HomeLink-Probe.exe'
$script:work=Join-Path $env:LOCALAPPDATA 'HomeLinkDesktop'
$script:cfg=Join-Path $work 'init.yaml'
$script:settings=Join-Path $work 'settings.json'
$script:proc=$null
$script:api=''
$script:secret=''
$script:checkPort=0
$script:apiPort=0
$script:bridge=$null
$script:bridgeTask=$null
$script:gatewayAddress=''
$script:tailAddress=''
function New-GatewayBridge([string]$Server) {
    if(!(Test-GatewayIP $Server)){throw '请输入热点网关的局域网 IPv4 地址。'}
    if(!('HomeLinkBridge' -as [type])){
        $null=[Reflection.Assembly]::LoadFrom((Join-Path $PSScriptRoot 'HomeLink-Relay.dll'))
    }
    return [HomeLinkBridge]::new('127.0.0.1',0,'127.0.0.1',$Server,39876,$false)
}
function Initialize-Engine {
    if((Get-FileHash -LiteralPath $core).Hash -ne '91252A65F22B21FE9185872F38B58E793C994BD2A3749DF2327612C827EEF292'){throw '客户端核心校验失败。'}
    if((Get-FileHash -LiteralPath $probe).Hash -ne '__PROBE_SHA256__'){throw '出口检查程序校验失败。'}
    if(!(Test-Path $work)){ $null=New-Item -Type Directory $work }
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $work '/inheritance:r' '/grant:r' ("*"+$sid+':(OI)(CI)F') '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if($LASTEXITCODE -ne 0){throw '无法保护本地配置目录。'}
    foreach($old in Get-Process -Name 'HomeLink-Desktop' -ErrorAction SilentlyContinue) {
        if($old.Path -eq $core){$old.Kill(); $null=$old.WaitForExit(2500)}
    }
    foreach($name in 'active.yaml','init.yaml'){
        $legacy=Join-Path $work $name
        if(Test-Path -LiteralPath $legacy){Remove-Item -LiteralPath $legacy -Force}
    }
}
function Save-Options($Key,$Link,$Server,$Apps,[string]$Path=$settings) {
    $encrypted=ConvertFrom-SecureString (ConvertTo-SecureString -String $Key -AsPlainText -Force)
    if($Link -eq 'Gateway'){$script:gatewayAddress=$Server}
    if($Link -eq 'TS'){$script:tailAddress=$Server}
    $data=@{key=$encrypted;link=$Link;server=$script:tailAddress;gateway=$script:gatewayAddress;apps=$Apps}
    $temp=$Path+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
    try{
        [IO.File]::WriteAllText($temp,($data|ConvertTo-Json),[Text.UTF8Encoding]::new($true))
        if([IO.File]::Exists($Path)){[IO.File]::Replace($temp,$Path,[NullString]::Value)}
        else{[IO.File]::Move($temp,$Path)}
    }finally{[IO.File]::Delete($temp)}
}
function Read-Options([string]$Path=$settings) {
    if(Test-Path -LiteralPath $Path){
        $opt=Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        $opt.key=[Net.NetworkCredential]::new('',(ConvertTo-SecureString $opt.key)).Password
        return $opt
    }
}
function Get-LocalPort([int]$Preferred=0) {
    $socket=[Net.Sockets.TcpListener]::new([ipaddress]::Loopback,$Preferred)
    $socket.ExclusiveAddressUse=$true
    try{$socket.Start();return $socket.LocalEndpoint.Port}finally{$socket.Stop()}
}
function Assert-Running {
    if($Session -and $Session.Cancel){throw [OperationCanceledException]::new('已取消。')}
}
function Test-CoreListener([int]$Port) {
    if(!$proc -or $proc.HasExited){return $false}
    try{return [HomeLinkCoreGuard]::OwnsListener($proc.Id,$Port)}
    catch{throw [UnauthorizedAccessException]::new("Windows 无法确认本机 $Port 端口归属，已停用自动重试。请检查安全软件或访问权限。")}
}
function Assert-Core {
    if(!$proc -or $proc.HasExited){throw '网络核心意外退出。'}
    if($bridgeTask -and $bridgeTask.IsCompleted){throw '本机网关中转连接器已退出。'}
    foreach($port in $apiPort,$checkPort){
        if(!(Test-CoreListener $port)){throw "本机 $port 监听已丢失或被其他程序占用。"}
    }
}
function Request-Core([string]$Method,[string]$Path,[string]$Body='') {
    if(!(Test-CoreListener $apiPort)){throw '核心控制端口未就绪。'}
    $request=[Net.HttpWebRequest]::Create("$api/$Path")
    $request.Proxy=$null
    $request.AllowAutoRedirect=$false
    $request.Method=$Method
    $request.Timeout=if($Method -eq 'PUT'){6500}else{1800}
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
function Stop-Link {
    try{
        if($proc -and !$proc.HasExited){
            if($script:hadTun){
                try{Request-Core 'PATCH' 'configs' '{"tun":{"enable":false}}' | Out-Null}catch{}
            }
            if(!$proc.HasExited){$proc.Kill()}
        }
    }finally{
        if($script:coreJob){$coreJob.Dispose();$script:coreJob=$null}
        if($proc){
            try{$null=$proc.WaitForExit(3000)}finally{$proc.Dispose();$script:proc=$null}
        }
        if($script:bridge){
            $script:bridge.Dispose()
            $script:bridge=$null
            $script:bridgeTask=$null
        }
        if(Test-Path -LiteralPath $cfg){Remove-Item -LiteralPath $cfg -Force}
        if($script:hadTun){
            & "$env:windir\System32\ipconfig.exe" /flushdns | Out-Null
            $script:hadTun=$false
        }
    }
}
function Get-OverlayAdapter([string]$Server) {
    foreach($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()){
        if($adapter.OperationalStatus -ne 'Up' -or $adapter.Description -notmatch 'Tailscale'){continue}
        foreach($address in $adapter.GetIPProperties().UnicastAddresses) {
            $local=$address.Address.ToString()
            if(Test-OverlayIP $local){
                if($local -eq $Server){throw '填入的是本机地址，请填远端出口地址。'}
                return $adapter.Name
            }
        }
    }
    throw '本机未取得 Tailscale 100.x 地址。请先登录并连接，或使用 UU 映射。'
}
function Set-CoreMode([string]$Mode,[string]$Link,[string]$Server,[string]$Key,[string]$Apps) {
    Assert-Running
    $adapter=if($Link -eq 'TS'){Get-OverlayAdapter $Server}else{''}
    $relayPort=if($bridge){$bridge.Port}else{0}
    $config=New-ClientConfig $Key $Link $Server $Mode $Apps $checkPort $apiPort $secret $adapter $relayPort
    $body=@{payload=($config | ConvertTo-Json -Depth 16 -Compress)} | ConvertTo-Json -Compress
    $script:hadTun=($Mode -ne 'Test')
    $null=Request-Core PUT 'configs?force=true' $body
    for($i=0;$i -lt 30;$i++){
        Assert-Running
        if($proc.HasExited){throw '配置加载时网络核心退出。'}
        if(Test-CoreListener $checkPort){
            $ready=Request-Core GET 'configs'
            if($ready -and [bool]$ready.tun.enable -eq $script:hadTun){
                if($script:hadTun){
                    & "$env:windir\System32\ipconfig.exe" /flushdns | Out-Null
                    Start-Sleep -Milliseconds 600
                }
                Assert-Core
                return
            }
        }
        Start-Sleep -Milliseconds 150
    }
    throw "未能核实 127.0.0.1:$checkPort 和网络模式。请检查端口占用或虚拟网卡。"
}
function Start-Core([string]$Mode,[string]$Link,[string]$Server,[string]$Key,[string]$Apps,[switch]$ChromeProxy) {
    Assert-Running
    if(!('HomeLinkCoreGuard' -as [type])){Add-Type -Path (Join-Path $PSScriptRoot 'CoreGuard.cs')}
    if($ChromeProxy){
        try{$script:checkPort=Get-LocalPort 29877}
        catch{throw '本机 29877 端口不可用。请先停用无痕扩展代理，检查端口占用。'}
    }else{$script:checkPort=Get-LocalPort}
    if($Link -eq 'Gateway'){
        $script:bridge=New-GatewayBridge $Server
        $script:bridgeTask=$bridge.Start()
    }
    do{$script:apiPort=Get-LocalPort}while($apiPort -eq $checkPort)
    $script:api="http://127.0.0.1:$apiPort"
    $script:secret=[guid]::NewGuid().ToString('N')
    # The bootstrap has no pairing key, listener or routes. Send the real config
    # through the authenticated loopback controller after verifying its owner.
    $init=@{'external-controller'="127.0.0.1:$apiPort";secret=$secret;rules=@('MATCH,REJECT');'log-level'='warning'}
    [IO.File]::WriteAllText($cfg,($init|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
    try{
        $argsText='-d "'+$work+'" -f "'+$cfg+'"'
        $script:proc=Start-Process -FilePath $core -ArgumentList $argsText -WorkingDirectory $work -WindowStyle Hidden -PassThru -RedirectStandardOutput "$work\core.log" -RedirectStandardError "$work\stderr.log"
        try{$script:coreJob=[HomeLinkCoreGuard]::Attach($proc)}
        catch{throw [UnauthorizedAccessException]::new('Windows 无法建立核心进程退出保护。请检查安全软件或访问权限。')}
        for($i=0;$i -lt 40;$i++){
            Assert-Running
            if($proc.HasExited){throw "网络核心退出。请查看 $work\core.log 和 stderr.log"}
            if((Test-CoreListener $apiPort) -and (Request-Core GET 'version')){break}
            Start-Sleep -Milliseconds 150
        }
        if($i -eq 40){throw '网络核心控制接口未就绪。'}
    }finally{[IO.File]::Delete($cfg)}
    Set-CoreMode $Mode $Link $Server $Key $Apps
}
function Test-Endpoint([string]$Link,[string]$Server) {
    if($Link -eq 'Gateway'){
        $probeBridge=New-GatewayBridge $Server
        try{$probeBridge.CheckHub()}
        catch{throw "热点网关 ${Server}:39876 未就绪，请检查服务、客户端 IP 和 UU 映射。"}
        finally{$probeBridge.Dispose()}
        return
    }
    $hostIP=if($Link -eq 'UU'){'127.0.0.1'}else{$Server}
    $port=if($Link -eq 'UU'){29876}else{19876}
    $tcp=New-Object Net.Sockets.TcpClient
    try{
        $async=$tcp.BeginConnect($hostIP,$port,$null,$null)
        $wait=[Diagnostics.Stopwatch]::StartNew()
        while(!$async.AsyncWaitHandle.WaitOne(150)){
            Assert-Running
            if($wait.ElapsedMilliseconds -gt 6000){throw '超时'}
        }
        $tcp.EndConnect($async)
    }catch{
        if($Link -eq 'UU'){throw 'UU 本地端口 29876 未接通。请启用映射，目标为远端出口的 127.0.0.1:19876。'}
        throw '远端端口 19876 未接通。请运行 Diagnostics.cmd 检查两端 Tailscale 与授权地址。'
    }finally{$tcp.Close()}
}
function Invoke-CheckProgram([string]$File,[string[]]$Options) {
    # All arguments come from fixed internal URLs, switches and numeric ports.
    Assert-Running
    $info=[Diagnostics.ProcessStartInfo]::new($File,($Options -join ' '))
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    $child=[Diagnostics.Process]::Start($info)
    try{
        $output=$child.StandardOutput.ReadToEndAsync()
        $errors=$child.StandardError.ReadToEndAsync()
        $timer=[Diagnostics.Stopwatch]::StartNew()
        while(!$child.WaitForExit(150)){
            Assert-Running
            if($timer.ElapsedMilliseconds -gt 10000){return}
        }
        if($child.ExitCode -eq 0){return $output.Result.Trim()}
    }finally{
        if(!$child.HasExited){$child.Kill()}
        $child.Dispose()
    }
}
function Read-PublicIP([string]$Url,[switch]$ThroughProxy) {
    $options=@('-q','-fsS','--connect-timeout','4','--max-time','8','--max-filesize','1024','-4','--ssl-revoke-best-effort')
    if($ThroughProxy){
        if($proc){Assert-Core}
        $options+=@('--socks5-hostname',"127.0.0.1:$checkPort",'--noproxy','localhost,127.0.0.1')
    }else{$options+=@('--noproxy','*')}
    $value=Invoke-CheckProgram "$env:windir\System32\curl.exe" ($options+@($Url))
    $ip=$null
    if($value -match '^\d{1,3}(\.\d{1,3}){3}$' -and [ipaddress]::TryParse($value,[ref]$ip)){return $ip.ToString()}
}
function Measure-Exits([string]$KnownLocal='') {
    foreach($url in 'https://4.ipw.cn','https://api4.ipify.org','https://ipv4.icanhazip.com'){
        Assert-Running
        $remoteIP=Read-PublicIP $url -ThroughProxy
        if(!$remoteIP){continue}
        $localIP=if($KnownLocal){$KnownLocal}else{Read-PublicIP $url}
        if(!$localIP){continue}
        if($localIP -eq $remoteIP){throw [IO.InvalidDataException]::new('代理出口与本机对照 IP 相同，请检查通道和其他全局代理。')}
        return [pscustomobject]@{Local=$localIP;Remote=$remoteIP;URL=$url}
    }
    throw '无法核对两地出口。请检查配对码、远端服务和通道。'
}
function Verify-Routing($Report,[string]$Mode,[string]$Apps) {
    $seen=Invoke-CheckProgram $probe @($Report.URL)
    if($seen -ne $Report.Remote){throw "测试进程出口检查失败，实际 $seen，预期 $($Report.Remote)。"}
    if($Mode -eq 'Apps' -and (@(Get-AppNames $Apps) -notcontains 'curl.exe')){
        $direct=Read-PublicIP $Report.URL
        if($direct -ne $Report.Local){throw '对照进程未从本机出口联网。'}
    }
}
