#requires -Version 5.1
param([int]$Port,[string]$KnownLocal,[hashtable]$Progress,[int]$PagePort,[string]$PageToken,$Report)
$ErrorActionPreference='Stop'
if(!$Report){
    . "$PSScriptRoot\Engine.ps1"
    $script:checkPort=$Port
    $Report=Measure-Exits $KnownLocal
}
$Progress.Report=$report

if($Progress.Cancel){return}
$Progress.Stage='正在通过远端出口运行 USTC 网页测速'
$client=[Net.Sockets.TcpClient]::new()
$Progress.Client=$client
try{
    if($Progress.Cancel){return}
    $client.Connect([ipaddress]::Loopback,$PagePort)
    $client.ReceiveTimeout=70000
    $stream=$client.GetStream()
    $writer=[IO.BinaryWriter]::new($stream)
    $writer.Write([Text.Encoding]::ASCII.GetBytes($PageToken))
    $writer.Write($Port)
    # Length zero requests the fixed official USTC page. No arbitrary URL is passed.
    $writer.Write([int]0)
    $writer.Flush()
    $reply=[IO.BinaryReader]::new($stream).ReadString()
} catch {
    $Progress.Failure=if($Progress.Cancel){'已取消测速'}else{'请退出面板后重新双击 HomeLink.exe。'}
    return
} finally {
    $client.Close()
    $Progress.Client=$null
}
switch($reply){
    'CANCEL' {$Progress.Failure='已取消测速';return}
    'TIMEOUT' {$Progress.Failure='页面等待超时，请稍后手动复测。';return}
    'LOAD' {$Progress.Failure='USTC 网页加载失败，请检查通道。';return}
    'RUNTIME' {$Progress.Failure='无法启动测速窗口，请检查 WebView2 和更新包。';return}
}
try{
    $sample=$reply | ConvertFrom-Json
    if(!$sample.ip){
        $Progress.Failure='测速站未提供可核对的 IPv4，已忽略结果。'
        return
    }
    if($sample.ip -ne $report.Remote){
        $Progress.Failure='测速站看到的出口与远端出口不一致，已忽略结果。'
        return
    }
    foreach($field in 'Down','Up','Latency'){
        $number=$sample.$field
        if($null -ne $number -and $number -gt 0 -and $number -lt 1000000){
            $Progress[$field]=[math]::Round([double]$number,2)
        }
    }
} catch {$Progress.Failure='无法读取 USTC 网页结果。'}
