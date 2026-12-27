#requires -Version 5.1
param([hashtable]$Session,[int]$PagePort,[string]$PageToken)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Engine.ps1"

# One worker owns the core, bridge and speed request for the full session.
# Only this worker may rebuild or stop a connection. The UI sends cancellation.
$mode=$Session.Mode
$link=$Session.Link
$server=$Session.Server
$apps=$Session.Apps
$script:tailAddress=$Session.TailAddress
$script:gatewayAddress=$Session.GatewayAddress
$role=switch($mode){
    'Incognito' {'Chrome 无痕'}
    'Global'    {'全局'}
    'Apps'      {'指定进程'}
    'Test'      {'测试出口'}
}
function Publish([string]$State,[string]$Message,$Report=$null) {
    # Replace a whole snapshot so the UI never mixes states from different attempts.
    $Session.Notice=@{State=$State;Message=$Message;Report=$Report;Role=$role}
}
function Publish-Ready($Report,[string]$Hint='') {
    if(!$Hint -and $mode -eq 'Incognito'){$Hint='在 Chrome 中点击 HomeLink 扩展'}
    if(!$Hint -and $mode -eq 'Apps'){$Hint='可同时使用无痕扩展'}
    Publish Ready "$role · $($Session.Channel)    $Hint`r`n本机直连 $($Report.Local)     远端出口 $($Report.Remote)" $Report
}
function Invoke-Speed($Report) {
    $progress=$Session.Speed
    try{
        Assert-Core
        if($mode -ne 'Test'){$Report=Measure-Exits $Report.Local}
        Assert-Running
        & "$PSScriptRoot\Speed.ps1" -Port $checkPort -Progress $progress -PagePort $PagePort -PageToken $PageToken -Report $Report
    }catch{
        $progress.Failure=$_.Exception.Message
        if($_.Exception -is [IO.InvalidDataException] -or $_.Exception -is [UnauthorizedAccessException]){throw}
    }finally{
        $progress.Done=$true
    }
}
function Test-RemoteWeb {
    # IP echo sites can fail independently. Keep working sessions running.
    foreach($site in 'https://www.baidu.com/','https://www.qq.com/'){
        Assert-Core
        $options=@('-q','-4','-fsS','--head','--connect-timeout','3','--max-time','5',
            '--ssl-revoke-best-effort','--socks5-hostname',"127.0.0.1:$checkPort",
            '--noproxy','localhost,127.0.0.1','-o','NUL','-w','%{http_code}',$site)
        $status=Invoke-CheckProgram "$env:windir\System32\curl.exe" $options
        if($status -match '^[23]\d\d$'){return $true}
    }
    return $false
}
function Watch-Link($Report) {
    $nextCheck=[datetime]::UtcNow.AddSeconds(60)
    $nextOwner=[datetime]::UtcNow.AddSeconds(5)
    $failures=0
    $round=0
    while(!$Session.Cancel){
        if($proc.HasExited -or ($bridgeTask -and $bridgeTask.IsCompleted) -or [datetime]::UtcNow -ge $nextOwner){
            Assert-Core
            $nextOwner=[datetime]::UtcNow.AddSeconds(5)
        }
        if($Session.Speed -and !$Session.Speed.Done){
            Invoke-Speed $Report
            $nextCheck=[datetime]::UtcNow
        }
        if([datetime]::UtcNow -lt $nextCheck){
            Start-Sleep -Milliseconds 200
            continue
        }
        Assert-Running
        $round++
        $nextCheck=[datetime]::UtcNow.AddSeconds(60)
        try{
            if($mode -eq 'Incognito' -and $round % 5 -eq 0){$fresh=Measure-Exits}
            else{$fresh=Measure-Exits $Report.Local}
        }catch{
            # A confirmed identical exit or inability to inspect the local listener
            # cannot be cleared by a successful HTTPS request.
            if($_.Exception -is [IO.InvalidDataException] -or $_.Exception -is [UnauthorizedAccessException]){throw}
            Assert-Running
            Assert-Core
            $nextCheck=[datetime]::UtcNow.AddSeconds(10)
            $problem=$_.Exception.Message
            try{Test-Endpoint $link $server}
            catch{
                # Retain the current proxy and routes while the upstream is unavailable.
                Publish Recovering "$role · 等待原通道恢复，10 秒后复查`r`n$($_.Exception.Message)"
                continue
            }
            if(Test-RemoteWeb){
                $failures=0
                $nextCheck=[datetime]::UtcNow.AddSeconds(60)
                Publish-Ready $Report '网页可达，出口 IP 暂未更新'
                continue
            }
            $failures++
            if($failures -ge 3){throw '通道端口可达，但连续三轮远端 HTTPS 检查失败。'}
            Publish Recovering "$role · 正在复查远端连接（$failures/3）`r`n$problem"
            continue
        }
        try{
            # The dedicated process must follow the TUN too. Check it after recovery,
            # on an IP change and at least every fifth successful health interval.
            if($mode -ne 'Incognito' -and ($round % 5 -eq 0 -or $fresh.Remote -ne $Report.Remote -or $Session.Notice.State -eq 'Recovering')){
                Verify-Routing $fresh $mode $apps
            }
        }catch{
            $failures++
            if($failures -ge 3){throw}
            Publish Recovering "$role · 正在复查系统路由（$failures/3）`r`n$($_.Exception.Message)"
            $nextCheck=[datetime]::UtcNow.AddSeconds(10)
            continue
        }
        Assert-Core
        $failures=0
        $Report=$fresh
        Publish-Ready $Report ('上次核验 '+(Get-Date -Format 'HH:mm:ss'))
    }
}

$retry=$Session.Login
$attempt=0
while(!$Session.Cancel){
    try{
        Publish Connecting "正在连接 $($Session.Channel) · $role"
        Test-Endpoint $link $server
        Assert-Running
        Publish Connecting '正在核对本机直连与远端出口…'
        Start-Core 'Test' $link $server $Session.Key $apps -ChromeProxy:($mode -ne 'Test')
        $report=Measure-Exits
        Assert-Running
        if($mode -in 'Apps','Global'){
            Publish Connecting "正在启用$role，核对实际路由…"
            Set-CoreMode $mode $link $server $Session.Key $apps
            Verify-Routing $report $mode $apps
        }
        Assert-Core
        Assert-Running
        if(!$retry){Save-Options $Session.Key $link $server $apps}
        if($mode -eq 'Test'){
            Invoke-Speed $report
            Publish Tested "已核对出口，临时连接已关闭`r`n本机直连 $($report.Local)     远端出口 $($report.Remote)" $report
            break
        }
        $retry=$true
        $attempt=0
        Publish-Ready $report
        Watch-Link $report
    }catch{
        if($Session.Cancel){break}
        $message=$_.Exception.Message
        if(!$retry -or $_.Exception -is [UnauthorizedAccessException]){Publish Error $message;break}
        $wait=@(10,20,30,60)[[Math]::Min($attempt,3)]
        $attempt++
        Publish Retry "正在恢复$role · $wait 秒后重试，点「关闭」取消`r`n$message"
    }finally{
        if($Session.Speed -and !$Session.Speed.Done){
            $Session.Speed.Failure='连接已中断'
            $Session.Speed.Done=$true
        }
        Stop-Link
    }
    if($Session.Cancel){break}
    $until=[datetime]::UtcNow.AddSeconds($wait)
    while(!$Session.Cancel -and [datetime]::UtcNow -lt $until){Start-Sleep -Milliseconds 200}
}
