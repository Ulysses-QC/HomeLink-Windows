#requires -Version 5.1
# Keep the desktop launcher and web meter at the user's normal privilege level.
param([switch]$Tray)
$ErrorActionPreference='Stop'

function Invoke-UstcMeter([int]$Port,$Connection,$Panel) {
    if($Port -lt 1024 -or $Port -gt 65535){return 'LOAD'}
    $meter=[Diagnostics.Process]::new()
    $meter.StartInfo.FileName=Join-Path $PSScriptRoot 'HomeLink-Meter.exe'
    $meter.StartInfo.WorkingDirectory=$PSScriptRoot
    $meter.StartInfo.Arguments=[string]$Port
    $meter.StartInfo.UseShellExecute=$false
    $meter.StartInfo.RedirectStandardOutput=$true
    $meter.StartInfo.CreateNoWindow=$true
    try{
        $null=$meter.Start()
        $output=$meter.StandardOutput.ReadToEndAsync()
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(!$meter.WaitForExit(200)){
            if($Panel.HasExited -or $Connection.Client.Poll(0,[Net.Sockets.SelectMode]::SelectRead)){
                $meter.Kill()
                return 'CANCEL'
            }
            if($clock.Elapsed.TotalSeconds -ge 65){$meter.Kill();return 'TIMEOUT'}
        }
        if(!$output.Wait(1500)){return 'RUNTIME'}
        $answer=$output.Result.Trim()
        if(!$answer -or $answer.Length -gt 400){return 'RUNTIME'}
        return $answer
    }catch{return 'RUNTIME'}finally{$meter.Dispose()}
}
function Serve-Panel([string]$Mode) {
    $listener=[Net.Sockets.TcpListener]::new([ipaddress]::Loopback,0)
    $listener.Start()
    try {
        $token=[guid]::NewGuid().ToString('N')
        $arguments='-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "'+(Join-Path $PSScriptRoot 'Panel.ps1')+'" -PagePort '+$listener.LocalEndpoint.Port+' -PageToken '+$token
        $start=[Diagnostics.ProcessStartInfo]::new()
        $start.FileName=Join-Path $PSHOME 'powershell.exe'
        $start.WorkingDirectory=$PSScriptRoot
        $start.UseShellExecute=$false
        $start.CreateNoWindow=$true
        if($Mode -in 'Apps','Global'){
            $start.UseShellExecute=$true
            $start.Verb='runas'
            $start.WindowStyle='Hidden'
        }
        $start.Arguments=$arguments+' -LaunchMode '+$Mode
        $panel=[Diagnostics.Process]::Start($start)
        while(!$panel.WaitForExit(200)){
            if(!$listener.Pending()){continue}
            $connection=$listener.AcceptTcpClient()
            try{
                $connection.ReceiveTimeout=1500
                $stream=$connection.GetStream()
                $reader=[IO.BinaryReader]::new($stream)
                if([Text.Encoding]::ASCII.GetString($reader.ReadBytes(32)) -cne $token){continue}
                $port=$reader.ReadInt32()
                $size=$reader.ReadInt32()
                if($size -ne 0){continue}
                $answer=Invoke-UstcMeter $port $connection $panel
                $writer=[IO.BinaryWriter]::new($stream)
                $writer.Write([string]$answer)
                $writer.Flush()
            }catch [IO.IOException]{}finally{$connection.Close()}
        }
        return $panel.ExitCode
    }finally{
        if($panel){$panel.Dispose()}
        $listener.Stop()
    }
}
$created=$false
$signal=[Threading.EventWaitHandle]::new($false,'AutoReset','Local\HomeLinkDesktopShow',[ref]$created)
try{
    if(!$created){
        if(!$Tray){[void]$signal.Set()}
        exit
    }
    $mode=if($Tray){'Tray'}else{'Open'}
    while($true){
        try{$result=Serve-Panel $mode}
        catch{
            if($mode -notin 'Apps','Global'){throw}
            $mode='Cancelled'
            continue
        }
        if($result -eq 31){$mode='Apps'}
        elseif($result -eq 32){$mode='Global'}
        else{break}
    }
}catch{
    Add-Type -AssemblyName System.Windows.Forms
    [void][Windows.Forms.MessageBox]::Show($_.Exception.Message,'HomeLink')
    exit 1
}finally{$signal.Dispose()}
