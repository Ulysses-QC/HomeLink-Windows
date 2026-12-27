#requires -Version 5.1
param([switch]$Compare)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Engine.ps1"
$ts=Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
$log=Join-Path $PSScriptRoot 'Link-Compare.txt'

function Write-Result([string]$Line) {
    Write-Host $Line
    Add-Content -LiteralPath $log -Value $Line -Encoding UTF8
}
# Process both output streams as UTF-8. Do not write raw status/profile data to the report.
function Read-Tailscale([string]$Options,[int]$Seconds) {
    $command=[Diagnostics.Process]::new()
    $info=$command.StartInfo
    $info.FileName=$ts
    $info.Arguments=$Options
    $info.CreateNoWindow=$true
    $info.UseShellExecute=$false
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    $info.StandardOutputEncoding=[Text.Encoding]::UTF8
    $info.StandardErrorEncoding=[Text.Encoding]::UTF8
    try {
        $null=$command.Start()
        $stdout=$command.StandardOutput.ReadToEndAsync()
        $stderr=$command.StandardError.ReadToEndAsync()
        if(!$command.WaitForExit($Seconds*1000)){
            $command.Kill()
            Write-Result 'Tailscale 命令超时。'
            return ''
        }
        if(!$stdout.Result -and $command.ExitCode -ne 0){Write-Result 'Tailscale 未返回结果，请检查登录及客户端权限。'}
        return ($stdout.Result+"`n"+$stderr.Result)
    } finally {$command.Dispose()}
}
function Show-Samples([string]$Text) {
    $direct=0
    $relay=0
    $times=@(foreach($line in ($Text -split '\r?\n')){
        if($line -match '\bvia (.+?) in ([0-9.]+)(µs|us|ms|s)\s*$'){
            $path=$Matches[1]
            $ms=[double]::Parse($Matches[2],[Globalization.CultureInfo]::InvariantCulture)
            if($Matches[3] -eq 's'){$ms*=1000}
            if($Matches[3] -in 'µs','us'){$ms/=1000}
            if($path -match '^(\[.+\]|[\d.]+):\d+$'){$direct++}else{$relay++}
            [math]::Round($ms,2)
        }
    })
    if(!$times.Count){Write-Result '未收到可解析的 Tailscale ping 回复。';return}
    $sorted=@($times | Sort-Object)
    $mid=[int][math]::Floor($times.Count/2)
    $median=($sorted[$mid]+$sorted[$times.Count-1-$mid])/2
    Write-Result "Tailscale 回复 $($times.Count)/12，直连 $direct，中继或其他 $relay"
    Write-Result "往返 ms  最小 $($sorted[0])  中位 $median  最大 $($sorted[-1])"
    Write-Result ('样本 ms  '+($times -join '  '))
}
function Measure-Download([int]$Port) {
    # The proxy resolves the name at the remote exit. Require partial content, never count an error page.
    $options=@('-q','-4','--silent','--fail','--ssl-revoke-best-effort',
        '--socks5-hostname',"127.0.0.1:$Port",'--noproxy','localhost,127.0.0.1',
        '--connect-timeout','8','--max-time','20','--range','0-4194303',
        '--max-filesize','4194304','--output','NUL','--write-out',
        '%{http_code} %{size_download} %{time_starttransfer} %{time_total}',
        'https://mirrors.ustc.edu.cn/ubuntu/ls-lR.gz')
    $line=& "$env:windir\System32\curl.exe" @options
    $code=$LASTEXITCODE
    if($line -notmatch '^206 (\d+) ([0-9.]+) ([0-9.]+)$' -or $code -notin 0,28){
        return "镜像下载失败（curl $code），请在 Edge 用相同测速页复测。"
    }
    $bytes=[long]$Matches[1]
    $first=[double]::Parse($Matches[2],[Globalization.CultureInfo]::InvariantCulture)
    $elapsed=[double]::Parse($Matches[3],[Globalization.CultureInfo]::InvariantCulture)
    if($bytes -lt 65536 -or $elapsed -le 0){return '有效下载样本不足。'}
    $speed=[math]::Round(8*$bytes/$elapsed/1000000,2)
    $ttfb=[math]::Round(1000*$first)
    $label=if($bytes -eq 4194304){'完整'}else{'限时部分样本'}
    return "$speed Mbps（含建连），首字节 $ttfb ms，$bytes 字节，$label"
}
function Compare-Links([string[]]$Links,[string]$Server) {
    if((Get-FileHash -LiteralPath $core).Hash -ne '91252A65F22B21FE9185872F38B58E793C994BD2A3749DF2327612C827EEF292'){
        throw '核心文件版本不匹配，请使用完整的桌面客户端安装包。'
    }
    $options=Read-Options
    if(!$options -or $options.key -notmatch '^[0-9a-f]{64}$'){
        throw '请先在 HomeLink 测试出口并保存配对信息，再关闭面板重试。'
    }
    # Use the existing private directory with an isolated, short-lived test configuration.
    $script:work=Join-Path $work ('compare-'+[guid]::NewGuid().ToString('N'))
    $script:cfg=Join-Path $work 'probe.yaml'
    $null=New-Item -Type Directory -Path $work
    $baseline=$null
    try {
        Write-Result '同一 USTC 镜像单连接下载，每次最多 4 MiB。'
        $sequence=if($Links.Count -eq 2){'TS','UU','UU','TS'}else{$Links[0]}
        foreach($link in $sequence){
            try {
                Start-Core 'Test' $link $Server $options.key ''
                $result=Measure-Download $checkPort
                Write-Result "$link  $result"
                if($result -match 'Mbps'){
                    $exitIP=Read-PublicIP 'https://4.ipw.cn' -ThroughProxy
                    if(!$exitIP){Write-Result "$link  无法核对出口。"}
                    elseif(!$baseline){$baseline=$exitIP;Write-Result "$link  已记录对照出口（仅内存）。"}
                    elseif($exitIP -eq $baseline){Write-Result "$link  出口与对照一致。"}
                    else{Write-Result "$link  出口变化，请核对远端出口当前公网 IPv4。"}
                }
            } catch {Write-Result "$link  测试失败，请用 HomeLink 测试出口确认配对及通道。"}
            finally {Stop-Link}
        }
    } finally {
        foreach($name in 'core.log','stderr.log','cache.db','probe.yaml'){
            $file=Join-Path $work $name
            if(Test-Path -LiteralPath $file){Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue}
        }
        if(!(Get-ChildItem -LiteralPath $work -Force)){[IO.Directory]::Delete($work)}
    }
}
function Invoke-Diagnostics {
    $dest=''
    if($Compare -and (Test-Path $settings)){
        try{$dest=(Get-Content -LiteralPath $settings -Raw -Encoding UTF8 | ConvertFrom-Json).server}catch{}
    }
    if(!(Test-OverlayIP $dest)){$dest=(Read-Host '远端出口 Tailscale IPv4，回车仅测 UU').Trim()}
    if($dest -and !(Test-OverlayIP $dest)){throw '请输入远端出口 Tailscale IPv4。'}
    Set-Content -LiteralPath $log -Value (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') -Encoding UTF8
    $links=@()
    foreach($link in 'UU','TS'){
        if($link -eq 'TS' -and !$dest){continue}
        try{Test-Endpoint $link $dest;$links+=$link;Write-Result "$link  TCP 端口可达"}
        catch{Write-Result "$link  TCP 端口未接通"}
    }
    if(Test-Path $ts){
        $report=Read-Tailscale 'netcheck' 14
        foreach($row in ($report -split '\r?\n')){
            if($row -match '^\s*\*\s+(UDP|MappingVariesByDestIP|IPv6|IPv4): (yes|no|true|false)\b'){
                Write-Result ($Matches[1]+'  '+$Matches[2])
            }
        }
        if($dest){
            Write-Host '采集 12 次 Tailscale 路径和延迟…'
            Show-Samples (Read-Tailscale "ping --until-direct=false --c=12 --timeout=2s $dest" 40)
        }
    }
    if($Compare -and $links.Count){Compare-Links $links $dest}
    Write-Host "报告已保存至 $log"
}

$lock=$null
$owned=$false
try {
    if($Compare){
        $lock=[Threading.Mutex]::new($false,'Local\HomeLinkDesktopPanel')
        try{$owned=$lock.WaitOne(0)}catch [Threading.AbandonedMutexException]{$owned=$true}
        if(!$owned){throw '请退出 HomeLink 面板窗口后再对比，保持 UU 映射窗口打开。'}
    }
    Invoke-Diagnostics
} catch {Write-Host $_.Exception.Message -ForegroundColor Red}
finally {
    if($owned){$lock.ReleaseMutex()}
    if($lock){$lock.Dispose()}
}
