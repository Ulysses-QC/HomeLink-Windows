# Use the network adapter ID, since Windows can give the tunnel an arbitrary profile name.
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$networkInfo=[Windows.Networking.Connectivity.NetworkInformation,Windows.Networking.Connectivity,ContentType=WindowsRuntime]
$managerType=[Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager,Windows.Networking.NetworkOperators,ContentType=WindowsRuntime]
$resultType=[Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult,Windows.Networking.NetworkOperators,ContentType=WindowsRuntime]
$band24=[Windows.Networking.NetworkOperators.TetheringWiFiBand,Windows.Networking.NetworkOperators,ContentType=WindowsRuntime]::TwoPointFourGigahertz

function Get-ShareManager([guid]$Id) {
    $profile=$networkInfo::GetConnectionProfiles() | Where-Object {
        $_.NetworkAdapter -and $_.NetworkAdapter.NetworkAdapterId -eq $Id
    } | Select-Object -First 1
    if($profile){return $managerType::CreateFromConnectionProfile($profile)}
}

function Wait-Radio($Operation,[switch]$Configure) {
    # Windows PowerShell 5.1 sees some native IAsyncAction implementations as
    # __ComObject. Resolve the correct overload before passing the operation.
    $methods=[System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1
    }
    if($Configure){
        $method=$methods | Where-Object {
            !$_.IsGenericMethod -and $_.GetParameters()[0].ParameterType.FullName -eq 'Windows.Foundation.IAsyncAction'
        } | Select-Object -First 1
        $timeout=5000
    }else{
        $generic=$methods | Where-Object {
            $_.IsGenericMethod -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation' + [char]96 + '1'
        } | Select-Object -First 1
        $method=$generic.MakeGenericMethod($resultType)
        $timeout=30000
    }
    $task=$method.Invoke($null,@($Operation))
    if(!$task.Wait($timeout)){
        try{$Operation.Cancel()}catch{}
        throw "Windows 热点操作超过 $($timeout/1000) 秒。"
    }
    if(!$Configure -and $task.Result.Status.ToString() -ne 'Success'){
        throw "Windows 热点操作失败  $($task.Result.Status)  $($task.Result.AdditionalErrorMessage)"
    }
}

function New-RadioPlan($Manager,$Settings) {
    if(!$Manager){throw '无法读取有线网卡的 Windows 网络配置文件。'}
    if($Manager.TetheringOperationalState.ToString() -ne 'Off'){throw '请先关闭本机原有的移动热点，再启动 HomeLink。'}
    $original=$Manager.GetCurrentAccessPointConfiguration()
    if(!$original.IsBandSupported($band24)){throw 'Windows 未报告 2.4 GHz 热点支持。请检查 Wi-Fi 开关及无线网卡驱动。'}
    $config=[Windows.Networking.NetworkOperators.NetworkOperatorTetheringSessionAccessPointConfiguration,Windows.Networking.NetworkOperators,ContentType=WindowsRuntime]::new()
    $config.Ssid=$Settings.Ssid
    $config.Passphrase=$Settings.Password
    $config.Band=$band24
    if($config.PSObject.Properties['AuthenticationKind']){$config.AuthenticationKind='Wpa2'}
    return [pscustomobject]@{Config=$config;Started=$false}
}

function Start-Radio($Manager,$Plan) {
    if($Manager.TetheringOperationalState.ToString() -ne 'Off'){throw '检测到其他热点会话，停止启动。'}
    $Plan.Started=$true
    Wait-Radio ($Manager.StartTetheringAsync($Plan.Config))
    if($Manager.TetheringOperationalState.ToString() -ne 'On'){throw 'Windows 热点未进入运行状态。'}
}

function Stop-Radio($Manager,$Plan) {
    if(!$Manager -or !$Plan){return}
    if($Plan.Started -and $Manager.TetheringOperationalState.ToString() -ne 'Off'){
        Wait-Radio ($Manager.StopTetheringAsync())
    }
    if($Manager.TetheringOperationalState.ToString() -ne 'Off'){throw 'Windows 尚未关闭本次热点。'}
    $Plan.Started=$false
}

function Set-RadioIdle([bool]$Running) {
    $marker=Join-Path $runtimeRoot 'restore-timeout'
    if(!$Running -and ![IO.File]::Exists($marker)){return}
    try{
        $enabled=$managerType::IsNoConnectionsTimeoutEnabled()
        if($Running){
            if($enabled){
                [IO.File]::WriteAllText($marker,'1')
                Wait-Radio ($managerType::DisableNoConnectionsTimeoutAsync()) -Configure
            }
        }else{
            # A v2.0 call may already have succeeded before its AsTask failed.
            if(!$enabled){
                Wait-Radio ($managerType::EnableNoConnectionsTimeoutAsync()) -Configure
                if(!$managerType::IsNoConnectionsTimeoutEnabled()){throw 'Windows 尚未恢复空闲超时。'}
            }
            [IO.File]::Delete($marker)
        }
    }catch{
        # Power saving is optional. It must never hold the WFP cleanup lock.
        $step=if($Running){'暂停'}else{'恢复'}
        Note ("未能"+$step+"热点空闲超时，继续处理热点及转发保护。"+$_.Exception.GetBaseException().Message)
    }
}
