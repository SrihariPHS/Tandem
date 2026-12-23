# Lends a disposable Windows machine a Tailscale-style address. It cannot sit on
# the loopback adapter, which WebRTC ignores.
$ErrorActionPreference = "Stop"
$all = Get-NetIPInterface -AddressFamily IPv4 | Where-Object { $_.ConnectionState -eq "Connected" -and $_.InterfaceAlias -notlike "Loopback*" }
$all | Format-Table InterfaceAlias, ifIndex, Dhcp | Out-String | Write-Host
$pick = @($all | Where-Object InterfaceAlias -like "vEthernet*") + @($all) | Select-Object -First 1
netsh interface ipv4 set interface interface="$($pick.InterfaceAlias)" dhcpstaticipcoexistence=enabled
netsh interface ipv4 add address name="$($pick.InterfaceAlias)" address=100.64.0.1 mask=255.255.255.255 skipassource=true
# A new address is unusable for a moment while Windows checks nobody else has it.
for ($i = 0; $i -lt 30; $i++) {
  if ((Get-NetIPAddress -IPAddress 100.64.0.1 -ErrorAction SilentlyContinue).AddressState -eq "Preferred") { Write-Host "Ready on $($pick.InterfaceAlias)"; exit 0 }
  Start-Sleep -Milliseconds 500
}
Get-NetIPAddress -AddressFamily IPv4 | Format-Table | Out-String | Write-Host
exit 1
