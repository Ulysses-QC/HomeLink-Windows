#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$CacheDir = (Join-Path $PSScriptRoot '.cache'),
    [string]$OutputDir = (Join-Path $PSScriptRoot 'dist'),
    [switch]$Offline
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($PSVersionTable.PSEdition -ne 'Desktop' -or -not [Environment]::Is64BitProcess) {
    throw 'Run Build.ps1 in 64-bit Windows PowerShell 5.1 (powershell.exe).'
}
$compiler = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not [IO.File]::Exists($compiler)) { throw "Missing .NET Framework C# compiler: $compiler" }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$CacheDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CacheDir)
$OutputDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDir)
$assets = Join-Path $PSScriptRoot 'build'

function Assert-Hash([string]$Path, [string]$Expected) {
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    if ($actual -ne $Expected) { throw "SHA-256 mismatch for $Path. Expected $Expected, got $actual." }
}

function Get-Archive([uri]$Uri, [string]$Hash) {
    $name = [IO.Path]::GetFileName($Uri.AbsolutePath)
    $path = Join-Path $CacheDir $name
    if ([IO.File]::Exists($path)) {
        Assert-Hash $path $Hash
        return $path
    }
    if ($Offline) { throw "Missing $path. Copy $Uri to the cache or run without -Offline." }

    Write-Host "Downloading $name"
    $null = [IO.Directory]::CreateDirectory($CacheDir)
    $temp = Join-Path $CacheDir ([guid]::NewGuid().ToString('N') + '.tmp')
    $protocol = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $temp -TimeoutSec 300
        Assert-Hash $temp $Hash
        [IO.File]::Move($temp, $path)
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $protocol
        [IO.File]::Delete($temp)
    }
    return $path
}

function Copy-Entries([string]$Archive, [string]$Destination, [hashtable]$Entries) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        foreach ($name in $Entries.Keys) {
            $entry = $zip.GetEntry($name)
            if ($null -eq $entry) { throw "Missing entry $name in $Archive" }
            $path = Join-Path $Destination $Entries[$name]
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $path)
        }
    } finally { $zip.Dispose() }
}

function Copy-Sources([string]$From, [string]$To, [string[]]$Names) {
    $null = [IO.Directory]::CreateDirectory($To)
    foreach ($name in $Names) {
        [IO.File]::Copy((Join-Path $From $name), (Join-Path $To $name))
    }
}

function Invoke-Compiler([string]$Target, [string]$Output, [string[]]$Options) {
    & $compiler /nologo /optimize+ /platform:x64 /codepage:65001 "/target:$Target" "/out:$Output" @Options
    if ($LASTEXITCODE -ne 0) { throw "Compilation failed for $Output" }
}

$mihomo = Get-Archive -Uri 'https://github.com/MetaCubeX/mihomo/releases/download/v1.19.35/mihomo-windows-amd64-v1-v1.19.35.zip' -Hash '41C6BB95874D4975A4438E7AFBEBBB148CFC3167BF81D421A7243CEB9A338962'
$webView = Get-Archive -Uri 'https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.3537.50/microsoft.web.webview2.1.0.3537.50.nupkg' -Hash '5EA526BBD728ADDA0DA4D31219267E96460494A427E4894C4E09D9F320F4B9AA'

