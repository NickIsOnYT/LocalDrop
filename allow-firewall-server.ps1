param(
    [string]$ExecutablePath
)

$ErrorActionPreference = 'Stop'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script as Administrator (right-click > Run as administrator).'
}

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ExecutablePath) {
    $running = Get-Process -Name LocalDrop-Server -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($running -and $running.Path) {
        $ExecutablePath = $running.Path
    }
}
if (-not $ExecutablePath) {
    $candidates = @(
        (Join-Path $root 'LocalDrop-Server.exe'),
        (Join-Path $root 'builds\server-windows-x64\LocalDrop-Server.exe')
    )
    $ExecutablePath = $candidates |
        Where-Object { Test-Path -LiteralPath $_ } |
        Select-Object -First 1
}

if (-not $ExecutablePath -or -not (Test-Path -LiteralPath $ExecutablePath)) {
    throw 'LocalDrop-Server.exe was not found. Pass its full path with -ExecutablePath.'
}

$ExecutablePath = (Resolve-Path -LiteralPath $ExecutablePath).Path
Write-Host "Allowing LocalDrop Server through Windows Firewall: $ExecutablePath"

foreach ($rule in @(
    @{ Name = 'LocalDrop Server (TCP)'; Protocol = 'TCP' },
    @{ Name = 'LocalDrop Server (UDP)'; Protocol = 'UDP' }
)) {
    Get-NetFirewallRule -DisplayName $rule.Name -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule -ErrorAction SilentlyContinue
    New-NetFirewallRule `
        -DisplayName $rule.Name `
        -Direction Inbound `
        -Program $ExecutablePath `
        -Protocol $rule.Protocol `
        -Action Allow `
        -Profile Private, Domain | Out-Null
}

Get-NetFirewallApplicationFilter |
    Where-Object { $_.Program -eq $ExecutablePath } |
    ForEach-Object { $_ | Get-NetFirewallRule } |
    Select-Object DisplayName, Enabled, Profile, Direction, Action |
    Format-Table -AutoSize

Write-Host 'Done. Restart LocalDrop Server on this device, then try the transfer again.'
