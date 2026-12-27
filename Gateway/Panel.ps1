#requires -Version 5.1
param([switch]$Tray)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Install.ps1"

function Show-Problem($Problem) {
    $detail=$Problem.Exception.GetBaseException().Message -replace '[a-fA-F0-9]{64}','[hidden]'
    [void][Windows.Forms.MessageBox]::Show($detail,'HomeLink · 操作未完成','OK','Warning')
}

function Add-ItemControl([string]$Kind,[int]$X,[int]$Y,[int]$W,[int]$H,[string]$Text='') {
    $item=New-Object "System.Windows.Forms.$Kind"
    $item.SetBounds($X,$Y,$W,$H)
    $item.Text=$Text
    $form.Controls.Add($item)
    return $item
}
function Caption($Y,$Text) {
    $label=Add-ItemControl Label 24 $Y 500 22 $Text
    $label.ForeColor=[Drawing.Color]::FromArgb(48,75,101)
}
function Refresh-Status {
    try{
        $stored=Read-Settings
        $stopButton.Enabled=[bool]$stored.Enabled
        if(!$stored){$statusLabel.Text='首次设置后，登录或重启会自动连接。';return}
        if(!$stored.Enabled){
            $statusLabel.Text=if([IO.File]::Exists((Join-Path $runtimeRoot 'radio.active'))){'正在关闭热点并恢复本机直连…'}else{'已停用 · 点击「保存并启动」可恢复开机自启'}
            return
        }
        if(![IO.File]::Exists($statusFile)){$statusLabel.Text='已保存，等待后台启动…';return}
        $updated=[IO.File]::GetLastWriteTimeUtc($statusFile)
        $line=$utf8.GetString((Read-Bytes $statusFile))
        if($updated -lt [datetime]::UtcNow.AddSeconds(-120)){
            $line='后台超过 2 分钟未更新。上次状态 · '+$line
        }
        $statusLabel.Text=$line
    }catch{$statusLabel.Text='暂时无法读取后台状态。'}
}
function Find-PairFile {
    foreach($base in $PSScriptRoot,(Split-Path -Parent $PSScriptRoot)){
        $path=Join-Path $base 'HomeLink-Pair.txt'
        if([IO.File]::Exists($path)){return $path}
    }
}
function Get-PanelSettings {
    $previous=Read-Settings
    $wifiPassword=$passBox.Text
    $pair=$pairBox.Text.Trim()
    if(!$wifiPassword -and $previous){$wifiPassword=$previous.Password}
    if(!$pair){
        if($previous){$pair=$previous.Pair}
        else{
            $file=Find-PairFile
            if($file){$pair=[IO.File]::ReadAllText($file).Trim()}
        }
    }
    $data=[pscustomobject]@{
        Ssid=$ssidBox.Text
        Password=$wifiPassword
        Pair=$pair.ToUpperInvariant()
        Mode=if($remoteButton.Checked){'Remote'}else{'Local'}
        AutoDns=[bool]$autoDnsBox.Checked
        Enabled=$true
        Revision=[guid]::NewGuid().ToString('N')
    }
    Check-Settings $data
    # Mode-only edits are picked up by the current gateway without restarting Wi-Fi.
    if($previous.Enabled -and $previous.Ssid -ceq $data.Ssid -and
       $previous.Password -ceq $data.Password -and $previous.Pair -eq $data.Pair -and
       [bool]$previous.AutoDns -eq $data.AutoDns){
        $data.Revision=$previous.Revision
    }
    return $data
}
function Show-Panel {
    $form.Show()
    $form.WindowState='Normal'
    $form.Activate()
    $form.BringToFront()
}
function Show-Log {
    if([IO.File]::Exists($logFile)){
        Start-Process -FilePath "$env:windir\System32\notepad.exe" -ArgumentList ('"'+$logFile+'"')
    }else{[void][Windows.Forms.MessageBox]::Show('尚未生成运行日志。','HomeLink')}
}
function Make-Tray {
    $script:appIcon=[Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSScriptRoot 'HomeLink-WiFi.exe'))
    $form.Icon=$appIcon
    $script:menu=[Windows.Forms.ContextMenuStrip]::new()
    $openItem=$menu.Items.Add('打开 HomeLink')
    $openItem.Add_Click({Show-Panel})
    $logItem=$menu.Items.Add('查看日志')
    $logItem.Add_Click({Show-Log})
    $null=$menu.Items.Add([Windows.Forms.ToolStripSeparator]::new())
    $script:exitItem=$menu.Items.Add('退出托盘，后台继续运行')
    $exitItem.Add_Click({
        if($pending){return}
        $script:exiting=$true
        $form.Close()
        [Windows.Forms.Application]::ExitThread()
    })
    $script:trayIcon=[Windows.Forms.NotifyIcon]::new()
    $trayIcon.Text='HomeLink · 热点网关'
    $trayIcon.Icon=$appIcon
    $trayIcon.ContextMenuStrip=$menu
    $trayIcon.Add_MouseClick({param($sender,$e)
        if($e.Button -eq 'Left'){Show-Panel}
    })
    $trayIcon.Add_DoubleClick({Show-Panel})
    $form.Add_Resize({
        if($form.WindowState -eq 'Minimized'){$form.Hide()}
    })
    $form.Add_FormClosing({param($sender,$e)
        if(!$script:exiting -and $e.CloseReason -eq 'UserClosing'){
            $e.Cancel=$true
            $form.Hide()
        }
    })
    $form.Add_FormClosed({[Windows.Forms.Application]::ExitThread()})
}
function Set-Busy([bool]$Busy) {
    foreach($control in $ssidBox,$passBox,$pairBox,$localButton,$remoteButton,$autoDnsBox,$save,$remove,$exitItem){
        if($control){$control.Enabled=!$Busy}
    }
    if($Busy){$stopButton.Enabled=$false}
    $timer.Interval=if($Busy){250}else{1000}
}

