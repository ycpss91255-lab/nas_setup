Write-Host '1 = 查網卡位址(MAC)'
Write-Host '2 = 設定 Wi-Fi(登記完成後再選)'
switch (Read-Host '請輸入 1 或 2') {
    '1' { & "$PSScriptRoot/wifi-mac-windows.ps1" --lang zh }
    '2' { & "$PSScriptRoot/wifi-setup-windows.ps1" }
    default { exit 1 }
}
exit $LASTEXITCODE
