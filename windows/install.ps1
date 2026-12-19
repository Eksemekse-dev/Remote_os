# Run from an elevated PowerShell session.
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$project = Join-Path $PSScriptRoot "RemoteOS.Host/RemoteOS.Host.csproj"
$install = Join-Path $env:ProgramFiles "RemoteOS"
$publish = Join-Path $root "build/windows"

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
  throw ".NET 8 SDK is required. Install it, then rerun this script."
}
dotnet publish $project -c Release -r win-x64 --self-contained true -o $publish
New-Item -ItemType Directory -Force -Path $install | Out-Null
Copy-Item (Join-Path $publish "*") $install -Recurse -Force

$exe = Join-Path $install "RemoteOS.Host.exe"
$taskName = "RemoteOS Host"
$action = New-ScheduledTaskAction -Execute $exe
$trigger = New-ScheduledTaskTrigger -AtLogOn
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

if (-not (Get-NetFirewallRule -DisplayName "RemoteOS Host" -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -DisplayName "RemoteOS Host" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 8765 -Profile Private | Out-Null
}
Start-ScheduledTask -TaskName $taskName
Write-Host "RemoteOS installed. It starts silently at user logon. Port 8765 is allowed on Private networks."
Write-Host "For desktop capture and input, keep the Windows user session signed in and unlocked."
