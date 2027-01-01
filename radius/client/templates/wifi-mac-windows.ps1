$ErrorActionPreference = 'Stop'
$lang = if ((Get-UICulture).Name -like 'zh*') { 'zh' } else { 'en' }
if ($args.Count) {
    if ($args.Count -ne 2 -or $args[0] -ne '--lang' -or $args[1] -notin 'en', 'zh') { throw 'Usage: wifi-mac-windows.ps1 [--lang en|zh]' }
    $lang = $args[1]
}

function Format-Mac([string]$address) {
    ($address -replace '[:-]', '' -replace '(..)(?=.)', '$1-').ToUpperInvariant()
}

$name = hostname
$adapters = @(foreach ($adapter in Get-NetAdapter -Physical) {
    $permanent = Format-Mac $adapter.PermanentAddress
    if (!$permanent) { $permanent = 'unknown' }
    $current = Format-Mac $adapter.MacAddress
    if (!$current) { $current = $permanent }
    $bus = if ($adapter.PnPDeviceID -like 'USB\*') { 'USB' } elseif ($adapter.PnPDeviceID) { 'Built-in' } else { '' }
    [pscustomobject]@{
        Name = $adapter.Name
        Wifi = $adapter.PhysicalMediaType -match '802\.11'
        Current = $current
        Permanent = $permanent
        Bus = $bus
        Model = "$($adapter.InterfaceDescription)" -replace '[\x00-\x1f\x7f-\x9f]', ''
        Connected = $adapter.Status -eq 'Up'
    }
})

$radios = @($adapters | Where-Object Wifi)
$up = @($radios | Where-Object Connected)
$inner = @($radios | Where-Object Bus -eq 'Built-in')
$picked = if ($radios.Count -eq 1) { $radios[0] } elseif ($up.Count -eq 1) { $up[0] } elseif ($inner.Count -eq 1) { $inner[0] } else { $null }

function Get-Advice([string]$lang) {
    if (!$radios.Count) { return }
    if (!$picked) {
        if ($lang -eq 'zh') { '有多張無線網卡，請選要用來連 Wi-Fi 的那一張，把它的名稱告訴管理者' }
        else { 'More than one Wi-Fi adapter. Choose the one you will use for Wi-Fi and tell the administrator its name.' }
    } elseif ($picked.Permanent -eq 'unknown') {
        if ($lang -eq 'zh') { '查不到永久位址，不要登記上面的位址。請先關掉這張網卡的隨機硬體位址，再重跑這個腳本' }
        else { 'Permanent address not found. Do not register the address above. Turn off random hardware addresses for this adapter, then run this script again.' }
    } elseif ($lang -eq 'zh') { "請登記這個位址：$($picked.Permanent)" }
    else { "Register this address: $($picked.Permanent)" }
}

function Get-Report([string]$lang, [string]$marker) {
    $zh = $lang -eq 'zh'
    if ($zh) { "主機名稱：$name" } else { "Hostname: $name" }
    foreach ($a in $adapters) {
        $line = if ($zh) { "$($a.Name) $(if ($a.Wifi) { '（無線網卡）' } else { '（有線）' })MAC 位址：$($a.Current)" }
        else { "$($a.Name) ($(if ($a.Wifi) { 'Wi-Fi' } else { 'Wired' })) MAC: $($a.Current)" }
        if ($a.Permanent -eq 'unknown') { $line += if ($zh) { '  永久 MAC 位址：未知' } else { '  Permanent MAC: unknown' } }
        elseif ($a.Permanent -ne $a.Current) { $line += if ($zh) { "  永久 MAC 位址：$($a.Permanent)" } else { "  Permanent MAC: $($a.Permanent)" } }
        if ($a -eq $picked) { $line += "  <== $marker" }
        $line
        if (!$a.Wifi) { continue }
        $bus = if ($zh -and $a.Bus -eq 'Built-in') { '內建' } else { $a.Bus }
        $state = if ($zh) { if ($a.Connected) { '已連線' } else { '未連線' } } elseif ($a.Connected) { 'connected' } else { 'not connected' }
        '    ' + (@($bus, $a.Model, $state | Where-Object { $_ }) -join $(if ($zh) { '，' } else { ', ' }))
    }
}

$report = @(Get-Report en 'Wi-Fi') + @(Get-Advice en)
foreach ($dir in (Split-Path -Parent $PSScriptRoot), [Environment]::GetFolderPath('DesktopDirectory'), $HOME) {
    if (!$dir) { continue }
    $path = Join-Path $dir "mac-$name.txt"
    try {
        Set-Content -LiteralPath $path -Value $report -Encoding UTF8
        if ($lang -eq 'zh') { Get-Report zh '用這張'; $path; '把這個檔案交給管理者' }
        else { Get-Report en 'Use this one'; $path; 'Give this file to the lab administrator' }
        Get-Advice $lang
        exit 0
    } catch {
        if ($dir -eq $HOME) { throw }
    }
}
