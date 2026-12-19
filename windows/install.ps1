# Run from an elevated PowerShell session.
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$project = Join-Path $PSScriptRoot "RemoteOS.Host/RemoteOS.Host.csproj"
$install = Join-Path $env:ProgramFiles "RemoteOS"
$publish = Join-Path $root "build/windows"
$principalName = "$env:USERDOMAIN\$env:USERNAME"

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
  throw ".NET 8 SDK is required. Install it, then rerun this script."
}
dotnet publish $project -c Release -r win-x64 --self-contained true -o $publish
New-Item -ItemType Directory -Force -Path $install | Out-Null
Copy-Item (Join-Path $publish "*") $install -Recurse -Force

# HttpListener uses HTTP.sys; reserve its URL for the installing user.
netsh http delete urlacl url=http://+:8765/ 2>$null | Out-Null
netsh http add urlacl url=http://+:8765/ user="$principalName" | Out-Null

$exe = Join-Path $install "RemoteOS.Host.exe"
$taskName = "RemoteOS Host"
$action = New-ScheduledTaskAction -Execute $exe
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $principalName
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -Hidden
$principal = New-ScheduledTaskPrincipal -UserId $principalName -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

if (-not (Get-NetFirewallRule -DisplayName "RemoteOS Host" -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -DisplayName "RemoteOS Host" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 8765 -Profile Private | Out-Null
}
Start-ScheduledTask -TaskName $taskName

# The firewall rule only applies to Private networks. If the Wi-Fi is classified as Public,
# the iPhone cannot find this PC, which looks like "No RemoteOS PC found" in the app.
$publicProfiles = Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq "Public" }
foreach ($profile in $publicProfiles) {
  Write-Warning "Network '$($profile.Name)' ($($profile.InterfaceAlias)) is set to Public, so the iPhone will not be able to find this PC."
  Write-Warning "If this is your trusted home network, run: Set-NetConnectionProfile -InterfaceAlias '$($profile.InterfaceAlias)' -NetworkCategory Private"
}

$addresses = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
  Where-Object { $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -ne "127.0.0.1" } |
  Select-Object -ExpandProperty IPAddress
if ($addresses) { Write-Host "This PC's IPv4 address(es) for manual entry in the app: $($addresses -join ', ')" }

Write-Host "RemoteOS installed. The host starts hidden at user logon."
Write-Host "For desktop capture and input, the Windows user must be signed in and the desktop unlocked."
Write-Host "To approve an iPhone pairing, run: .\windows\approve.ps1"
