$ErrorActionPreference = 'Stop'
$lang = if ((Get-UICulture).Name -like 'zh*') { 'zh' } else { 'en' }
if ($args.Count) {
    if ($args.Count -ne 2 -or $args[0] -ne '--lang' -or $args[1] -notin 'en', 'zh') { throw 'Usage: wifi-mac-windows.ps1 [--lang en|zh]' }
    $lang = $args[1]
}

function Format-Mac([string]$address) {
    ($address -replace '[:-]', '' -replace '(..)(?=.)', '$1-').ToUpperInvariant()
}

function Test-BuiltIn($adapter) {
    try { (Get-PnpDeviceProperty -InstanceId $adapter.PnPDeviceID -KeyName 'DEVPKEY_Device_InLocalMachineContainer' -ErrorAction Stop).Data -eq $true } catch { $false }
}

$name = hostname
$adapters = @(foreach ($adapter in Get-NetAdapter -Physical) {
    $wifi = $adapter.PhysicalMediaType -match '802\.11'
    if ($wifi -and !(Test-BuiltIn $adapter)) { continue }
    $permanent = Format-Mac $adapter.PermanentAddress
    if (!$permanent) { $permanent = 'unknown' }
    $current = Format-Mac $adapter.MacAddress
    if (!$current) { $current = $permanent }
    [pscustomobject]@{
        Name = $adapter.Name
        Wifi = $wifi
        Current = $current
        Permanent = $permanent
    }
})

$picked = @($adapters | Where-Object Wifi)
if ($picked.Count -ne 1) {
    if ($lang -eq 'zh') { '請聯絡管理員。' } else { 'Contact the lab administrator.' }
    exit 1
}
$picked = $picked[0]

function Get-Advice([string]$lang) {
    if ($picked.Permanent -eq 'unknown') {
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
        if ($a.Wifi) { $line += $marker }
        $line
    }
}

$report = @(Get-Report en '  <== Wi-Fi') + @(Get-Advice en)
foreach ($dir in (Split-Path -Parent $PSScriptRoot), [Environment]::GetFolderPath('DesktopDirectory'), $HOME) {
    if (!$dir) { continue }
    $path = Join-Path $dir "mac-$name.txt"
    try {
        Set-Content -LiteralPath $path -Value $report -Encoding UTF8
        if ($lang -eq 'zh') { Get-Report zh; $path; '把這個檔案交給管理員' }
        else { Get-Report en; $path; 'Give this file to the lab administrator' }
        Get-Advice $lang
        exit 0
    } catch {
        if ($dir -eq $HOME) { throw }
    }
}
