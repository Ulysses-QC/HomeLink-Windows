#requires -Version 5.1
$runtimeRoot=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'HomeLinkGateway'
$settingsFile=Join-Path $runtimeRoot 'settings.dat'
$statusFile=Join-Path $runtimeRoot 'status.txt'
$logFile=Join-Path $runtimeRoot 'HomeLink.log'
$utf8=[Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName System.Security

function Save-Bytes([string]$Path,[byte[]]$Bytes) {
    $temp=$Path+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
    try{
        [IO.File]::WriteAllBytes($temp,$Bytes)
        if([IO.File]::Exists($Path)){[IO.File]::Replace($temp,$Path,[NullString]::Value)}
        else{[IO.File]::Move($temp,$Path)}
    }finally{if([IO.File]::Exists($temp)){[IO.File]::Delete($temp)}}
}
function Read-Bytes([string]$Path) {
    $s=[IO.File]::Open($Path,'Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try{
        $reader=[IO.BinaryReader]::new($s)
        return ,$reader.ReadBytes([int]$s.Length)
    }finally{$s.Dispose()}
}
function Read-Settings {
    if(![IO.File]::Exists($settingsFile)){return}
    $protected=Read-Bytes $settingsFile
    $plain=[Security.Cryptography.ProtectedData]::Unprotect($protected,$null,'LocalMachine')
    try{return ($utf8.GetString($plain) | ConvertFrom-Json)}
    finally{[Array]::Clear($plain,0,$plain.Length)}
}
function Check-Settings($Data) {
    if([string]::IsNullOrWhiteSpace($Data.Ssid) -or $Data.Ssid -match '[\x00-\x1F\x7F]' -or $utf8.GetByteCount($Data.Ssid) -gt 32){
        throw 'Wi-Fi 名称请使用 1–32 个 UTF-8 字节。'
    }
    if($Data.Password -notmatch '^[\x20-\x7e]{8,63}$' -or [string]::IsNullOrWhiteSpace($Data.Password)){
        throw 'Wi-Fi 密码请使用 8–63 位英文、数字或半角符号。'
    }
    if($Data.Pair -notmatch '^[a-fA-F0-9]{64}$'){throw '请填写远端出口的 64 位配对码。'}
    if($Data.Mode -notin 'Local','Remote'){throw '本机线路设置无效。'}
}
function Save-Settings($Data) {
    Check-Settings $Data
    $plain=$utf8.GetBytes(($Data | ConvertTo-Json -Compress))
    try{
        $protected=[Security.Cryptography.ProtectedData]::Protect($plain,$null,'LocalMachine')
        Save-Bytes $settingsFile $protected
    }finally{[Array]::Clear($plain,0,$plain.Length)}
}
function Get-RunLock {
    try{return [IO.File]::Open((Join-Path $runtimeRoot 'worker.lock'),'OpenOrCreate','ReadWrite','None')}
    catch [IO.IOException]{return $null}
}
function Get-LogWriter {
    # Serialize resets, appends and rotation across the UI and both workers.
    for($i=0;$i -lt 10;$i++){
        try{return [IO.File]::Open($logFile,'OpenOrCreate','ReadWrite','Read')}
        catch [IO.IOException]{
            if($i -eq 9){throw}
            Start-Sleep -Milliseconds 25
        }
    }
}
function Start-LogSession([switch]$Automatic) {
    if($Automatic){
        $os=Get-CimInstance -ClassName Win32_OperatingSystem -Property LastBootUpTime -ErrorAction Stop
        $bootTime=$os.LastBootUpTime.ToUniversalTime()
    }
    $writer=Get-LogWriter
    try{
        # A second worker or a logon after boot must keep this boot's diagnostics.
        if($Automatic -and $writer.Length -gt 0 -and [IO.File]::GetLastWriteTimeUtc($logFile) -ge $bootTime){return}
        $writer.SetLength(0)
        [IO.File]::Delete($logFile+'.old')
    }finally{$writer.Dispose()}
}
function Note([string]$Text) {
    try{
        $clean=$Text -replace '[a-fA-F0-9]{64}','[hidden]'
        $line=$utf8.GetBytes((Get-Date -Format 'yyyy-MM-dd HH:mm:ss')+'  '+$clean+[Environment]::NewLine)
        $writer=Get-LogWriter
        try{
            if($writer.Length -gt 524288){
                $archive=[IO.File]::Create($logFile+'.old')
                try{$writer.CopyTo($archive)}finally{$archive.Dispose()}
                $writer.SetLength(0)
            }
            $writer.Position=$writer.Length
            $writer.Write($line,0,$line.Length)
        }finally{$writer.Dispose()}
    }catch{}
}
function Status([string]$Text) {
    $clean=$Text -replace '[a-fA-F0-9]{64}','[hidden]'
    $now=[datetime]::UtcNow
    if($clean -ne $script:priorStatus){
        Note $clean
        $script:priorStatus=$clean
    }elseif($now -lt $script:nextStatusWrite){return}
    # A locked status file must not turn a healthy gateway into a reconnect loop.
    try{
        Save-Bytes $statusFile ($utf8.GetBytes($clean))
        $script:nextStatusWrite=$now.AddSeconds(25)
        $script:statusWriteFailed=$false
    }catch{
        if(!$script:statusWriteFailed){Note '状态文件暂时无法更新，稍后自动重试。'}
        $script:statusWriteFailed=$true
        $script:nextStatusWrite=$now.AddSeconds(5)
    }
}
