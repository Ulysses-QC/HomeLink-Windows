# The two driver files are installed only by the settings panel, never downloaded
# by the SYSTEM worker. The SHA-256 pins are for the upstream 2.2.2-A x64 release.
$driverArchive='WinDivert-2.2.2-A.zip'
$driverUrl='https://github.com/basil00/WinDivert/releases/download/v2.2.2/WinDivert-2.2.2-A.zip'
$archiveHash='63CB41763BB4B20F600B6DE04E991A9C2BE73279E317D4D82F237B150C5F3F15'
$driverHashes=@{
    'WinDivert.dll'='C1E060EE19444A259B2162F8AF0F3FE8C4428A1C6F694DCE20DE194AC8D7D9A2'
    'WinDivert64.sys'='8DA085332782708D8767BCACE5327A6EC7283C17CFB85E40B03CD2323A90DDC2'
}

function Get-DriverFolder {
    $folder=Join-Path $runtimeRoot 'WinDivert-2.2.2-A-x64'
    if((Test-Path -LiteralPath $folder) -and ((Get-Item -LiteralPath $folder).Attributes -band [IO.FileAttributes]::ReparsePoint)){
        throw '驱动目录不能是链接。'
    }
    return $folder
}

function Test-DriverFiles([string]$Directory) {
    foreach($file in $driverHashes.Keys){
        $item=Join-Path $Directory $file
        if(![IO.File]::Exists($item)){return $false}
        if((Get-Item -LiteralPath $item).Attributes -band [IO.FileAttributes]::ReparsePoint){throw '驱动文件不能是链接。'}
        if((Get-FileHash -LiteralPath $item -Algorithm SHA256).Hash -ne $driverHashes[$file]){return $false}
    }
    return $true
}

function Get-DriverPackage {
    $offline=Join-Path $PSScriptRoot $driverArchive
    if([IO.File]::Exists($offline)){
        if((Get-Item -LiteralPath $offline).Length -gt 8MB){throw '离线驱动包过大。'}
        return ,[IO.File]::ReadAllBytes($offline)
    }
    Note '首次开启自动 DNS，正在从 WinDivert 官方 GitHub 下载 2.2.2-A。'
    Add-Type -AssemblyName System.Net.Http
    $http=[Net.Http.HttpClient]::new()
    try{
        $http.Timeout=[timespan]::FromSeconds(35)
        $http.MaxResponseContentBufferSize=8MB
        $http.DefaultRequestHeaders.UserAgent.ParseAdd('HomeLink-Hotspot/2.7')
        return ,$http.GetByteArrayAsync($driverUrl).GetAwaiter().GetResult()
    }finally{$http.Dispose()}
}