# Stage only the named sources. A local app configuration or log must never enter a ZIP.
$output = [IO.Directory]::CreateDirectory($OutputDir)
$stageName = '.build-' + [guid]::NewGuid().ToString('N')
$stage = $output.CreateSubdirectory($stageName).FullName
$desktop = Join-Path $stage 'Desktop'
$gateway = Join-Path $stage 'Gateway'
try {
    Write-Host 'Building Desktop'
    Copy-Sources "$PSScriptRoot\Desktop" $desktop @(
        'ClientConfig.ps1', 'Compare.cmd', 'Connection.ps1', 'CoreGuard.cs', 'Diagnostics.cmd',
        'Diagnostics.ps1', 'Engine.ps1', 'HomeLink.cs', 'Launcher.ps1', 'Meter.cs', 'Panel.ps1',
        'Probe.cs', 'Relay.cs', 'Speed.ps1', 'Start.cmd', 'Stop.cmd', 'Stop.ps1'
    )
    Copy-Sources "$PSScriptRoot\Desktop\HomeLink-Chrome" "$desktop\HomeLink-Chrome" @(
        'manifest.json', 'popup.html', 'popup.js', 'worker.js'
    )
    Copy-Entries $mihomo $desktop @{ 'mihomo-windows-amd64-v1.exe' = 'HomeLink-Desktop.exe' }
    Assert-Hash "$desktop\HomeLink-Desktop.exe" '91252A65F22B21FE9185872F38B58E793C994BD2A3749DF2327612C827EEF292'
    Copy-Entries $webView $desktop @{
        'lib/net462/Microsoft.Web.WebView2.Core.dll' = 'Microsoft.Web.WebView2.Core.dll'
        'lib/net462/Microsoft.Web.WebView2.WinForms.dll' = 'Microsoft.Web.WebView2.WinForms.dll'
        'runtimes/win-x64/native/WebView2Loader.dll' = 'WebView2Loader.dll'
        'LICENSE.txt' = 'WebView2-LICENSE.txt'
        'NOTICE.txt' = 'WebView2-NOTICE.txt'
    }
    & "$assets\New-Icon.ps1" -Path "$desktop\HomeLink.ico"
    Invoke-Compiler winexe "$desktop\HomeLink.exe" @(
        '/r:System.Windows.Forms.dll', "/win32icon:$desktop\HomeLink.ico", "$desktop\HomeLink.cs"
    )
    Invoke-Compiler library "$desktop\HomeLink-Relay.dll" @("$desktop\Relay.cs")
    Invoke-Compiler exe "$desktop\HomeLink-Meter.exe" @(
        '/r:System.Windows.Forms.dll', '/r:System.Drawing.dll',
        "/r:$desktop\Microsoft.Web.WebView2.Core.dll",
        "/r:$desktop\Microsoft.Web.WebView2.WinForms.dll", "$desktop\Meter.cs"
    )
    Invoke-Compiler exe "$desktop\HomeLink-Probe.exe" @("$desktop\Probe.cs")

    # Framework csc generates a new assembly identity on each build.
    $probeHash = (Get-FileHash -LiteralPath "$desktop\HomeLink-Probe.exe" -Algorithm SHA256).Hash
    $enginePath = "$desktop\Engine.ps1"
    $engine = [IO.File]::ReadAllText($enginePath)
    if (-not $engine.Contains('__PROBE_SHA256__')) { throw 'Missing probe hash placeholder in Engine.ps1.' }
    [IO.File]::WriteAllText($enginePath, $engine.Replace('__PROBE_SHA256__', $probeHash), [Text.UTF8Encoding]::new($true))

    Write-Host 'Building Gateway'
    Copy-Sources "$PSScriptRoot\Gateway" $gateway @(
        'Common.ps1', 'Control.ps1', 'DhcpDns.cs', 'DhcpDns.ps1', 'Flow.ps1', 'Gateway.ps1',
        'Guard.cs', 'Install.ps1', 'Launcher.cs', 'Monitor.ps1', 'Panel.ps1', 'Probe.ps1',
        'Radio.ps1', 'Sharing.ps1', 'Start.cmd', 'Test.ps1', 'Tunnel.ps1', 'TunnelProbe.cs', 'Worker.ps1'
    )
    [IO.File]::Copy("$desktop\HomeLink-Desktop.exe", "$gateway\HomeLink-Hotspot.exe")
    & "$assets\New-Icon.ps1" -Path "$stage\Gateway.ico" -Gateway
    Invoke-Compiler winexe "$gateway\HomeLink-WiFi.exe" @(
        '/r:System.Windows.Forms.dll', "/win32manifest:$assets\Gateway.manifest",
        "/win32icon:$stage\Gateway.ico", "$gateway\Launcher.cs"
    )
    Invoke-Compiler library "$gateway\HomeLink.Network.dll" @(
        "$gateway\Guard.cs", "$gateway\DhcpDns.cs", "$gateway\TunnelProbe.cs"
    )

    foreach ($role in 'Desktop', 'Gateway') {
        $folder = Join-Path $stage $role
        Copy-Sources $assets $folder @('Mihomo-LICENSE.txt', 'ThirdParty.txt')
        [IO.Compression.ZipFile]::CreateFromDirectory($folder, "$stage\HomeLink-$role.zip", 'Optimal', $false)
    }
    foreach ($role in 'Desktop', 'Gateway') {
        $zip = "HomeLink-$role.zip"
        $destination = Join-Path $OutputDir $zip
        if ([IO.File]::Exists($destination)) {
            [IO.File]::Replace("$stage\$zip", $destination, [NullString]::Value)
        } else {
            [IO.File]::Move("$stage\$zip", $destination)
        }
        $hash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash
        Write-Host "$hash  $destination"
    }
} finally {
    $created = Get-Item -LiteralPath $stage -Force
    if ($created.Parent.FullName -eq $output.FullName -and $created.Name -eq $stageName -and
        -not ($created.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $created.FullName -Recurse -Force
    }
}
