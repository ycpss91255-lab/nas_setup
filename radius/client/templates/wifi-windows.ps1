$lang = if ((Get-UICulture).Name -like 'zh*') { 'zh' } else { 'en' }
if ($args.Count) {
    if ($args.Count -ne 2 -or $args[0] -ne '--lang' -or $args[1] -notin 'en', 'zh') { throw 'Usage: wifi-windows.cmd [--lang en|zh]' }
    $lang = $args[1]
}
if ($lang -eq 'zh') {
    Write-Host '1 = 查網卡位址 (MAC)'
    Write-Host '2 = 設定 Wi-Fi（登記完成後再選）'
    $prompt = '請輸入 1 或 2'
} else {
    Write-Host '1 = Show the network adapter address (MAC)'
    Write-Host '2 = Set up Wi-Fi (choose this after registration)'
    $prompt = 'Enter 1 or 2'
}
switch (Read-Host $prompt) {
    '1' { & "$PSScriptRoot/wifi-mac-windows.ps1" --lang $lang }
    '2' { & "$PSScriptRoot/wifi-setup-windows.ps1" --lang $lang }
    default { exit 1 }
}
exit $LASTEXITCODE
