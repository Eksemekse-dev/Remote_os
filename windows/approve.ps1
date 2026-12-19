$ErrorActionPreference = "Stop"
$pending = Join-Path $env:LOCALAPPDATA "RemoteOS/pending.txt"
if (-not (Test-Path $pending)) {
  Write-Host "No pending RemoteOS pairing request."
  exit 0
}
$code = (Get-Content $pending -Raw).Trim()
Write-Host "A device is requesting access to this Windows PC."
Write-Host "Pairing code: $code"
$answer = Read-Host "Approve this device? Type YES to approve"
if ($answer -cne "YES") {
  Write-Host "Pairing was not approved."
  exit 1
}
$result = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:8765/approve" -Body $code -ContentType "text/plain"
if ($result.ok) { Write-Host "Device approved. Return to RemoteOS on your iPhone." }
else { Write-Host "Request expired or was already handled." }
