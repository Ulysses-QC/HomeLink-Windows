. "$PSScriptRoot\DhcpDns.ps1"
$taskNames=@('HomeLink-Gateway-Boot','HomeLink-Gateway-Session','HomeLink-Gateway-Tray')
$ownerTag='HomeLink Hotspot Gateway v2'
$files=@('HomeLink-Hotspot.exe','HomeLink-WiFi.exe','HomeLink.Network.dll','Worker.ps1','Common.ps1',
    'Radio.ps1','Gateway.ps1','Sharing.ps1','Tunnel.ps1','Probe.ps1','Mihomo-LICENSE.txt',
    'Panel.ps1','Install.ps1','Control.ps1','Flow.ps1','DhcpDns.ps1','Monitor.ps1')

function Initialize-Store {
    if(![IO.Directory]::Exists($runtimeRoot)){
        $acl=[Security.AccessControl.DirectorySecurity]::new()
        $acl.SetAccessRuleProtection($true,$false)
        foreach($sid in 'S-1-5-18','S-1-5-32-544'){
            $identity=[Security.Principal.SecurityIdentifier]::new($sid)
            $rule=[Security.AccessControl.FileSystemAccessRule]::new($identity,'FullControl','ContainerInherit,ObjectInherit','None','Allow')
            $acl.AddAccessRule($rule)
        }
        $null=[IO.Directory]::CreateDirectory($runtimeRoot,$acl)
    }
    if((Get-Item -LiteralPath $runtimeRoot).Attributes -band [IO.FileAttributes]::ReparsePoint){throw '安装目录不能是链接。'}
    $current=Get-Acl -LiteralPath $runtimeRoot
    if(!$current.AreAccessRulesProtected){throw '安装目录未限制访问，请核对 Program Files 下的 HomeLinkGateway。'}
    foreach($rule in $current.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
        if($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin 'S-1-5-18','S-1-5-32-544'){
            throw '安装目录权限不符合要求。'
        }
    }
}