function Invoke-Change([string]$Operation) {
    if($pending){return}
    $pipe=$null
    $space=$null
    try{
        $data=if($Operation -eq 'Save'){Get-PanelSettings}
        $label=switch($Operation){
            'Save' {
                if($data.AutoDns){'正在准备 WinDivert 并启动热点'}
                else{'正在保存设置并启动后台'}
            }
            'Stop' {'正在停用热点，等待后台退出'}
            'Remove' {'正在关闭热点并移除后台'}
        }
        # All task scheduler and WinRT work runs outside the WinForms thread.
        # Keep secrets in memory. No passwords are passed as command-line arguments.
        $space=[runspacefactory]::CreateRunspace()
        $space.ApartmentState='STA'
        $space.ThreadOptions='ReuseThread'
        $space.Open()
        $pipe=[powershell]::Create()
        $pipe.Runspace=$space
        $null=$pipe.AddCommand((Join-Path $PSScriptRoot 'Control.ps1')).AddParameter('Operation',$Operation)
        if($data){$null=$pipe.AddParameter('Data',$data)}
        $handle=$pipe.BeginInvoke()
        $script:pending=[pscustomobject]@{Operation=$Operation;Label=$label;Clock=[Diagnostics.Stopwatch]::StartNew();Pipe=$pipe;Space=$space;Handle=$handle}
        Set-Busy $true
        $statusLabel.Text=$label+'…'
    }catch{
        if($pipe){$pipe.Dispose()}
        if($space){$space.Dispose()}
        $script:pending=$null
        Set-Busy $false
        Show-Problem $_
    }
}
function Poll-Change {
    $job=$script:pending
    if(!$job.Handle.IsCompleted){
        $statusLabel.Text="$($job.Label)…   $([int]$job.Clock.Elapsed.TotalSeconds) 秒"
        return
    }
    $script:pending=$null
    $failure=$null
    try{
        $null=$job.Pipe.EndInvoke($job.Handle)
        if($job.Pipe.HadErrors){throw $job.Pipe.Streams.Error[0]}
        if($job.Operation -in 'Save','Remove'){
            $passBox.Clear()
            $pairBox.Clear()
            $hint.Text='密码和配对码留空即可沿用。'
        }
        if($job.Operation -eq 'Remove'){
            $localButton.Checked=$true
            $hint.Text='已移除后台。再次启用时请填写密码和配对码。'
        }
    }catch{$failure=$_}
    finally{
        $job.Pipe.Dispose()
        $job.Space.Dispose()
        Set-Busy $false
        Refresh-Status
    }
    if($failure){
        Show-Panel
        Show-Problem $failure
    }
}
function Tick-Panel {
    if([IO.File]::Exists($showPath)){
        try{[IO.File]::Delete($showPath)}catch{}
        Show-Panel
    }
    if($pending){Poll-Change}else{Refresh-Status}
    $tip='HomeLink · '+($statusLabel.Text -replace '\s+',' ')
    if($tip.Length -gt 60){$tip=$tip.Substring(0,59)+'…'}
    if($trayIcon.Text -ne $tip){$trayIcon.Text=$tip}
}

