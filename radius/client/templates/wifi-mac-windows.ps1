$ErrorActionPreference = 'Stop'
$zh = $args.Count -eq 2 -and $args[0] -eq '--lang' -and $args[1] -eq 'zh'
if ($args.Count -and !$zh -and ($args -join ' ') -ne '--lang en') { throw 'Usage: wifi-mac-windows.ps1 [--lang en|zh]' }

function Format-Mac([string]$address) {
    ($address -replace '[:-]', '' -replace '(..)(?=.)', '$1-').ToUpperInvariant()
}

$name = hostname
$report = @("Hostname: $name")
$screen = @("主機名稱：$name")
foreach ($adapter in Get-NetAdapter -Physical) {
    $wifi = $adapter.PhysicalMediaType -match '802\.11'
    $type = if ($wifi) { 'Wi-Fi' } else { 'Wired' }
    $current = Format-Mac $adapter.MacAddress
    $permanent = Format-Mac $adapter.PermanentAddress
    if (!$current) { $current = $permanent }
    $line = "$($adapter.Name) ($type) MAC: $current"
    if ($permanent -and $permanent -ne $current) { $line += "  Permanent MAC: $permanent" }
    if ($wifi) { $line += '  <== Wi-Fi' }
    $report += $line
    $screen += $line.Replace(' (Wi-Fi) MAC: ', ' （無線網卡）MAC 位址：').Replace(' (Wired) MAC: ', ' （有線）MAC 位址：').Replace('  Permanent MAC: ', '  永久 MAC 位址：') -replace '  <== Wi-Fi$', '  <== 無線網卡'
}

foreach ($dir in (Split-Path -Parent $PSScriptRoot), [Environment]::GetFolderPath('DesktopDirectory'), $HOME) {
    if (!$dir) { continue }
    $path = Join-Path $dir "mac-$name.txt"
    try {
        Set-Content -LiteralPath $path -Value $report -Encoding UTF8
        if ($zh) { $screen; $path; '把這個檔案交給管理者' }
        else { $report; $path; 'Give this file to the lab administrator' }
        exit 0
    } catch {
        if ($dir -eq $HOME) { throw }
    }
}
