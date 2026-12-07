# Test script for the Sync Fleet Scripts workflow — read-only, safe to run anywhere.

Write-Output "Fleet test script ran successfully"
Write-Output "Hostname : $env:COMPUTERNAME"
Write-Output "OS       : $((Get-CimInstance Win32_OperatingSystem).Caption)"
Write-Output "User     : $(whoami)"
Write-Output "Time     : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

exit 0
#testing
