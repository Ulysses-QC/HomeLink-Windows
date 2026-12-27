# Tell a running panel to cancel its recovery loop before the legacy force-stop.
$signal=$null
try{
    if([Threading.EventWaitHandle]::TryOpenExisting('Local\HomeLinkDesktopDisconnect',[ref]$signal)){
        $null=$signal.Set()
        Start-Sleep -Milliseconds 600
    }
}finally{if($signal){$signal.Dispose()}}
$core=Join-Path $PSScriptRoot 'HomeLink-Desktop.exe'
foreach($process in Get-Process 'HomeLink-Desktop' -ErrorAction SilentlyContinue){
    if($process.Path -eq $core -and !$process.WaitForExit(6000) -and !$process.HasExited){
        $process.Kill()
        $null=$process.WaitForExit(2500)
    }
}
& ipconfig.exe /flushdns

