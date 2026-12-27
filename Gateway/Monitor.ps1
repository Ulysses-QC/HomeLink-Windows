# The gateway owns WinRT and WFP. A short-lived, read-only runspace owns
# each potentially slow set of HTTPS requests. It never receives the pairing key.
function Assert-SessionWanted {
    $saved=Read-Settings
    if(!$saved.Enabled -or $saved.Revision -ne $sessionRevision){throw '热点已停用或设置已更新。'}
    if(!$proc -or $proc.HasExited -or !(Test-Mapping)){throw 'UU 映射或核心已停止。'}
}

function Assert-RunningGateway {
    if($manager.TetheringOperationalState.ToString() -ne 'On'){throw '热点已关闭。'}
    $guard.Verify()
    if($sessionAutoDns){Update-DhcpDns}
    if([datetime]::UtcNow -lt $script:verifyAt){return}
    Assert-HostRoute
    Assert-HotspotBinding
    $uplink=Get-WiredLink
    if($wired.InterfaceGuid -ne $uplink.InterfaceGuid -or $wired.ifIndex -ne $uplink.ifIndex -or
        $wired.NextHop -ne $uplink.NextHop){throw '有线网络已变更。'}
    Assert-TunnelIdentity
    $script:verifyAt=[datetime]::UtcNow.AddSeconds(15)
}

function Invoke-LineCheck {
    param(
        [ValidateSet('Compare','HostIP','Exit','Web','Proxy','WindowsDns')][string]$Operation,
        [switch]$Monitor
    )
    Assert-SessionWanted
    $context=@{
        Directory=$PSScriptRoot; Operation=$Operation; Api=$api; Secret=$secret
        ProxyPort=$checkPort; DnsPort=$dnsPort; Index=$tun.ifIndex; Exits=$exits
    }
    $check={
        param($Context)
        $ErrorActionPreference='Stop'
        $dir=$Context.Directory
        . "$dir\Common.ps1"
        . "$dir\Sharing.ps1"
        . "$dir\Probe.ps1"
        . "$dir\Flow.ps1"
        $api=$Context.Api
        $secret=$Context.Secret
        $checkPort=$Context.ProxyPort
        $dnsPort=$Context.DnsPort
        $tun=[pscustomobject]@{ifIndex=$Context.Index}
        switch($Context.Operation){
            'Compare'    {Measure-Exits}
            'HostIP'     {Get-HostExit $Context.Exits}
            'Exit'       {Test-TunnelExit $Context.Exits}
            'Web'        {Test-TunnelWeb $Context.Exits}
            'Proxy'      {Test-ProxyTransport}
            'WindowsDns' {Test-HotspotDns}
        }
    }
    $limit=switch($Operation){
        'Compare' {30}
        'Proxy' {14}
        'WindowsDns' {7}
        default {22}
    }
    $job=$null
    $pipe=[PowerShell]::Create()
    try{
        $null=$pipe.AddScript($check.ToString()).AddArgument($context)
        $timer=[Diagnostics.Stopwatch]::StartNew()
        $job=$pipe.BeginInvoke()
        $nextPoll=0
        while(!$job.AsyncWaitHandle.WaitOne(450)){
            if($timer.ElapsedMilliseconds -ge $nextPoll){
                Assert-SessionWanted
                if($Monitor){Assert-RunningGateway}
                $nextPoll=$timer.ElapsedMilliseconds+1800
            }
            if($timer.Elapsed.TotalSeconds -ge $limit){
                Note "线路检测 $Operation 达到 $limit 秒总时限。"
                if($Operation -eq 'Compare'){throw '两地出口比对超时，稍后重试。'}
                return
            }
        }
        $result=$pipe.EndInvoke($job)
        if($pipe.HadErrors){throw $pipe.Streams.Error[0]}
        if($result.Count){return $result[0]}
    }catch{
        # Seal before canceling a pending probe if the session is being torn down.
        if($guard){$guard.Seal()}
        throw
    }finally{
        if($job -and !$job.IsCompleted){$pipe.Stop()}
        $pipe.Dispose()
    }
}
