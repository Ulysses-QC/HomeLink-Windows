#requires -Version 5.1
param([ValidateSet('Save','Stop','Remove')][string]$Operation,$Data)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Install.ps1"
. "$PSScriptRoot\Radio.ps1"
. "$PSScriptRoot\Gateway.ps1"
Add-Type -Path (Join-Path $PSScriptRoot 'HomeLink.Network.dll')

try{
    switch($Operation){
        'Save'   {Apply-Settings $Data}
        'Stop'   {$null=Get-ManagedTasks;Stop-ManagedSession}
        'Remove' {Uninstall-Workers}
    }
}catch{
    $reason=$_.Exception.GetBaseException().Message
    Note "设置操作 $Operation 失败  $reason"
    throw
}