function Install-DhcpDriver {
    $folder=Get-DriverFolder
    if(Test-DriverFiles $folder){return}
    $bytes=Get-DriverPackage
    $sha=[Security.Cryptography.SHA256]::Create()
    try{$digest=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')}
    finally{$sha.Dispose()}
    if($digest -ne $archiveHash){throw 'WinDivert 官方压缩包 SHA-256 不匹配。'}
    Add-Type -AssemblyName System.IO.Compression
    $stream=[IO.MemoryStream]::new($bytes,$false)
    $stage=Join-Path $runtimeRoot ('dhcp-'+[guid]::NewGuid().ToString('N'))
    $null=[IO.Directory]::CreateDirectory($stage)
    try{
        $zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Read)
        foreach($file in $driverHashes.Keys){
            $entry=@($zip.Entries | Where-Object {$_.FullName.Replace('\','/') -like "*/x64/$file"})
            if($entry.Count -ne 1){throw "驱动包内缺少唯一的 x64/$file。"}
            $read=$entry[0].Open()
            try{
                $target=[IO.File]::Open((Join-Path $stage $file),'CreateNew','Write','None')
                try{$read.CopyTo($target)}finally{$target.Dispose()}
            }finally{$read.Dispose()}
        }
        if(!(Test-DriverFiles $stage)){throw 'x64 组件哈希不符。'}
        $signed=Get-AuthenticodeSignature -LiteralPath (Join-Path $stage 'WinDivert64.sys')
        if($signed.Status -ne 'Valid'){throw "驱动数字签名校验失败 $($signed.Status)。"}
        $null=[IO.Directory]::CreateDirectory($folder)
        foreach($file in $driverHashes.Keys){
            $dst=Join-Path $folder $file
            if([IO.File]::Exists($dst)){
                if((Get-FileHash -LiteralPath $dst).Hash -ne $driverHashes[$file]){throw "已有同名组件与官方版本不匹配 $file。"}
            }else{[IO.File]::Move((Join-Path $stage $file),$dst)}
        }
        if(!(Test-DriverFiles $folder)){throw '驱动落盘校验失败。'}
        Note '已校验 WinDivert 官方包、x64 组件和驱动数字签名。'
    }finally{
        if($zip){$zip.Dispose()}
        $stream.Dispose()
        foreach($file in $driverHashes.Keys){[IO.File]::Delete((Join-Path $stage $file))}
        [IO.Directory]::Delete($stage)
    }
}

function Remove-DhcpDriverFiles {
    # Never stop a shared WinDivert service or delete another program's files.
    try{
        $folder=Get-DriverFolder
        if(![IO.Directory]::Exists($folder)){return}
        foreach($file in $driverHashes.Keys){
            $item=Join-Path $folder $file
            if([IO.File]::Exists($item) -and (Get-FileHash -LiteralPath $item).Hash -eq $driverHashes[$file]){
                [IO.File]::Delete($item)
            }
        }
        if(![IO.Directory]::GetFileSystemEntries($folder).Length){[IO.Directory]::Delete($folder)}
    }catch{Note '驱动文件仍被占用，重启后可再点「移除后台」清理。'}
}

function Start-HotspotDnsProbe {
    Assert-ProbePath $tunPeer
    $site='ipv4.icanhazip.com'
    $script:dnsQueries=@{}
    $dnsQueries.Tun=[TunnelProbe]::QueryAsync($site,$tunPeer,53)
    $dnsQueries.Core=[TunnelProbe]::QueryAsync($site,'127.0.0.1',$dnsPort)
}

function Receive-HotspotDnsProbe {
    # Always observe both results, even when the first query failed.
    $answers=@{}
    $errors=@()
    foreach($leg in $dnsQueries.Keys){
        $task=$dnsQueries[$leg]
        try{$answers[$leg]=$task.GetAwaiter().GetResult()}
        catch{$errors+="$leg $($_.Exception.GetBaseException().Message)"}
        finally{$task.Dispose()}
    }
    $script:dnsQueries=$null
    if($errors.Count){throw ($errors -join '，')}
    if($answers.Tun -notmatch '^198\.19\.246\.\d+$' -or $answers.Tun -ne $answers.Core){
        throw '热点 DNS 未返回同一核心的映射。'
    }
    return $answers.Tun
}

function Open-DhcpDnsWorker {
    $folder=Get-DriverFolder
    if(!(Test-DriverFiles $folder)){throw '缺少已校验的驱动文件，请在设置窗口重新保存。'}
    $worker=[HotspotDhcp]::new($folder)
    try{
        # At initial startup Sharing.ps1 binds when the radio becomes available.
        if($downstream){$worker.Bind($downstream.ifIndex)}
        if($worker.Failure){throw $worker.Failure}
    }catch{$worker.Dispose();throw}
    $script:dhcp=$worker
}

function Close-DhcpDnsWorker {
    if(!$dhcp){return}
    $dhcp.Dispose()
    $null=Get-DhcpStatus
    foreach($field in @($dhcpHistory.Keys)){$dhcpHistory[$field]+=$dhcp.$field}
    $script:dhcp=$null
}

function Start-DhcpDns {
    $script:dhcpHistory=@{Offers=0L;Acks=0L;Skipped=0L;Missed=0L}
    $script:dhcpRetryAt=[datetime]::MinValue
    $script:dhcpReopens=0
    $script:dnsFailures=0
    Start-HotspotDnsProbe
    $address=Receive-HotspotDnsProbe
    Assert-ProbePath $address
    try{Open-DhcpDnsWorker}
    catch{throw ("自动 DNS 启动失败，暂缓广播。"+$_.Exception.GetBaseException().Message)}
    $script:dnsCheckAt=[datetime]::UtcNow.AddSeconds(30)
    Note "已启用热点 DHCP 选项 6，等候下发 DNS $tunPeer。网关 192.168.137.1。"
}

function Stop-DhcpDns {
    try{Close-DhcpDnsWorker}
    finally{
        # These two requests run concurrently with a 2.2-second UDP timeout.
        if($dnsQueries){try{$null=Receive-HotspotDnsProbe}catch{}}
    }
}

function Update-DhcpDns {
    $now=[datetime]::UtcNow
    if($dhcp -and ($dhcp.Failure -or $dhcp.MissedInRow -ge 2)){
        if($dhcp.Failure){Note "自动 DNS 组件中断。$($dhcp.Failure)"}
        else{Note '连续多次热点租约回复未写入 DNS，重新加载组件。'}
        Close-DhcpDnsWorker
    }
    if(!$dhcp -and $now -ge $dhcpRetryAt){
        if(!$dhcpReopens -or $now -ge $dhcpWindowEnd){
            $script:dhcpWindowEnd=$now.AddMinutes(1)
            $script:dhcpReopens=0
        }
        if($dhcpReopens -ge 2){throw '自动 DNS 组件反复异常，重建热点以重新分配租约。'}
        $script:dhcpReopens++
        try{
            Open-DhcpDnsWorker
            Note "自动 DNS 已重新绑定热点接口 $($downstream.ifIndex)，等待新的租约回复。"
            $script:dnsCheckAt=$now
        }catch{
            Note ("自动 DNS 暂未恢复，5 秒后重试。"+$_.Exception.GetBaseException().Message)
            $script:dhcpRetryAt=$now.AddSeconds(5)
        }
    }
    if(!$dnsQueries){
        if($now -ge $dnsCheckAt){Start-HotspotDnsProbe}
        return
    }
    if(!$dnsQueries.Tun.IsCompleted -or !$dnsQueries.Core.IsCompleted){return}
    try{$address=Receive-HotspotDnsProbe}
    catch{
        $script:dnsFailures++
        Note "热点 DNS $tunPeer 核验失败 $dnsFailures/3。$($_.Exception.GetBaseException().Message)"
        if($dnsFailures -ge 3){throw '热点 DNS 连续三次核验失败，重建隧道和热点。'}
        $script:dnsCheckAt=$now.AddSeconds(5)
        return
    }
    Assert-ProbePath $address
    if($dnsFailures){Note "热点 DNS $tunPeer 已恢复。"}
    $script:dnsFailures=0
    $script:dnsCheckAt=$now.AddSeconds(30)
}

function Get-DhcpStatus {
    if(!$dhcp){return '自动 DNS 组件恢复中'}
    foreach($eventLine in $dhcp.DrainEvents()){Note $eventLine}
    $offers=$dhcpHistory.Offers+$dhcp.Offers
    $acks=$dhcpHistory.Acks+$dhcp.Acks
    $skipped=$dhcpHistory.Skipped+$dhcp.Skipped
    $missed=$dhcpHistory.Missed+$dhcp.Missed
    $counts="OFFER $offers  ACK $acks  原样转交 $skipped（其中热点租约未改写 $missed）"
    if($script:dhcpCounts -ne $counts){
        $script:dhcpCounts=$counts
        Note "热点 DHCP 选项 6 → $tunPeer  本次会话累计 $counts"
    }
    if($dhcp.Failure){return '自动 DNS 组件恢复中'}
    if($dnsFailures){return "DNS $tunPeer 正在复核 $dnsFailures/3"}
    if($dhcp.MissedInRow){return '热点租约回复未写入 DNS，等待重试'}
    if($dhcp.Acks){return "DNS $tunPeer · ACK $acks"}
    if($dhcp.Offers){return '已发送 DHCP OFFER，等待 ACK'}
    return '自动 DNS 就绪，等待租约'
}
