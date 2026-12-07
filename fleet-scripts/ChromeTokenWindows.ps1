# Chrome Cloud Management Enrollment Token
$TOKEN = '$FLEET_SECRET_CHROME_TOKEN'
$REG_PATH = "HKLM:\SOFTWARE\Policies\Google\Chrome"
$REG_NAME = "CloudManagementEnrollmentToken"

Write-Output "📁 Ensuring registry path exists..."
If (-not (Test-Path $REG_PATH)) {
    New-Item -Path $REG_PATH -Force | Out-Null
}

Write-Output "🔑 Writing token to registry..."
New-ItemProperty -Path $REG_PATH -Name $REG_NAME -Value $TOKEN -PropertyType String -Force | Out-Null

# Verify
$CurrentValue = (Get-ItemProperty -Path $REG_PATH -Name $REG_NAME).$REG_NAME
If ($CurrentValue -eq $TOKEN) {
    Write-Output "✅ Chrome Cloud Management token deployed successfully."
} else {
    Write-Output "❌ Token verification failed."
    Exit 1
}