function Copy-Engine {
    $hashes=@{}
    foreach($name in $files){$hashes[$name]=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot $name)).Hash}
    if($hashes['HomeLink-Hotspot.exe'] -ne '91252A65F22B21FE9185872F38B58E793C994BD2A3749DF2327612C827EEF292'){
        throw '核心文件校验失败。请完整解压压缩包。'
    }
    $sha=[Security.Cryptography.SHA256]::Create()
    try{$fingerprint=[BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes(($hashes[$files] -join '')))).Replace('-','').Substring(0,20)}
    finally{$sha.Dispose()}
    $folder=Join-Path $runtimeRoot ('engine-'+$fingerprint)
    $null=[IO.Directory]::CreateDirectory($folder)
    if((Get-Item -LiteralPath $folder).Attributes -band [IO.FileAttributes]::ReparsePoint){throw '程序子目录不能是链接。'}
    foreach($name in $files){
        $dst=Join-Path $folder $name
        if([IO.File]::Exists($dst) -and (Get-FileHash -LiteralPath $dst).Hash -eq $hashes[$name]){continue}
        $tmp=Join-Path $folder ([guid]::NewGuid().ToString('N')+'.tmp')
        try{
            [IO.File]::Copy((Join-Path $PSScriptRoot $name),$tmp)
            if((Get-FileHash -LiteralPath $tmp).Hash -ne $hashes[$name]){throw "校验失败 $name"}
            if([IO.File]::Exists($dst)){[IO.File]::Replace($tmp,$dst,[NullString]::Value)}
            else{[IO.File]::Move($tmp,$dst)}
        }finally{if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)}}
    }
    return Join-Path $folder 'HomeLink-WiFi.exe'
}
function Get-ManagedTasks {
    try{
        $rootTasks=Get-ScheduledTask -TaskPath '\' -ErrorAction Stop
    }catch{
        if($_.CategoryInfo.Category -ne 'ObjectNotFound'){throw}
        # An empty scheduler root can be reported as "no matching objects".
        $rootTasks=Get-ScheduledTask -ErrorAction Stop
    }
    $list=@($rootTasks | Where-Object { $_.TaskPath -eq '\' -and $_.TaskName -in $taskNames })
    $pattern='^'+[regex]::Escape($runtimeRoot)+'\\engine-[0-9A-F]{20}\\HomeLink-WiFi\.exe$'
    foreach($task in $list){
        $argument=if($task.TaskName -eq $taskNames[2]){'--tray'}else{'--worker'}
        if($task.Description -ne $ownerTag -or $task.Actions.Count -ne 1 -or
            $task.Actions[0].Execute -notmatch $pattern -or $task.Actions[0].Arguments -ne $argument){
            throw "同名任务 $($task.TaskName) 的来源不匹配，已停止操作。"
        }
    }
    return $list
}
function Register-Workers([string]$Exe) {
    $account=[Security.Principal.WindowsIdentity]::GetCurrent().Name
    $common=New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval ([TimeSpan]::FromMinutes(1))
    foreach($name in $taskNames){
        $argument=if($name -eq $taskNames[2]){'--tray'}else{'--worker'}
        $action=New-ScheduledTaskAction -Execute $Exe -Argument $argument -WorkingDirectory (Split-Path -Parent $Exe)
        if($name -eq $taskNames[0]){
            $trigger=New-ScheduledTaskTrigger -AtStartup
            $principal=New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        }else{
            $trigger=New-ScheduledTaskTrigger -AtLogOn -User $account
            $principal=New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Highest
        }
        $null=Register-ScheduledTask -TaskName $name -TaskPath '\' -Description $ownerTag -Settings $common -Principal $principal -Trigger $trigger -Action $action -Force
    }
}
function Start-Workers {
    foreach($name in $taskNames[1],$taskNames[0]){
        $task=Get-ScheduledTask -TaskName $name -TaskPath '\'
        if($task.State -eq 'Disabled'){$null=Enable-ScheduledTask -InputObject $task}
        if($task.State -ne 'Running'){Start-ScheduledTask -TaskPath '\' -TaskName $name}
    }
}
function Wait-WorkersOff {
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $forced=$false
    while($watch.Elapsed.TotalSeconds -lt 45){
        $running=@(Get-ManagedTasks | Where-Object {
            $_.TaskName -ne $taskNames[2] -and $_.State -in 'Running','Queued'
        })
        if(!$running.Count){
            $lock=Get-RunLock
            if($lock){return $lock}
        }
        # Stop only our verified worker tasks, never the UI task, UU or a shared service.
        # If the radio might be live, leave the guard in place and wait for confirmation.
        if($running.Count -and !$forced -and $watch.Elapsed.TotalSeconds -ge 12 -and
           ![IO.File]::Exists((Join-Path $runtimeRoot 'radio.active'))){
            foreach($task in $running){
                Note "回收未退出的后台任务  $($task.TaskName)"
                Stop-ScheduledTask -InputObject $task -ErrorAction Stop
            }
            $forced=$true
        }
        Start-Sleep -Milliseconds 400
    }
    throw '等待后台退出已超过 45 秒。请确认 Windows 移动热点已关闭，查看日志后重试。配置与保护已保留。'
}
function Clear-PreviousSession {
    $radioMarker=Join-Path $runtimeRoot 'radio.active'
    $guard=[HotspotGuard]::new()
    try{Recover-PreviousRadio}finally{$guard.Dispose()}
}
function Stop-ManagedSession {
    $data=Read-Settings
    if($data){
        $data.Enabled=$false
        $data.Revision=[guid]::NewGuid().ToString('N')
        Save-Settings $data
    }
    # v2.0 retries the timeout marker every five seconds even when disabled.
    # Once the radio is down, retire that marker so the worker can exit normally.
    if(![IO.File]::Exists((Join-Path $runtimeRoot 'radio.active')) -and
        [IO.File]::Exists((Join-Path $runtimeRoot 'restore-timeout'))){
        Set-RadioIdle $false
    }
    $lock=Wait-WorkersOff
    try{Clear-PreviousSession}finally{$lock.Dispose()}
    Status '已停止 · 网关本机已恢复直连'
}
function Apply-Settings($Data) {
    Check-Settings $Data
    $tasks=@(Get-ManagedTasks)
    if($Data.AutoDns){
        try{Install-DhcpDriver}
        catch{
            $problem=$_.Exception.GetBaseException().Message
            Note "自动 DNS 组件准备失败  $problem"
            throw "自动 DNS 组件准备失败。$problem 可把官方 $driverArchive 放到启动程序旁重试，或取消勾选自动下发后保存。"
        }
    }
    $exe=Copy-Engine
    $old=Read-Settings
    $install=$tasks.Count -ne $taskNames.Count -or @($tasks | Where-Object {$_.Actions[0].Execute -ne $exe}).Count -gt 0
    if($install){
        $backup=@{}
        foreach($task in $tasks){$backup[$task.TaskName]=Export-ScheduledTask -TaskName $task.TaskName -TaskPath '\'}
        if($old -or $tasks.Count -or [IO.File]::Exists((Join-Path $runtimeRoot 'radio.active'))){
            Stop-ManagedSession
        }
        try{
            Register-Workers $exe
            Save-Settings $Data
        }catch{
            $failure=$_
            # Restore the encrypted settings even if task registration must be retried.
            if($old){Save-Settings $old}
            foreach($task in @(Get-ManagedTasks)){
                if($backup.ContainsKey($task.TaskName)){
                    $null=Register-ScheduledTask -TaskName $task.TaskName -TaskPath '\' -Xml $backup[$task.TaskName] -Force
                }else{Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath '\' -Confirm:$false}
            }
            if($old.Enabled -and $backup.ContainsKey($taskNames[0]) -and $backup.ContainsKey($taskNames[1])){Start-Workers}
            throw $failure
        }
    }else{
        Save-Settings $Data
    }
    if($install -or !$old.Enabled){Status '已保存，等待后台启动…'}
    Start-Workers
}
function Uninstall-Workers {
    $null=Get-ManagedTasks
    Stop-ManagedSession
    foreach($task in @(Get-ManagedTasks)){
        Unregister-ScheduledTask -InputObject $task -Confirm:$false -ErrorAction Stop
    }
    if(@(Get-ManagedTasks).Count){throw '还有后台任务未移除，已保留配置，请重试。'}
    if([IO.File]::Exists($settingsFile)){[IO.File]::Delete($settingsFile)}
    Remove-DhcpDriverFiles
    Status '已移除后台任务和保存的配置'
}