function Make-Panel {
    $form.SuspendLayout()
    $form.Text='HomeLink  ·  热点网关  2.7'
    $form.StartPosition='CenterScreen'
    $form.FormBorderStyle='FixedDialog'
    $form.MaximizeBox=$false
    $form.Font=[Drawing.Font]::new('Microsoft YaHei UI',10)
    $form.ClientSize=[Drawing.Size]::new(552,530)
    $form.BackColor=[Drawing.Color]::White
    $form.AutoScaleDimensions=[Drawing.SizeF]::new(96,96)
    $form.AutoScaleMode='Dpi'
    Caption 18 '2.4 GHz 热点     /     仅远端出口，断线自动重试'
    $null=Add-ItemControl Label 24 57 108 25 'Wi-Fi 名称'
    $script:ssidBox=Add-ItemControl TextBox 136 53 390 28
    $null=Add-ItemControl Label 24 99 108 25 'Wi-Fi 密码'
    $script:passBox=Add-ItemControl TextBox 136 95 390 28
    $passBox.UseSystemPasswordChar=$true
    $null=Add-ItemControl Label 24 141 108 25 '远端配对码'
    $script:pairBox=Add-ItemControl TextBox 136 137 390 28
    $pairBox.UseSystemPasswordChar=$true
    $script:hint=Add-ItemControl Label 136 172 400 46
    $hint.ForeColor=[Drawing.Color]::DimGray
    Caption 226 '网关本机出口     /     热点设备始终走远端出口'
    $script:localButton=Add-ItemControl RadioButton 24 252 165 30 '本地直连'
    $script:remoteButton=Add-ItemControl RadioButton 205 252 231 30 '远端全局（IPv4）'
    $note=Add-ItemControl Label 24 287 510 30 'UU 和局域网保留直连。远端出口断开时，本机恢复直连。'
    $note.ForeColor=[Drawing.Color]::DimGray
    $script:autoDnsBox=Add-ItemControl CheckBox 24 317 510 30 '热点自动下发 DNS 198.19.246.2（首次下载 WinDivert 驱动）'
    $script:statusLabel=Add-ItemControl Label 24 359 502 80
    $statusLabel.BackColor=[Drawing.Color]::FromArgb(236,244,251)
    $statusLabel.ForeColor=[Drawing.Color]::FromArgb(19,65,108)
    $statusLabel.Padding=[Windows.Forms.Padding]::new(9,6,9,6)
    $statusLabel.AutoEllipsis=$true
    $script:save=Add-ItemControl Button 24 454 143 38 '保存并启动'
    $save.FlatStyle='Flat'
    $save.BackColor=[Drawing.Color]::FromArgb(21,91,168)
    $save.ForeColor=[Drawing.Color]::White
    $script:stopButton=Add-ItemControl Button 177 454 114 38 '停用'
    $logs=Add-ItemControl Button 301 454 96 38 '日志'
    $script:remove=Add-ItemControl Button 407 454 119 38 '移除后台'
    $foot=Add-ItemControl Label 24 500 510 26 '最小化或关闭窗口会收进系统托盘，单击图标恢复。'
    $foot.ForeColor=[Drawing.Color]::DimGray
    $old=Read-Settings
    $ssidBox.Text=if($old){$old.Ssid}else{'HomeLink-Remote'}
    $autoDnsBox.Checked=($null -eq $old.AutoDns -or [bool]$old.AutoDns)
    $remoteButton.Checked=$old.Mode -eq 'Remote'
    $localButton.Checked=!$remoteButton.Checked
    $hint.Text=if($old){'密码和配对码留空即可沿用。'}elseif(Find-PairFile){'密码 8–63 位。配对码留空可读取 HomeLink-Pair.txt。'}else{'密码 8–63 位英文、数字或半角符号。配对码为 64 位。'}
    $save.Add_Click({Invoke-Change 'Save'})
    $stopButton.Add_Click({Invoke-Change 'Stop'})
    $remove.Add_Click({
        if([Windows.Forms.MessageBox]::Show($form,'关闭热点并移除开机任务及已存密码和配对码？','HomeLink','YesNo','Question') -eq 'Yes'){
            Invoke-Change 'Remove'
        }
    })
    $logs.Add_Click({Show-Log})
    $timer.Interval=1000
    $timer.Add_Tick({Tick-Panel})
    $form.ResumeLayout($true)
    Refresh-Status
}
$panelLock=$null
$pending=$null
$exiting=$false
$showPath=Join-Path $runtimeRoot 'panel.show'
try{
    Add-Type -Path (Join-Path $PSScriptRoot 'HomeLink.Network.dll')
    [HotspotGuard]::ValidateLayout()
    Initialize-Store
    if($Tray -and !(Read-Settings).Enabled){return}
    if(!$Tray){
        try{Start-LogSession}
        catch{[void][Windows.Forms.MessageBox]::Show('日志文件被占用，未能清空全部旧日志。','HomeLink')}
    }
    try{$panelLock=[IO.File]::Open((Join-Path $runtimeRoot 'panel.lock'),'OpenOrCreate','ReadWrite','None')}
    catch [IO.IOException]{
        if(!$Tray){[IO.File]::WriteAllText($showPath,'show')}
        return
    }
    $form=[Windows.Forms.Form]::new()
    $timer=[Windows.Forms.Timer]::new()
    Make-Panel
    Make-Tray
    $trayIcon.Visible=$true
    if(!$Tray){Show-Panel}
    $timer.Start()
    [Windows.Forms.Application]::Run()
}catch{Show-Problem $_}
finally{
    if($timer){$timer.Dispose()}
    if($trayIcon){$trayIcon.Visible=$false;$trayIcon.Dispose()}
    if($menu){$menu.Dispose()}
    if($form){$form.Dispose()}
    if($appIcon){$appIcon.Dispose()}
    if($panelLock){$panelLock.Dispose()}
}
