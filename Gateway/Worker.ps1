#requires -Version 5.1
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Tunnel.ps1"
. "$PSScriptRoot\Sharing.ps1"
. "$PSScriptRoot\Radio.ps1"
. "$PSScriptRoot\Gateway.ps1"
. "$PSScriptRoot\Flow.ps1"
Add-Type -Path (Join-Path $PSScriptRoot 'HomeLink.Network.dll')
$radioMarker=Join-Path $runtimeRoot 'radio.active'
$interactiveMarker=Join-Path $runtimeRoot 'interactive.ready'
$boot=[Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0
$failures=0
$logChecked=$false
$clean=$false
$lock=$null
Reset-GatewayState

function Test-InteractiveStandby {
    return [IO.File]::Exists($interactiveMarker) -and
        [IO.File]::GetLastWriteTimeUtc($interactiveMarker) -gt [datetime]::UtcNow.AddSeconds(-15)
}
function Invoke-GatewayCycle($Settings) {
    $script:clean=$false
    $script:guard=[HotspotGuard]::new()
    Recover-PreviousRadio
    if(!$Settings.Enabled){return}
    Check-Settings $Settings
    if(!(Test-Mapping)){Status '等待 UU 映射 127.0.0.1:29876 · 热点关闭';return}
    Start-Gateway $Settings
    $script:failures=0
    Watch-Gateway $Settings
}

try{
    while($true){
        if(!$boot){[IO.File]::WriteAllText($interactiveMarker,'1')}
        $cfg=Read-Settings
        if(!$cfg){break}
        if($boot -and (Test-InteractiveStandby)){
            # Prefer the logged-in user's WinRT context while waiting for UU.
            # A working boot session stays in Watch-Gateway until it stops.
            if($lock){$lock.Dispose();$lock=$null}
            if(!$cfg.Enabled){break}
            Start-Sleep -Seconds 4
            continue
        }
        if(!$lock){$lock=Get-RunLock}
        if(!$lock){
            if(!$cfg.Enabled){break}
            Start-Sleep -Seconds 4
            continue
        }
        if(!$logChecked -and $cfg.Enabled){
            $logChecked=$true
            try{Start-LogSession -Automatic}
            catch{Note '无法确认开机时间或清空上次开机的日志，继续运行。'}
        }
        if(!$cfg.Enabled -and $clean){Status '已停止 · 网关本机已恢复直连';break}
        if($cfg.Enabled -and $clean -and !(Test-Mapping)){
            Status '等待 UU 映射 127.0.0.1:29876 · 热点关闭'
            Start-Sleep -Seconds 4
            continue
        }
        $errorText=''
        try{Invoke-GatewayCycle $cfg}
        catch{
            $errorText="$([IO.Path]::GetFileName($_.InvocationInfo.ScriptName)) $($_.InvocationInfo.ScriptLineNumber)  $($_.Exception.GetBaseException().Message)"
            $failures++
        }finally{
            $clean=Stop-Gateway
        }
        if(!$clean){
            Status ("正在恢复上次会话 · 等待热点关闭或保护规则清理  "+$errorText)
            Start-Sleep -Seconds 5
        }elseif($errorText){
            $latest=Read-Settings
            if(!$latest.Enabled){Status '已停止 · 网关本机已恢复直连';break}
            if($latest.Revision -ne $cfg.Revision){continue}
            $delay=[Math]::Min(30,5*[int]$failures)
            Status "热点已关闭 · $delay 秒后重试 · $errorText"
            for($i=0;$i -lt $delay;$i++){
                if($boot -and (Test-InteractiveStandby)){break}
                $updated=Read-Settings
                if(!$updated.Enabled -or $updated.Revision -ne $cfg.Revision){break}
                Start-Sleep -Seconds 1
            }
        }elseif(!$cfg.Enabled){
            Status '已停止 · 网关本机已恢复直连'
            break
        }else{Start-Sleep -Seconds 2}
    }
}catch{
    if($lock){Note ("后台异常  "+$_.Exception.GetBaseException().Message)}
    exit 1
}finally{
    if($lock){$lock.Dispose()}
}
