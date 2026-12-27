#requires -Version 5.1
param([int]$PagePort,[string]$PageToken,[string]$LaunchMode='Open')
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$lock=New-Object Threading.Mutex($false,'Local\HomeLinkDesktopPanel')
try{$owned=$lock.WaitOne(0)}catch [Threading.AbandonedMutexException]{$owned=$true}
if(!$owned){
    [void][Windows.Forms.MessageBox]::Show('控制面板已打开，请查看系统托盘。')
    exit
}
$script:result=0
$script:admin=([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$runKey='Software\Microsoft\Windows\CurrentVersion\Run'
$exe=Join-Path $PSScriptRoot 'HomeLink.exe'
$runCommand='"'+$exe+'" --tray'
function Set-Login([bool]$Enabled) {
    $key=[Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($runKey)
    try{
        if($Enabled){$key.SetValue('HomeLinkDesktop',$runCommand)}
        else{$key.DeleteValue('HomeLinkDesktop',$false)}
        $login.Checked=($key.GetValue('HomeLinkDesktop') -eq $runCommand)
    }finally{$key.Dispose()}
}
function Initialize-Login {
    $marker=Join-Path $work 'startup-initialized'
    $login.Checked=([Microsoft.Win32.Registry]::GetValue("HKEY_CURRENT_USER\$runKey",'HomeLinkDesktop','') -eq $runCommand)
    if($LaunchMode -eq 'Open' -and !(Test-Path -LiteralPath $marker)){
        Set-Login $true
        [IO.File]::WriteAllText($marker,'1')
    }
}
function Open-Panel {
    $script:restoring=$true
    try{
        $form.Show()
        $form.WindowState='Normal'
    }finally{$script:restoring=$false}
    $form.Activate()
}
function Exit-Panel {
    if($watch){$watch.Stop()}
    [Windows.Forms.Application]::ExitThread()
}
function Update-Tray {
    $state=if(!$script:session){'未连接'}
        elseif($session.Cancel){'正在关闭'}
        elseif($session.Notice.State -eq 'Ready'){"$($session.Notice.Role) · $($channel.SelectedItem)"}
        elseif($session.Notice.State -eq 'Retry'){"等待 $($channel.SelectedItem) · 自动重试中"}
        elseif($session.Notice.State -eq 'Recovering'){"$($channel.SelectedItem) · 连接异常，正在复查"}
        elseif($session.Mode -eq 'Test'){'测试出口'}
        else{"正在连接 $($channel.SelectedItem)"}
    $tray.Text="HomeLink · $state"
    $disconnect.Text=if($session.Notice.State -in 'Retry','Connecting','Recovering'){'取消连接'}else{'断开连接'}
    $disconnect.Enabled=[bool]$script:session
}
function Initialize-Tray {
    $script:signal=[Threading.EventWaitHandle]::OpenExisting('Local\HomeLinkDesktopShow')
    $script:icon=[Drawing.Icon]::ExtractAssociatedIcon($exe)
    $form.Icon=$icon
    $script:menu=[Windows.Forms.ContextMenuStrip]::new()
    $showItem=$menu.Items.Add('打开 HomeLink')
    $showItem.Add_Click({Open-Panel})
    $script:disconnect=$menu.Items.Add('断开连接')
    $disconnect.Add_Click({Action 'Off'})
    $null=$menu.Items.Add([Windows.Forms.ToolStripSeparator]::new())
    $exitItem=$menu.Items.Add('退出 HomeLink')
    $exitItem.Add_Click({Exit-Panel})
    $script:tray=[Windows.Forms.NotifyIcon]::new()
    $tray.Icon=$icon
    $tray.ContextMenuStrip=$menu
    $tray.Add_MouseDoubleClick({if($_.Button -eq 'Left'){Open-Panel}})
    Update-Tray
    $tray.Visible=$true
    $form.Add_Resize({if(!$script:restoring -and $form.WindowState -eq 'Minimized'){$form.Hide()}})
    $form.Add_FormClosed({Exit-Panel})
}
function Control($Kind,$Text,$X,$Y,$Width,$Height) {
    $item=New-Object ("System.Windows.Forms."+$Kind)
    $item.Text=$Text
    $item.SetBounds($X,$Y,$Width,$Height)
    if($Kind -eq 'Button'){
        $item.FlatStyle='Flat'
        $item.FlatAppearance.BorderSize=0
        $item.BackColor=[Drawing.Color]::FromArgb(222,231,238)
        $item.Cursor=[Windows.Forms.Cursors]::Hand
    }
    $form.Controls.Add($item)
    return $item
}
function Show-Message([string]$Message,[bool]$Fail=$false){
    $status.ForeColor=if($Fail){[Drawing.Color]::Firebrick}else{[Drawing.Color]::FromArgb(23,81,90)}
    $status.Text=$Message
    $status.Refresh()
}
function Get-Channel {
    return @('TS','UU','Gateway')[$channel.SelectedIndex]
}
function Select-Address {
    switch (Get-Channel) {
        'Gateway' {
            $addressLabel.Text='热点网关局域网 IPv4    ·    TCP 39876'
            $address.Text=$script:gatewayAddress
        }
        'TS' {
            $addressLabel.Text='远端出口 Tailscale IPv4'
            $address.Text=$script:tailAddress
        }
        'UU' {
            $addressLabel.Text='本机 UU 映射'
            $address.Text='127.0.0.1:29876'
        }
    }
    Refresh-Field
}
function Refresh-Field {
    $address.Enabled=($channel.SelectedIndex -ne 1 -and !$script:session)
    $address.BackColor=if($address.Enabled){[Drawing.Color]::White}else{[Drawing.Color]::FromArgb(227,231,235)}
}
function Enable-Controls {
    foreach($box in $pair,$channel,$processNames,$choose){$box.Enabled=!$script:session}
    $available=!$script:speedData -and !$session.Cancel
    foreach($button in $per,$full,$privateButton){$button.Enabled=$available}
    $test.Enabled=$available -and (!$script:session -or $session.Notice.State -eq 'Ready')
    Refresh-Field
    Update-Tray
}
function Format-Measurement($Value,[string]$Unit) {
    if($null -eq $Value){return '—'}
    return "$Value $Unit"
}
function Start-Speed {
    $script:speedData=[hashtable]::Synchronized(@{Stage='核对出口'})
    $Session.Speed=$speedData
    Update-Speed
    Enable-Controls
}
function Update-Speed {
    $p=$script:speedData
    $down.Text='下载   '+(Format-Measurement $p.Down 'Mbps')
    $up.Text='上传   '+(Format-Measurement $p.Up 'Mbps')
    $latency.Text='延迟   '+(Format-Measurement $p.Latency 'ms')
    $speedNote.Text=if(!$p.Done){'USTC IPv4   ·   '+$p.Stage+'…'}
        elseif($p.Failure){'USTC IPv4   ·   '+$p.Failure}
        elseif($null -eq $p.Up -or $null -eq $p.Down -or $null -eq $p.Latency){'USTC IPv4   ·   — 表示本次没有有效结果'}
        else{'USTC IPv4   ·   test.ustc.edu.cn'}
    if($p.Done){
        $script:speedData=$null
        Enable-Controls
    }
}
function Cancel-Session {
    if(!$script:session){return}
    $Session.Cancel=$true
    if($Session.Speed){
        $Session.Speed.Cancel=$true
        if($Session.Speed.Client){try{$Session.Speed.Client.Close()}catch{}}
    }
    Show-Message '正在关闭当前连接…'
    Enable-Controls
}
function Start-Session([string]$Mode,[bool]$LoginStart) {
    $script:session=[hashtable]::Synchronized(@{
        Mode=$Mode;Login=$LoginStart;Cancel=$false;Link=(Get-Channel);Channel=$channel.SelectedItem
        Key=$pair.Text.Trim().ToUpperInvariant();Server=$address.Text.Trim();Apps=$processNames.Text.Trim()
        GatewayAddress=$script:gatewayAddress;TailAddress=$script:tailAddress
    })
    if($Mode -eq 'Test'){Start-Speed}
    try{
        $script:worker=[powershell]::Create()
        $null=$worker.AddCommand((Join-Path $PSScriptRoot 'Connection.ps1'))
        $null=$worker.AddParameter('Session',$Session).AddParameter('PagePort',$PagePort).AddParameter('PageToken',$PageToken)
        $script:pending=$worker.BeginInvoke()
    }catch{
        if($worker){$worker.Dispose()}
        $script:worker=$script:session=$script:speedData=$null
        throw
    }
    Show-Message "正在连接 $($channel.SelectedItem)，点「关闭」可取消。"
    Enable-Controls
}
function Finish-Session {
    $cancelled=$Session.Cancel
    $notice=$Session.Notice
    try{
        $null=$worker.EndInvoke($pending)
        if($cancelled){Show-Message '已关闭    使用原有网络'}
        elseif($notice){Show-Message $notice.Message ($notice.State -eq 'Error')}
    }catch{
        Show-Message $_.Exception.GetBaseException().Message $true
        $script:nextMode=$null
    }finally{
        $worker.Dispose()
        $script:worker=$script:pending=$script:session=$script:lastNotice=$null
        if($speedData){$speedData.Done=$true;Update-Speed}
        Enable-Controls
    }
    if($script:nextMode){
        $next=$script:nextMode
        $script:nextMode=$null
        Action $next
    }
}
function Update-Session {
    if(!$script:pending){return}
    if($script:pending.IsCompleted){Finish-Session;return}
    if($session.Cancel){return}
    $notice=$Session.Notice
    if($notice -and $notice -ne $script:lastNotice){
        $script:lastNotice=$notice
        Show-Message $notice.Message ($notice.State -in 'Error','Recovering','Retry')
        Enable-Controls
    }
    if($speedData){Update-Speed}
}
function Action([string]$Mode,[bool]$LoginStart=$false) {
    if($Mode -eq 'Off'){
        $script:nextMode=$null
        Cancel-Session
        return
    }
    if($script:session -and ($session.Cancel -or $speedData)){return}
    if($Mode -eq 'Test' -and $script:session -and $session.Notice.State -eq 'Ready'){
        Start-Speed
        return
    }
    try{
        $link=Get-Channel
        $server=$address.Text.Trim()
        $code=$pair.Text.Trim().ToUpperInvariant()
        $apps=$processNames.Text.Trim()
        if($Mode -eq 'Apps' -and !(Get-AppNames $apps)){throw '请选择或填写 .exe 文件名。'}
        if($link -eq 'TS' -and !(Test-OverlayIP $server)){throw '请填写远端出口主机的 Tailscale IPv4。'}
        if($link -eq 'Gateway' -and !(Test-GatewayIP $server)){throw '请填写热点网关的局域网 IPv4 地址。'}
        if($code -notmatch '^[A-F0-9]{64}$'){throw '请粘贴远端出口生成的 64 位配对码。'}
        if($script:session){
            if($session.Mode -eq $Mode -and $session.Notice.State -eq 'Ready'){
                Show-Message $session.Notice.Message
                return
            }
            $script:nextMode=$Mode
            Cancel-Session
            return
        }
        if($Mode -in 'Apps','Global' -and !$script:admin){
            # Pass unsaved edits to the elevated panel using the same user-bound encryption.
            Save-Options $code $link $server $apps $handoff
            $script:result=if($Mode -eq 'Apps'){31}else{32}
            Exit-Panel
            return
        }
        Start-Session $Mode $LoginStart
    }catch{
        Show-Message $_.Exception.Message $true
        Enable-Controls
    }
}
try{
    . "$PSScriptRoot\Engine.ps1"
    Initialize-Engine
    $handoff=Join-Path $work 'pending-mode.json'
    $script:session=$null
    $stopSignal=[Threading.EventWaitHandle]::new($false,'AutoReset','Local\HomeLinkDesktopDisconnect')
    $form=New-Object Windows.Forms.Form
    $form.Text='HomeLink  |  本机 ⇄ 远端出口'
    $form.Font=New-Object Drawing.Font('Microsoft YaHei UI',10)
    $form.AutoScaleMode='Dpi'
    $form.AutoScaleDimensions=New-Object Drawing.SizeF(96,96)
    $form.BackColor=[Drawing.Color]::FromArgb(244,247,250)
    $form.ForeColor=[Drawing.Color]::FromArgb(27,45,62)
    $form.ClientSize=New-Object Drawing.Size(630,652)
    $form.StartPosition='CenterScreen'
    $form.FormBorderStyle='FixedDialog'
    $form.MaximizeBox=$false
    $form.MinimizeBox=$true
    $title=Control Label '桌面客户端' 24 15 390 39
    $title.Font=New-Object Drawing.Font('Microsoft YaHei UI',17,[Drawing.FontStyle]::Bold)
    $test=Control Button '测试出口' 470 15 134 36
    $null=Control Label '通道' 26 68 200 24
    $addressLabel=Control Label '' 273 68 331 24
    $channel=Control ComboBox '' 26 93 224 30
    $channel.DropDownStyle='DropDownList'
    $null=$channel.Items.AddRange(@('Tailscale','UU 端口映射','热点网关中转'))
    $channel.SelectedIndex=1
    $address=Control TextBox '' 273 93 331 30
    $null=Control Label '配对码' 26 137 164 24
    $pair=Control TextBox '' 26 162 578 30
    $pair.UseSystemPasswordChar=$true
    $null=Control Label '指定进程    多个名称用逗号分隔，需包含联网的子进程' 26 205 480 25
    $processNames=Control TextBox 'firefox.exe' 26 232 453 30
    $choose=Control Button '添加程序' 488 230 116 30
    $off=Control Button '关闭' 26 277 104 42
    $per=Control Button '指定进程' 140 277 146 42
    $privateButton=Control Button 'Chrome 无痕' 296 277 180 42
    $full=Control Button '全局' 486 277 118 42
    $install=Control Button '扩展目录' 485 337 119 38
    $install.Add_Click({
        $path=Join-Path $PSScriptRoot 'HomeLink-Chrome'
        if(Test-Path -LiteralPath (Join-Path $path 'manifest.json')){
            Start-Process "$env:windir\explorer.exe" -ArgumentList ('"'+$path+'"')
        }else{Show-Message '请将整个更新包解压到客户端目录。' $true}
    })
    $null=Control Label '首次安装请在 chrome://extensions 加载右侧目录，开启“允许在无痕模式下运行”。' 26 333 448 56
    foreach($button in $per,$privateButton,$full){
        $button.BackColor=[Drawing.Color]::FromArgb(15,104,110)
        $button.ForeColor=[Drawing.Color]::White
    }
    $status=Control Label '' 26 394 578 56
    $down=Control Label '下载   —' 26 454 197 36
    $up=Control Label '上传   —' 226 454 197 36
    $latency=Control Label '延迟   —' 426 454 178 36
    foreach($metric in $down,$up,$latency){
        $metric.BackColor=[Drawing.Color]::White
        $metric.TextAlign='MiddleCenter'
        $metric.ForeColor=[Drawing.Color]::FromArgb(10,88,82)
    }
    $speedNote=Control Label '测试出口   ·   USTC IPv4 自动测速，完成后回填结果' 26 500 578 38
    $note=Control Label '扩展作用于当前资料的所有无痕窗口。停用前请关闭这些窗口或在扩展中关闭代理。' 26 542 578 46
    $note.Font=New-Object Drawing.Font('Microsoft YaHei UI',9)
    $note.ForeColor=[Drawing.Color]::SlateGray
    $login=Control CheckBox '登录 Windows 后自动启动并最小化到托盘' 26 576 550 30
    $login.AutoCheck=$false
    $autoLogin=Control CheckBox '登录时自动连接 Chrome 无痕（热点网关或本机 UU），失败时持续重试' 26 607 578 30
    $autoDisabled=Join-Path $work 'skip-chrome-on-login'
    $autoLogin.Checked=!(Test-Path -LiteralPath $autoDisabled)
    $autoLogin.AutoCheck=$false
    $autoLogin.Add_Click({
        try{
            if($autoLogin.Checked){
                [IO.File]::WriteAllText($autoDisabled,'1')
                $autoLogin.Checked=$false
                if($session.Login -and $session.Notice.State -in 'Connecting','Retry'){Action 'Off'}
            }else{
                [IO.File]::Delete($autoDisabled)
                $autoLogin.Checked=$true
            }
        }catch{Show-Message ('无法保存自动连接选项。'+$_.Exception.Message) $true}
    })
    $login.Add_Click({
        try{
            Set-Login (!$login.Checked)
            $autoLogin.Enabled=$login.Checked
            if(!$login.Checked -and $session.Login -and $session.Notice.State -in 'Connecting','Retry'){Action 'Off'}
        }
        catch{Show-Message ('无法设置开机启动。'+$_.Exception.Message) $true}
    })
    $resume=($LaunchMode -in 'Apps','Global','Cancelled')
    try{
        $saved=if($resume){Read-Options $handoff}else{Read-Options}
        if($saved){
            $channel.SelectedIndex=switch($saved.link){'TS'{0} 'Gateway'{2} default{1}}
            $pair.Text=$saved.key
            $script:tailAddress=[string]$saved.server
            if($saved.gateway){$script:gatewayAddress=$saved.gateway}
            $processNames.Text=$saved.apps
        }
    }catch{$saved=$null}
    if(Test-Path -LiteralPath $handoff){Remove-Item -LiteralPath $handoff -Force}
    $channel.Add_SelectedIndexChanged({Select-Address})
    $address.Add_TextChanged({
        if($channel.SelectedIndex -eq 0){$script:tailAddress=$address.Text.Trim()}
        if($channel.SelectedIndex -eq 2){$script:gatewayAddress=$address.Text.Trim()}
    })
    Select-Address
    Show-Message '未连接    请选择连接模式。最小化可收起到系统托盘。'
    if($LaunchMode -eq 'Cancelled'){Show-Message '未取得管理员权限，连接已关闭。' $true}
    Initialize-Tray
    try{Initialize-Login}catch{Show-Message ('无法设置开机启动。'+$_.Exception.Message) $true}
    $autoLogin.Enabled=$login.Checked
    if($LaunchMode -eq 'Tray' -and $autoLogin.Checked){
        if($pair.Text.Trim() -match '^[A-F0-9]{64}$'){
            if($channel.SelectedIndex -ne 2){$channel.SelectedIndex=1}
            Action 'Incognito' $true
        }else{
            Show-Message '请先输入配对码并手动连接一次 Chrome 无痕。' $true
            $tray.Text='HomeLink · 需先保存配对码'
        }
    }
    $choose.Add_Click({
        $file=New-Object Windows.Forms.OpenFileDialog
        $file.Filter='Windows 程序 (*.exe)|*.exe'
        $file.Multiselect=$true
        if($file.ShowDialog() -eq 'OK'){
            $values=@(Get-AppNames $processNames.Text)+@($file.SafeFileNames)
            $processNames.Text=($values|Select-Object -Unique) -join ', '
        }
        $file.Dispose()
    })
    $off.Add_Click({Action 'Off'})
    $test.Add_Click({Action 'Test'})
    $per.Add_Click({Action 'Apps'})
    $privateButton.Add_Click({Action 'Incognito'})
    $full.Add_Click({Action 'Global'})
    $watch=New-Object Windows.Forms.Timer
    $watch.Interval=300
    $watch.Add_Tick({
        if($signal.WaitOne(0)){Open-Panel}
        if($stopSignal.WaitOne(0)){Action 'Off'}
        Update-Session
    })
    # A message loop without a main window avoids showing the panel even briefly at sign-in.
    $null=$form.Handle
    if($LaunchMode -ne 'Tray'){Open-Panel}
    if($LaunchMode -in 'Apps','Global'){
        if($saved -and $script:admin){Action $LaunchMode}
        else{Show-Message '无法恢复连接参数，请重新选择模式。' $true}
    }
    $watch.Start()
    [Windows.Forms.Application]::Run()
}catch{
    [void][Windows.Forms.MessageBox]::Show(($_.Exception.Message+"`r`n"+$_.InvocationInfo.PositionMessage),'HomeLink')
}finally{
    if($watch){$watch.Stop();$watch.Dispose()}
    if($script:worker){
        $script:nextMode=$null
        Cancel-Session
        Finish-Session
    }
    if($stopSignal){$stopSignal.Dispose()}
    if($tray){$tray.Visible=$false;$tray.Dispose()}
    if($menu){$menu.Dispose()}
    if($signal){$signal.Dispose()}
    if($form){$form.Dispose()}
    if($icon){$icon.Dispose()}
    $lock.ReleaseMutex()
    $lock.Dispose()
}
exit $script:result
